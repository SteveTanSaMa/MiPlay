import Darwin
import Foundation

/// Limit active file readers across *all* integrity scans of the same volume.
/// A small task-group window also keeps large manifests out of the wait queue.
nonisolated enum IntegrityWorkers {
    static func workerLimit(at root: URL) -> Int {
        let internalVolume = (try? root.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal) == true
        return max(1, min(ProcessInfo.processInfo.activeProcessorCount, internalVolume ? 4 : 2))
    }

    static func forEach<Input: Sendable, Output: Sendable>(
        _ items: [Input], at root: URL, isolation: isolated (any Actor)? = #isolation,
        operation: @escaping @Sendable (Input) async throws -> Output,
        consume: (Input, Output) async throws -> Void
    ) async throws {
        guard !items.isEmpty else { return }
        var info = stat()
        let volume: dev_t? = stat(root.path, &info) == 0 ? info.st_dev : nil
        let limit = workerLimit(at: root)
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var next = 0
            func submit(_ index: Int) {
                let item = items[index]
                group.addTask {
                    let pool = VolumePermits.shared
                    try await pool.acquire(volume, limit: limit)
                    let value: Output
                    do {
                        try Task.checkCancellation()
                        value = try await operation(item)
                    } catch {
                        await pool.release(volume)
                        throw error
                    }
                    await pool.release(volume)
                    return (index, value)
                }
            }
            try Task.checkCancellation()
            while next < min(items.count, limit) { submit(next); next += 1 }
            while let (index, value) = try await group.next() {
                try Task.checkCancellation()
                try await consume(items[index], value)
                if next < items.count { submit(next); next += 1 }
            }
        }
    }

    private actor VolumePermits {
        static let shared = VolumePermits()
        private struct Waiter {
            let id: UUID
            let ready: CheckedContinuation<Void, any Error>
        }
        private var active: [dev_t?: Int] = [:]
        private var waiting: [dev_t?: [Waiter]] = [:]

        func acquire(_ volume: dev_t?, limit: Int) async throws {
            try Task.checkCancellation()
            if active[volume, default: 0] < limit {
                active[volume, default: 0] += 1
                return
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
                    guard !Task.isCancelled else {
                        ready.resume(throwing: CancellationError())
                        return
                    }
                    waiting[volume, default: []].append(Waiter(id: id, ready: ready))
                }
            } onCancel: {
                Task { await self.cancel(volume, id: id) }
            }
        }

        private func cancel(_ volume: dev_t?, id: UUID) {
            guard let i = waiting[volume]?.firstIndex(where: { $0.id == id }) else { return }
            waiting[volume]!.remove(at: i).ready.resume(throwing: CancellationError())
            if waiting[volume]?.isEmpty == true { waiting[volume] = nil }
        }

        func release(_ volume: dev_t?) {
            if waiting[volume]?.isEmpty == false {
                waiting[volume]!.removeFirst().ready.resume()
                if waiting[volume]?.isEmpty == true { waiting[volume] = nil }
            } else if active[volume] == 1 {
                active[volume] = nil
            } else {
                active[volume, default: 1] -= 1
            }
        }
    }
}
