import Foundation
import CryptoKit
import Darwin

/// One writer per asset. Only the task draining the download group mutates it.
private nonisolated final class SophonDownloadFile {
    let file: SophonFile
    let dataURL: URL
    let checkpointURL: URL
    var checkpoint: SophonResumeCache.Checkpoint
    let missing: [Int]
    let reusedBytes: Int64
    let wholeFileVerified: Bool
    var writer: FileHandle?
    var remaining: Int
    var unflushed = 0
    var ready: [Int: Data] = [:]
    private var nextMissing = 0

    static let checkpointInterval = 4

    func orderedPrefix() -> [Int] {
        // Forced writes across a slow or already cached chunk can leave a hole.
        while nextMissing < missing.count, checkpoint.contains(missing[nextMissing]) { nextMissing += 1 }
        var prefix: [Int] = []
        for index in missing[nextMissing...] {
            if checkpoint.contains(index) { continue }
            guard ready[index] != nil else { break }
            prefix.append(index)
        }
        return prefix.count >= Self.checkpointInterval - unflushed || prefix.count == remaining ? prefix : []
    }

    init(file: SophonFile, dataURL: URL, checkpointURL: URL, checkpoint: SophonResumeCache.Checkpoint,
         missing: [Int], reusedBytes: Int64, wholeFileVerified: Bool = false) {
        self.file = file
        self.dataURL = dataURL
        self.checkpointURL = checkpointURL
        self.checkpoint = checkpoint
        // Keep the official checkpoint indices even if the manifest lists
        // chunks out of physical order.
        self.missing = missing.sorted { file.chunks[$0].offset < file.chunks[$1].offset }
        self.reusedBytes = reusedBytes
        self.wholeFileVerified = wholeFileVerified
        self.remaining = missing.count
    }

    /// Write adjacent decoded blocks directly from their Data buffers. Passing
    /// separate iovecs avoids allocating a second, concatenated payload.
    func write(_ indices: ArraySlice<Int>, at offset: UInt64, to handle: FileHandle) throws {
        var vectors: [iovec] = []
        func withBuffers(_ rest: ArraySlice<Int>) throws {
            guard let index = rest.first else {
                try vectors.withUnsafeMutableBufferPointer { batch in
                    var first = 0
                    var position = off_t(offset)
                    while first < batch.count {
                        let written = pwritev(handle.fileDescriptor, batch.baseAddress! + first,
                                              Int32(batch.count - first), position)
                        if written < 0 && errno == EINTR { continue }
                        guard written > 0 else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: written == 0 ? Int(EIO) : Int(errno))
                        }
                        position += off_t(written)
                        var consumed = written
                        while first < batch.count, consumed >= batch[first].iov_len {
                            consumed -= batch[first].iov_len
                            first += 1
                        }
                        if consumed > 0 {
                            batch[first].iov_base += consumed
                            batch[first].iov_len -= consumed
                        }
                    }
                }
                return
            }
            try ready[index]!.withUnsafeBytes { bytes in
                if !bytes.isEmpty {
                    vectors.append(iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), iov_len: bytes.count))
                }
                try withBuffers(rest.dropFirst())
            }
        }
        try withBuffers(indices)
    }

    func flush(to cache: SophonResumeCache) throws {
        guard unflushed > 0 else { return }
        try writer?.synchronize()
        try cache.save(checkpoint, to: checkpointURL)
        unflushed = 0
    }
}

private nonisolated enum SophonCachedFileCheck {
    case atInstallCommit, beforeStaging, repairDamagedChunks
}

private nonisolated struct SophonDownloadedChunk: Sendable {
    let fileIndex: Int
    let chunkIndex: Int
    let data: Data
}

extension SophonInstaller {
    /// The window spans file boundaries, so single-chunk assets can use the
    /// same connections as larger files. The consumer alone writes the disk
    /// and releases memory reservations after each verified chunk is written.
    func cacheDownloads(_ needs: [(SophonFile, SophonCategory)], cache: SophonResumeCache,
                        stagedRoot: URL?, total: Int64, message: String,
                        verifyAtInstallCommit: Bool = false,
                        recheckPaths: Set<String> = [],
                        spaceCheck: (@Sendable (UInt64) async throws -> Void)? = nil,
                        progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> Set<String> {
        let maxBuffered: UInt64 = 128 * 1024 * 1024
        let transport = chunkTransport
        var active: [Int: SophonDownloadFile] = [:]
        // A full install authenticates every asset immediately before promotion.
        // Size/marker matches are only a reason to defer that work until then.
        let freshInstall = verifyAtInstallCommit && stagedRoot == nil
        let plan = freshInstall ? try SophonInstallResumePlan(needs: needs, cache: cache, recheckPaths: recheckPaths) : nil
        var keys = plan?.deferredKeys ?? []
        var inFlight = 0
        var buffered: UInt64 = 0
        // Network reservations and verified results share maxBuffered. A slow
        // early request must not pin the whole window or a network slot.
        var readyCount = 0
        var readyBytes: UInt64 = 0
        var pendingWrite: UInt64 = 0
        var readySince = ContinuousClock.now
        var completed: Int64 = 0
        var lastProgress = Date.distantPast
        var reportedTransfer = false

        func report(_ additionalBytes: Int64) async {
            completed += additionalBytes
            let isTransferring = inFlight > 0
            // A short transfer can close its last network slot before the
            // verified bytes are written. Always publish the final count.
            let finishedBytes = additionalBytes > 0 && completed == total
            guard isTransferring != reportedTransfer
                    || finishedBytes
                    || (additionalBytes > 0 && Date().timeIntervalSince(lastProgress) >= 0.5) else { return }
            reportedTransfer = isTransferring
            lastProgress = Date()
            await progress(.init(fractionCompleted: total > 0 ? Double(completed) / Double(total) : nil,
                                 message: message, bytesCompleted: completed, bytesTotal: total,
                                 isTransferring: isTransferring))
        }

        func finish(_ state: SophonDownloadFile) async throws {
            if let writer = state.writer {
                try writer.truncate(atOffset: state.file.size)
                try writer.synchronize()
            }
            if !freshInstall && !state.wholeFileVerified,
               try fileMD5(state.dataURL) != state.file.md5.lowercased() {
                throw SophonProtocolError.corrupt(L10n.text("游戏文件校验失败：%@", state.file.path))
            }
            if freshInstall, state.checkpointURL.pathExtension == "resume" {
                try cache.compactCompleted(state.checkpointURL)
                state.unflushed = 0
            } else {
                try state.flush(to: cache)
            }
            try state.writer?.close()
            state.writer = nil
            if let stagedRoot {
                let staged = try safeURL(root: stagedRoot, path: state.file.path)
                try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
                let unique = try openResumeFile(state.dataURL, writing: true)
                try unique.close()
                do { try fm.linkItem(at: state.dataURL, to: staged) }
                catch {
                    guard !fm.fileExists(atPath: staged.path) else { throw error }
                    try await spaceCheck?(pendingWrite + state.file.size)
                    try fm.copyItem(at: state.dataURL, to: staged)
                }
            }
        }

        func writeReady(_ indices: [Int], fileIndex: Int, state: SophonDownloadFile,
                        finishing: Bool) async throws {
            guard !indices.isEmpty else { return }
            try await spaceCheck?(pendingWrite)
            let writer = try state.writer ?? openResumeFile(state.dataURL, writing: true)
            state.writer = writer
            var transferred: Int64 = 0
            var start = 0
            while start < indices.count {
                let first = state.file.chunks[indices[start]]
                var end = start + 1
                var nextOffset = first.offset + first.uncompressedSize
                let runLimit = min(indices.count, start + SophonDownloadFile.checkpointInterval - state.unflushed)
                while end < runLimit {
                    let chunk = state.file.chunks[indices[end]]
                    guard chunk.offset == nextOffset else { break }
                    nextOffset += chunk.uncompressedSize
                    end += 1
                }

                let run = indices[start..<end]
                try state.write(run, at: first.offset, to: writer)
                for index in run {
                    let chunk = state.file.chunks[index]
                    state.checkpoint.set(index, true)
                    state.ready.removeValue(forKey: index)
                    buffered -= chunk.uncompressedSize
                    pendingWrite -= chunk.uncompressedSize
                    readyBytes -= chunk.uncompressedSize
                    transferred += Int64(chunk.compressedSize)
                }
                state.remaining -= run.count
                state.unflushed += run.count
                readyCount -= run.count
                if state.unflushed == SophonDownloadFile.checkpointInterval, state.remaining > 0 {
                    try state.flush(to: cache)
                }
                start = end
            }
            if finishing {
                if state.remaining == 0 {
                    try await finish(state)
                    active.removeValue(forKey: fileIndex)
                }
                await report(transferred)
            }
        }

        func drainReady(finishing: Bool = true) async throws {
            for index in active.keys.sorted() {
                guard let state = active[index], !state.ready.isEmpty else { continue }
                let ordered = state.ready.keys.sorted { state.file.chunks[$0].offset < state.file.chunks[$1].offset }
                try await writeReady(ordered, fileIndex: index, state: state, finishing: finishing)
            }
        }

        func consume(_ result: SophonDownloadedChunk) async throws {
            let state = active[result.fileIndex]!
            let chunk = state.file.chunks[result.chunkIndex]
            inFlight -= 1
            if inFlight == 0 { await report(0) }
            buffered -= Self.downloadMemory(for: chunk) - chunk.uncompressedSize
            if readyCount == 0 { readySince = .now }
            state.ready[result.chunkIndex] = result.data
            readyCount += 1
            readyBytes += chunk.uncompressedSize

            try await writeReady(state.orderedPrefix(), fileIndex: result.fileIndex, state: state, finishing: true)
            if readyCount > 0 && (readyCount >= 16 || readyBytes >= 16 * 1024 * 1024 ||
                                  inFlight == 0 || readySince.duration(to: .now) >= .seconds(1)) {
                try await drainReady()
            }
        }

        // Only the task group's consumer accesses the mutable download state.
        return try await withThrowingTaskGroup(of: SophonDownloadedChunk.self, returning: Set<String>.self) { group in
            await report(plan?.deferredBytes ?? 0)
            do {
                for (fileIndex, entry) in (plan?.pending ?? needs).enumerated() {
                    try Task.checkCancellation()
                    let (file, category) = entry
                    let location = try cache.locations(for: file.path)
                    let check: SophonCachedFileCheck
                    if recheckPaths.contains(file.path) { check = .repairDamagedChunks }
                    else { check = freshInstall ? .atInstallCommit : .beforeStaging }
                    let state = try prepareDownloadFile(file, location: location, cache: cache, check: check)
                    keys.insert(location.key)
                    await report(state.reusedBytes)
                    if state.missing.isEmpty {
                        try await finish(state)
                        continue
                    }
                    active[fileIndex] = state
                    for chunkIndex in state.missing {
                        let chunk = file.chunks[chunkIndex]
                        let memory = Self.downloadMemory(for: chunk)
                        while inFlight >= SophonChunkTransport.maximumConcurrentRequests ||
                              (buffered > 0 && buffered + memory > maxBuffered) {
                            if readyCount > 0 && buffered + memory > maxBuffered {
                                try await drainReady()
                            } else {
                                try await consume(group.next()!)
                            }
                        }
                        try Task.checkCancellation()
                        try await spaceCheck?(pendingWrite + chunk.uncompressedSize)
                        buffered += memory
                        pendingWrite += chunk.uncompressedSize
                        inFlight += 1
                        group.addTask {
                            let data = try await Self.downloadChunk(chunk, category: category, transport: transport)
                            return SophonDownloadedChunk(fileIndex: fileIndex, chunkIndex: chunkIndex, data: data)
                        }
                        if inFlight == 1 { await report(0) }
                    }
                }
                while let result = try await group.next() {
                    try await consume(result)
                }
            } catch {
                // Stop and join network tasks before saving the resume state.
                group.cancelAll()
                try? await group.waitForAll()

                // Persist the already written part of the last checkpoint batch
                // on cancellation or a different file's download failure.
                var checkpointError: Error?
                if error is CancellationError {
                    do { try await drainReady(finishing: false) } catch { checkpointError = error }
                }
                for state in active.values {
                    defer { try? state.writer?.close() }
                    do { try state.flush(to: cache) } catch { checkpointError = error }
                }
                throw checkpointError ?? error
            }
            return keys
        }
    }

    nonisolated private static func downloadMemory(for chunk: SophonChunk) -> UInt64 {
        // A range transfer may briefly hold both pieces and their assembly.
        chunk.compressedSize * 2 + chunk.uncompressedSize
    }

    private func prepareDownloadFile(_ file: SophonFile, location: (key: String, data: URL, checkpoint: URL),
                                     cache: SophonResumeCache, check: SophonCachedFileCheck) throws -> SophonDownloadFile {
        let exists = fm.fileExists(atPath: location.data.path)
        var checkpoint = try cache.checkpoint(at: location.checkpoint, key: location.key,
                                              count: file.chunks.count, dataExists: exists)
        if !exists {
            try createResumeFile(location.data)
            checkpoint.bits = Data(count: checkpoint.bits.count)
            return SophonDownloadFile(file: file, dataURL: location.data, checkpointURL: location.checkpoint,
                                      checkpoint: checkpoint, missing: Array(file.chunks.indices), reusedBytes: 0)
        }
        let size = (try fm.attributesOfItem(atPath: location.data.path)[.size] as? NSNumber)?.uint64Value ?? 0
        if check == .beforeStaging, size == file.size, file.chunks.indices.allSatisfy(checkpoint.contains),
           try fileMD5(location.data) == file.md5.lowercased() {
            // Staging callers can authenticate an intact file in a single read.
            return SophonDownloadFile(file: file, dataURL: location.data, checkpointURL: location.checkpoint,
                                      checkpoint: checkpoint, missing: [],
                                      reusedBytes: file.chunks.reduce(0) { $0 + Int64($1.compressedSize) },
                                      wholeFileVerified: true)
        }
        var missing: [Int] = []
        var reused: Int64 = 0
        let previousBits = checkpoint.bits
        let reader = check == .atInstallCommit ? nil : try StreamingFileHasher<Insecure.MD5>(path: location.data.path)
        defer { reader?.close() }
        for (index, chunk) in file.chunks.enumerated() {
            try Task.checkCancellation()
            // Only bytes covered by both the on-disk checkpoint and the file
            // length can be reused. Fresh installs check their content at commit.
            if checkpoint.contains(index), chunk.offset + chunk.uncompressedSize <= size {
                if let reader {
                    let result = try reader.hash(offset: chunk.offset, length: chunk.uncompressedSize)
                    if result.bytes != chunk.uncompressedSize || result.digest != chunk.md5.lowercased() {
                        checkpoint.set(index, false)
                        missing.append(index)
                        continue
                    }
                }
                reused += Int64(chunk.compressedSize)
            } else {
                checkpoint.set(index, false)
                missing.append(index)
            }
        }
        if check == .repairDamagedChunks, previousBits != checkpoint.bits {
            // A pause before the first repair response must retain the newly discovered holes.
            try cache.save(checkpoint, to: location.checkpoint)
        }
        let state = SophonDownloadFile(file: file, dataURL: location.data, checkpointURL: location.checkpoint,
                                       checkpoint: checkpoint, missing: missing, reusedBytes: reused)
        if size != file.size && missing.isEmpty {
            state.writer = try openResumeFile(location.data, writing: true)
        }
        return state
    }

    nonisolated static func downloadChunk(_ chunk: SophonChunk, category: SophonCategory,
                                                  transport: SophonChunkTransport) async throws -> Data {
        let urlString = category.chunkPrefix.appendingPathComponent(chunk.name).absoluteString + category.chunkSuffix
        guard let url = URL(string: urlString) else { throw SophonProtocolError.corrupt("无效的分块地址") }
        var lastError: Error = SophonProtocolError.invalidResponse("分块下载失败")
        for attempt in 0..<3 {
            do {
                try Task.checkCancellation()
                return try await transport.download(url, compressedSize: Int(chunk.compressedSize),
                                                    useSystemRoute: attempt == 2) { compressed in
                    guard UInt64(compressed.count) == chunk.compressedSize else {
                        throw SophonProtocolError.corrupt("下载分块长度不符")
                    }
                    return try autoreleasepool {
                        let data = try SophonZstd.decompress(compressed, expectedSize: Int(chunk.uncompressedSize))
                        guard SophonMetadataClient.md5(data) == chunk.md5.lowercased() else {
                            throw SophonProtocolError.corrupt("下载分块校验失败")
                        }
                        return data
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                lastError = error
                if attempt < 2 { try await Task.sleep(for: .seconds(1 << attempt)) }
            }
        }
        throw lastError
    }

}
