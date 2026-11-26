import CryptoKit
import Darwin
import Foundation

@_silgen_name("miplay_wine_cdc_inflate")
nonisolated private func inflateWineCDCPatch(
    _ input: Int32, _ output: Int32, _ maximumOutput: Int64, _ expectedInput: Int64,
    _ inspect: @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int) -> Int32,
    _ context: UnsafeMutableRawPointer?
) -> Int32

/// Restores a pinned 4 KiB content-defined differential archive. The caller
/// owns the empty staging directory and publishes it only after validation.
nonisolated enum WineCDCPatch {
    static let magic = Data("MIPCDCF1".utf8)
    private static let headerSize = 12
    private static let maxManifest = 16 * 1024 * 1024
    private static let maxArchive: Int64 = 512 * 1024 * 1024
    private static let maxExpanded: Int64 = 1024 * 1024 * 1024
    private static let maxEntryCount = 30_000
    private static let maxChunkCount = 1_000_000
    private static let maxChunkSize = 16 * 1024

    enum Failure: Error, LocalizedError {
        case authentication, malformed, baseMismatch(String), targetMismatch(String)

        var errorDescription: String? {
            switch self {
            case .authentication: return "Wine CDC archive authentication failed"
            case .malformed: return "Wine CDC archive has an invalid format or filesystem layout"
            case .baseMismatch(let path): return "Wine CDC baseline mismatch: \(path)"
            case .targetMismatch(let path): return "Wine CDC restored file mismatch: \(path)"
            }
        }
    }

    private struct Manifest: Decodable {
        let baseFiles: [BaseFile]
        let entries: [Entry]
        let payloadSize: Int64
    }

    private struct BaseFile: Decodable {
        let path: String
        let size: Int64
        let sha256: String
    }

    private struct Entry: Decodable {
        enum Kind: String, Decodable { case directory, file, symlink }
        let path: String
        let type: Kind
        let mode: UInt16
        let mtimeNS: Int64?
        let xattrs: [String: Data]?
        let size: Int64?
        let sha256: String?
        let chunks: [Chunk]?
        let target: String?
    }

    private struct Chunk: Decodable {
        let sourceIndex: Int
        let offset: Int64
        let length: Int

        init(from decoder: any Decoder) throws {
            var values = try decoder.unkeyedContainer()
            sourceIndex = try values.decode(Int.self)
            offset = try values.decode(Int64.self)
            length = try values.decode(Int.self)
            guard values.isAtEnd else { throw Failure.malformed }
        }
    }

    private final class ArchiveVerification {
        var hash = SHA256()
    }

    static func restore(
        archive: URL, expectedSize: Int64, expectedSHA256: String,
        base: URL, destination: URL
    ) throws {
        let fm = FileManager.default
        let destination = destination.standardizedFileURL
        guard fm.fileExists(atPath: destination.path),
              destination.resolvingSymlinksInPath().path == destination.path,
              try fm.contentsOfDirectory(atPath: destination.path).isEmpty else { throw Failure.malformed }
        let baseRoot = try openDirectory(base.resolvingSymlinksInPath())
        defer { Darwin.close(baseRoot) }

        try withVerifiedArchive(archive, expectedSize: expectedSize, expectedSHA256: expectedSHA256,
                                temporaryDirectory: destination.deletingLastPathComponent()) { manifest, payload, payloadStart in
            let baseline = Baseline(root: baseRoot, files: manifest.baseFiles)
            try rebuild(manifest, baseline: baseline, payload: payload, payloadStart: payloadStart, destination: destination)
        }
    }

    /// Checks that the pinned delta can read every baseline file before
    /// maintenance retires the expanded runtime. No target tree is created.
    static func verifyBaseline(
        archive: URL, expectedSize: Int64, expectedSHA256: String,
        base: URL, temporaryDirectory: URL
    ) throws {
        let baseRoot = try openDirectory(base.resolvingSymlinksInPath())
        defer { Darwin.close(baseRoot) }
        try withVerifiedArchive(archive, expectedSize: expectedSize, expectedSHA256: expectedSHA256,
                                temporaryDirectory: temporaryDirectory) { manifest, _, _ in
            let baseline = Baseline(root: baseRoot, files: manifest.baseFiles)
            let scratch = UnsafeMutableRawPointer.allocate(byteCount: StreamingFileHasher<SHA256>.bufferSize, alignment: 16)
            defer { scratch.deallocate() }
            for index in manifest.baseFiles.indices {
                try Task.checkCancellation()
                _ = try baseline.open(index, scratch: scratch)
            }
        }
    }

    private static func withVerifiedArchive(
        _ archive: URL, expectedSize: Int64, expectedSHA256: String, temporaryDirectory: URL,
        consume: (Manifest, Int32, Int64) throws -> Void
    ) throws {
        try Task.checkCancellation()
        guard validSHA(expectedSHA256), (1...maxArchive).contains(expectedSize) else { throw Failure.authentication }
        let archiveFD = try openRegular(archive)
        defer { Darwin.close(archiveFD) }
        guard try regularSize(archiveFD) == expectedSize else { throw Failure.authentication }

        // The inflated payload must support random access. Use an unlinked
        // sibling file so cancellation or a crash cannot leave a second cache.
        let temporary = temporaryDirectory.appendingPathComponent(".cdc-\(UUID().uuidString)")
        let inflatedFD = Darwin.open(temporary.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard inflatedFD >= 0 else { throw ioError() }
        defer { Darwin.close(inflatedFD) }
        guard Darwin.unlink(temporary.path) == 0 else { throw ioError() }

        let verification = ArchiveVerification()
        let status = inflateWineCDCPatch(
            archiveFD, inflatedFD, maxExpanded, expectedSize,
            { opaque, bytes, size in
                guard let opaque, let bytes else { return EINVAL }
                guard !Task.isCancelled else { return ECANCELED }
                let verification = Unmanaged<ArchiveVerification>.fromOpaque(opaque).takeUnretainedValue()
                verification.hash.update(bufferPointer: UnsafeRawBufferPointer(start: bytes, count: size))
                return 0
            },
            Unmanaged.passUnretained(verification).toOpaque()
        )
        try Task.checkCancellation()
        if status == EILSEQ || status == EFBIG { throw Failure.malformed }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        guard verification.hash.finalize().lowercaseHexString == expectedSHA256 else { throw Failure.authentication }

        let header = try readData(inflatedFD, length: headerSize, offset: 0)
        guard header.prefix(magic.count) == magic else { throw Failure.malformed }
        let manifestLength = Int(header.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: magic.count, as: UInt32.self).littleEndian
        })
        guard (1...maxManifest).contains(manifestLength) else { throw Failure.malformed }
        let document = try readData(inflatedFD, length: manifestLength, offset: Int64(headerSize))
        let manifest = try JSONDecoder().decode(Manifest.self, from: document)
        let payloadStart = Int64(headerSize + manifestLength)
        guard manifest.payloadSize == (try regularSize(inflatedFD)) - payloadStart else { throw Failure.malformed }
        try validate(manifest)
        try consume(manifest, inflatedFD, payloadStart)
    }

    private static func validate(_ manifest: Manifest) throws {
        guard !manifest.entries.isEmpty, manifest.entries.count <= maxEntryCount,
              manifest.baseFiles.count <= maxEntryCount, manifest.payloadSize >= 0 else { throw Failure.malformed }
        var paths = Set<String>()
        for file in manifest.baseFiles {
            guard safePath(file.path), paths.insert(file.path).inserted,
                  (1...maxExpanded).contains(file.size), validSHA(file.sha256) else { throw Failure.malformed }
        }
        var targetPaths: Set<String> = []
        var links: [String: String] = [:]
        var directories: Set<String> = []
        var previous: String?
        var totalBytes: Int64 = 0
        var totalChunks = 0
        for entry in manifest.entries {
            try Task.checkCancellation()
            guard safePath(entry.path), entry.mode <= 0o777,
                  previous?.utf8.lexicographicallyPrecedes(entry.path.utf8) ?? true,
                  targetPaths.insert(folded(entry.path)).inserted else { throw Failure.malformed }
            if let slash = entry.path.lastIndex(of: "/"), !directories.contains(String(entry.path[..<slash])) {
                throw Failure.malformed
            }
            previous = entry.path
            try validateMetadata(entry)
            switch entry.type {
            case .directory:
                guard entry.size == nil, entry.sha256 == nil, entry.chunks == nil, entry.target == nil else {
                    throw Failure.malformed
                }
                directories.insert(entry.path)
            case .symlink:
                guard let target = entry.target, safeLink(target),
                      entry.size == nil, entry.sha256 == nil, entry.chunks == nil else { throw Failure.malformed }
                links[folded(entry.path)] = target
            case .file:
                guard let size = entry.size, let digest = entry.sha256, validSHA(digest),
                      let chunks = entry.chunks, entry.target == nil,
                      size >= 0, size <= maxExpanded - totalBytes,
                      chunks.count <= maxChunkCount - totalChunks else { throw Failure.malformed }
                totalBytes += size
                totalChunks += chunks.count
                var length: Int64 = 0
                for chunk in chunks {
                    let sourceSize: Int64
                    if chunk.sourceIndex == -1 {
                        sourceSize = manifest.payloadSize
                    } else {
                        guard manifest.baseFiles.indices.contains(chunk.sourceIndex) else { throw Failure.malformed }
                        sourceSize = manifest.baseFiles[chunk.sourceIndex].size
                    }
                    guard (1...maxChunkSize).contains(chunk.length), chunk.offset >= 0,
                          chunk.offset <= sourceSize - Int64(chunk.length),
                          Int64(chunk.length) <= size - length else { throw Failure.malformed }
                    length += Int64(chunk.length)
                }
                guard length == size else { throw Failure.malformed }
            }
        }
        for path in links.keys {
            try validateLink(path, links: links)
        }
    }

    private static func validateMetadata(_ entry: Entry) throws {
        guard (entry.mtimeNS ?? 0) >= 0 else { throw Failure.malformed }
        for (name, value) in entry.xattrs ?? [:] {
            guard (1...127).contains(name.utf8.count), !name.utf8.contains(0),
                  value.count <= 64 * 1024 else { throw Failure.malformed }
        }
    }

    private static func safePath(_ path: String) -> Bool {
        guard (1...1023).contains(path.utf8.count), !path.utf8.contains(0), !path.contains("\\") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            (1...255).contains($0.utf8.count) && $0 != "." && $0 != ".."
        }
    }

    private static func safeLink(_ target: String) -> Bool {
        guard (1...1023).contains(target.utf8.count), !target.utf8.contains(0),
              !target.contains("\\"), !target.hasPrefix("/") else { return false }
        return target.split(separator: "/").allSatisfy { $0.utf8.count <= 255 }
    }

    private static func validateLink(_ path: String, links: [String: String]) throws {
        var pending = Array(path.split(separator: "/").reversed())
        var resolved: [Substring] = []
        var followed = 0
        while let part = pending.popLast() {
            if part == "." { continue }
            if part == ".." {
                guard !resolved.isEmpty else { throw Failure.malformed }
                resolved.removeLast()
                continue
            }
            resolved.append(part)
            guard let target = links[folded(resolved.joined(separator: "/"))] else { continue }
            followed += 1
            guard followed <= 40 else { throw Failure.malformed }
            resolved.removeLast()
            pending.append(contentsOf: target.split(separator: "/").reversed())
        }
    }

    private static func folded(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func validSHA(_ string: String) -> Bool {
        string.utf8.count == 64 && string.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        return fd
    }

    private static func openRegular(_ url: URL) throws -> Int32 {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        return fd
    }

    private static func regularSize(_ fd: Int32) throws -> Int64 {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Failure.malformed }
        return info.st_size
    }

    private static func ioError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func readData(_ fd: Int32, length: Int, offset: Int64) throws -> Data {
        var result = Data(count: length)
        try result.withUnsafeMutableBytes { try readExactly(fd, into: $0, offset: offset) }
        return result
    }

    private static func readExactly(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer, offset: Int64) throws {
        guard let bytes = buffer.baseAddress else { return }
        var consumed = 0
        while consumed < buffer.count {
            let count = Darwin.pread(fd, bytes + consumed, buffer.count - consumed, offset + Int64(consumed))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw ioError() }
            guard count > 0 else { throw Failure.malformed }
            consumed += count
        }
    }

    private static func writeAll(_ buffer: UnsafeRawBufferPointer, to fd: Int32) throws {
        guard let bytes = buffer.baseAddress else { return }
        var written = 0
        while written < buffer.count {
            let count = Darwin.write(fd, bytes + written, buffer.count - written)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw ioError() }
            written += count
        }
    }

    private static func rebuild(_ manifest: Manifest, baseline: Baseline, payload: Int32, payloadStart: Int64,
                                destination: URL) throws {
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: StreamingFileHasher<SHA256>.bufferSize, alignment: 16)
        defer { scratch.deallocate() }
        for entry in manifest.entries where entry.type != .symlink {
            try Task.checkCancellation()
            let target = destination.appendingPathComponent(entry.path)
            switch entry.type {
            case .directory:
                guard Darwin.mkdir(target.path, 0o700) == 0 else { throw ioError() }
            case .file:
                try writeFile(entry, at: target, baseline: baseline, payload: payload,
                              payloadStart: payloadStart, scratch: scratch)
                try restoreMetadata(entry, at: target)
            case .symlink:
                break
            }
        }
        // Writing files never traverses a symlink, including lexically safe
        // links that might be chained through another installed link.
        for entry in manifest.entries where entry.type == .symlink {
            try Task.checkCancellation()
            let target = destination.appendingPathComponent(entry.path)
            guard let link = entry.target, Darwin.symlink(link, target.path) == 0 else { throw ioError() }
            try restoreMetadata(entry, at: target)
        }
        for entry in manifest.entries.reversed() where entry.type == .directory {
            try Task.checkCancellation()
            try restoreMetadata(entry, at: destination.appendingPathComponent(entry.path))
        }
        // Lexically safe links may still escape via another link. Validate
        // the resolved path only after the complete directory tree exists.
        for entry in manifest.entries where entry.type == .symlink {
            let target = destination.appendingPathComponent(entry.path)
            try WineGameEnvironmentStorage.requireContained(target.resolvingSymlinksInPath(), beneath: destination)
        }
    }

    private static func writeFile(_ entry: Entry, at target: URL, baseline: Baseline,
                                  payload: Int32, payloadStart: Int64, scratch: UnsafeMutableRawPointer) throws {
        guard let chunks = entry.chunks, let expectedDigest = entry.sha256 else { throw Failure.malformed }
        let output = Darwin.open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ioError() }
        defer { Darwin.close(output) }
        var digest = SHA256()
        for chunk in chunks {
            try Task.checkCancellation()
            let source = chunk.sourceIndex == -1 ? payload : try baseline.open(chunk.sourceIndex, scratch: scratch)
            let offset = chunk.sourceIndex == -1 ? payloadStart + chunk.offset : chunk.offset
            let buffer = UnsafeMutableRawBufferPointer(start: scratch, count: chunk.length)
            try readExactly(source, into: buffer, offset: offset)
            try writeAll(UnsafeRawBufferPointer(buffer), to: output)
            digest.update(bufferPointer: UnsafeRawBufferPointer(buffer))
        }
        guard digest.finalize().lowercaseHexString == expectedDigest else { throw Failure.targetMismatch(entry.path) }
    }

    private static func restoreMetadata(_ entry: Entry, at target: URL) throws {
        if entry.type != .symlink {
            guard Darwin.chmod(target.path, mode_t(entry.mode)) == 0 else { throw ioError() }
        }
        if let ns = entry.mtimeNS {
            let time = timespec(tv_sec: Int(ns / 1_000_000_000), tv_nsec: Int(ns % 1_000_000_000))
            let result = [time, time].withUnsafeBufferPointer {
                Darwin.utimensat(AT_FDCWD, target.path, $0.baseAddress, AT_SYMLINK_NOFOLLOW)
            }
            guard result == 0 else { throw ioError() }
        }
        for (name, value) in entry.xattrs ?? [:] {
            let result = value.withUnsafeBytes {
                Darwin.setxattr(target.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            guard result == 0 else { throw ioError() }
        }
    }

    private final class Baseline {
        let root: Int32
        let files: [BaseFile]
        var descriptors: [Int: Int32] = [:]
        var fifo: [Int] = []
        var verified: [Int: FileIdentity] = [:]

        struct FileIdentity: Equatable {
            let device: dev_t
            let inode: ino_t
            let size: Int64
            let changeSeconds: Int
            let changeNanoseconds: Int
            let modifiedSeconds: Int
            let modifiedNanoseconds: Int

            init(_ info: stat) {
                device = info.st_dev
                inode = info.st_ino
                size = info.st_size
                changeSeconds = info.st_ctimespec.tv_sec
                changeNanoseconds = info.st_ctimespec.tv_nsec
                modifiedSeconds = info.st_mtimespec.tv_sec
                modifiedNanoseconds = info.st_mtimespec.tv_nsec
            }
        }

        init(root: Int32, files: [BaseFile]) {
            self.root = root
            self.files = files
        }

        deinit { for descriptor in descriptors.values { Darwin.close(descriptor) } }

        func open(_ index: Int, scratch: UnsafeMutableRawPointer) throws -> Int32 {
            if let descriptor = descriptors[index] { return descriptor }
            let file = files[index]
            let fd = try openRelative(file.path)
            var canKeep = false
            defer { if !canKeep { Darwin.close(fd) } }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == file.size else {
                throw Failure.baseMismatch(file.path)
            }
            let identity = FileIdentity(info)
            if verified[index] != identity {
                var hash = SHA256()
                var offset: Int64 = 0
                while offset < file.size {
                    try Task.checkCancellation()
                    let count = Int(min(Int64(StreamingFileHasher<SHA256>.bufferSize), file.size - offset))
                    let buffer = UnsafeMutableRawBufferPointer(start: scratch, count: count)
                    try readExactly(fd, into: buffer, offset: offset)
                    hash.update(bufferPointer: UnsafeRawBufferPointer(buffer))
                    offset += Int64(count)
                }
                guard hash.finalize().lowercaseHexString == file.sha256,
                      fstat(fd, &info) == 0, FileIdentity(info) == identity else {
                    throw Failure.baseMismatch(file.path)
                }
                verified[index] = identity
            }
            if fifo.count == 128, let evicted = descriptors.removeValue(forKey: fifo.removeFirst()) {
                Darwin.close(evicted)
            }
            descriptors[index] = fd
            fifo.append(index)
            canKeep = true
            return fd
        }

        private func openRelative(_ path: String) throws -> Int32 {
            let components = path.split(separator: "/")
            guard let last = components.last else { throw Failure.malformed }
            var parent = root
            defer { if parent != root { Darwin.close(parent) } }
            for component in components.dropLast() {
                let next = Darwin.openat(parent, String(component), O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard next >= 0 else { throw Failure.baseMismatch(path) }
                if parent != root { Darwin.close(parent) }
                parent = next
            }
            let fd = Darwin.openat(parent, String(last), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw Failure.baseMismatch(path) }
            return fd
        }
    }
}
