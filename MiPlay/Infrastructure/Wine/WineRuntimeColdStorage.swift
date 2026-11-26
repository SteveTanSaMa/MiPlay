import Darwin
import Foundation

/// Each cold-storage source uses a cross-process lock. Launch and differential
/// restore take a shared lease, and idle pruning takes the exclusive side.
nonisolated enum WineRuntimeColdStorage {
    final class Lease: Sendable {
        private let descriptor: Int32

        fileprivate init(_ descriptor: Int32) {
            self.descriptor = descriptor
        }

        deinit { close(descriptor) }
    }

    static func acquireUse(for runtime: WineRuntimeDescriptor, support: URL) async throws -> Lease {
        let descriptor = try openUsageLock(for: runtime, support: support)
        var transferred = false
        defer { if !transferred { close(descriptor) } }
        while flock(descriptor, LOCK_SH | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw lockError() }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        transferred = true
        return Lease(descriptor)
    }

    static func acquireMaintenanceIfAvailable(for runtime: WineRuntimeDescriptor, support: URL) throws -> Lease? {
        try acquireIfAvailable(descriptor: openUsageLock(for: runtime, support: support))
    }

    static func acquireInstallationIfAvailable(experiment: URL) throws -> Lease? {
        let descriptor = open(experiment.appendingPathComponent(".installation.lock").path,
                              O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        return try acquireIfAvailable(descriptor: descriptor)
    }

    /// Caller holds the installer lock. A crashed download or apply can leave
    /// only this UUID subtree uncommitted. Preserve unknown entries.
    static func removeAbandonedInstallStaging(experiment: URL) throws {
        let staging = experiment.appendingPathComponent(".staging", isDirectory: true)
        try WineGameEnvironmentStorage.requireUnaliased(staging, beneath: experiment)
        guard WineGameEnvironmentStorage.exists(staging) else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: staging.path) {
            guard let id = UUID(uuidString: name), name == id.uuidString.lowercased() else { continue }
            let entry = staging.appendingPathComponent(name, isDirectory: true)
            var metadata = stat()
            // lstat rejects a symlink or a non-directory without following it.
            guard lstat(entry.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else { continue }
            try WineGameEnvironmentStorage.requireUnaliased(entry, beneath: staging)
            try FileManager.default.removeItem(at: entry)
        }
    }

    private static func acquireIfAvailable(descriptor: Int32) throws -> Lease? {
        guard descriptor >= 0 else { throw lockError() }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return Lease(descriptor) }
        let code = errno
        close(descriptor)
        if code == EWOULDBLOCK || code == EINTR { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func openUsageLock(for runtime: WineRuntimeDescriptor, support: URL) throws -> Int32 {
        guard runtime.supportsColdStorage else { throw lockError() }
        let support = support.resolvingSymlinksInPath().standardizedFileURL
        let experiment = runtime.experimentRoot(support: support)
        try WineGameEnvironmentStorage.requireUnaliased(experiment, beneath: support)
        try FileManager.default.createDirectory(at: experiment, withIntermediateDirectories: true)
        let descriptor = open(experiment.appendingPathComponent(".usage.lock").path,
                              O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw lockError() }
        return descriptor
    }

    /// Cover named launchers and a surviving loader even after an orphan's
    /// wineserver has exited. Only query processes belonging to this user.
    static func hasLiveExecutable(in experiment: URL) throws -> Bool {
        let count = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard count > 0 else { throw lockError() }
        let capacity = Int(count) / MemoryLayout<pid_t>.stride + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let written = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32($0.count))
        }
        guard written > 0, written < capacity * MemoryLayout<pid_t>.stride else { throw lockError() }
        // libproc reports kernel paths, including /private/tmp and /private/var.
        guard let canonical = realpath(experiment.path, nil) else { throw lockError() }
        defer { free(canonical) }
        let prefix = String(cString: canonical) + "/"
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(written) / MemoryLayout<pid_t>.stride) where pid > 1 {
            let length = path.withUnsafeMutableBufferPointer {
                proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
            }
            guard length > 0 else { continue }
            let executable = path.withUnsafeBytes {
                String(decoding: $0.prefix(Int(length)).prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            if executable.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func lockError() -> Error {
        WineRuntimeProvider.WineError.environmentNotReady(L10n.text("无法锁定实验 Wine 安装"))
    }
}
