import Foundation
import CryptoKit
import Darwin

/// Persistent, content-verified download staging. This directory is separate
/// from the commit journal so an interrupted download never blocks launching an
/// otherwise unchanged installation. It contains no trusted installation state.
nonisolated struct SophonResumeCache {
    static let directoryName = ".miplay-sophon-download"
    private static let formatVersion = 1
    private let manager = FileManager.default
    let root: URL
    let context: URL
    private let expectedKeys: Set<String>

    private struct Owner: Codable, Equatable {
        let format: Int
        let game: GameType
        let region: String
        let destination: String
    }
    private struct Context: Codable, Equatable {
        let format: Int
        let identity: String
        let keys: [String]?
        /// The digest remains the directory identity. Keeping its input lets
        /// finalization recognize an older manifest for the same release.
        let installIdentity: String?
    }
    struct Checkpoint: Codable {
        let format: Int
        let key: String
        var bits: Data

        func contains(_ index: Int) -> Bool {
            bits[index / 8] & (UInt8(1) << (index % 8)) != 0
        }

        mutating func set(_ index: Int, _ value: Bool) {
            let mask = UInt8(1) << (index % 8)
            if value { bits[index / 8] |= mask } else { bits[index / 8] &= ~mask }
        }
    }

    /// Checks ownership; only an entirely empty ownerless cache can be adopted.
    static func isOwned(at destination: URL, game: GameType, region: GameClientRegion = .cn) throws -> Bool {
        let root = destination.appendingPathComponent(directoryName, isDirectory: true)
        guard exists(root) else { return false }
        try requireDirectory(root)
        let marker = root.appendingPathComponent("owner.json")
        if !exists(marker) {
            // A crash may occur after mkdir but before creating the owner.
            // Only an actually empty directory can safely be adopted.
            guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
                throw SophonProtocolError.corrupt("续传缓存缺少归属信息")
            }
            let owner = Owner(format: formatVersion, game: game, region: region.rawValue, destination: destination.path)
            try JSONEncoder().encode(owner).write(to: marker, options: .atomic)
        }
        try requireRegular(marker)
        let owner = try JSONDecoder().decode(Owner.self, from: Data(contentsOf: marker))
        guard owner == Owner(format: formatVersion, game: game, region: region.rawValue, destination: destination.path) else {
            throw SophonProtocolError.corrupt("续传缓存与游戏或安装目录不匹配")
        }
        return true
    }

    /// Context identities already include their client region. Hand off the
    /// container without invalidating or deleting another region's resources.
    static func handoffRegion(at destination: URL, game: GameType, from source: GameClientRegion,
                              to target: GameClientRegion, commit: Bool) throws {
        let root = destination.appendingPathComponent(directoryName, isDirectory: true)
        guard exists(root) else { return }
        try requireDirectory(root)
        let marker = root.appendingPathComponent("owner.json")
        guard exists(marker) else {
            guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
                throw SophonProtocolError.corrupt("续传缓存缺少归属信息")
            }
            return
        }
        try requireRegular(marker)
        guard !exists(root.appendingPathComponent("committed-install.json")) else {
            throw SophonProtocolError.corrupt("请先完成原安装登记，再开始转服")
        }
        let owner = try JSONDecoder().decode(Owner.self, from: Data(contentsOf: marker))
        let next = Owner(format: formatVersion, game: game, region: target.rawValue, destination: destination.path)
        if commit, owner == next { return }
        guard owner.format == formatVersion, owner.game == game,
              owner.region == source.rawValue || (commit && owner.region == target.rawValue),
              let resolved = realpath(owner.destination, nil) else {
            throw SophonProtocolError.corrupt("续传缓存与源区服或游戏目录不匹配")
        }
        defer { free(resolved) }
        guard String(cString: resolved) == destination.path else {
            throw SophonProtocolError.corrupt("续传缓存与源区服或游戏目录不匹配")
        }
        if commit {
            try JSONEncoder().encode(next).write(to: marker, options: .atomic)
            let handle = try FileHandle(forReadingFrom: marker)
            defer { try? handle.close() }
            try handle.synchronize()
        }
    }

    /// A patch-only predownload has no FULL file list. The same context can be
    /// populated with that list when the release is installed.
    static func open(destination: URL, game: GameType, region: GameClientRegion = .cn, identity: String, filePaths: [String]?) throws -> SophonResumeCache {
        let fm = FileManager.default
        let root = destination.appendingPathComponent(directoryName, isDirectory: true)
        try ensureOwnedRoot(destination: destination, game: game, region: region)
        let contexts = root.appendingPathComponent("contexts", isDirectory: true)
        try ensureDirectory(contexts)
        let contextID = hash(identity)
        let context = contexts.appendingPathComponent(contextID, isDirectory: true)
        try ensureDirectory(context)
        let keys = filePaths.map { $0.map(hash).sorted() }
        if let keys, Set(keys).count != keys.count { throw SophonProtocolError.corrupt("续传文件标识冲突") }
        let expected = Context(format: formatVersion, identity: contextID, keys: keys, installIdentity: identity)
        let marker = context.appendingPathComponent("context.json")
        if exists(marker) {
            try requireRegular(marker)
            let stored = try JSONDecoder().decode(Context.self, from: Data(contentsOf: marker))
            guard stored.format == expected.format, stored.identity == expected.identity,
                  keys == nil || stored.keys == nil || stored.keys == keys,
                  stored.installIdentity == nil || stored.installIdentity == identity else {
                throw SophonProtocolError.corrupt("续传上下文与官方清单不匹配")
            }
            if stored.installIdentity == nil || (stored.keys == nil && keys != nil) {
                let upgraded = Context(format: formatVersion, identity: contextID, keys: stored.keys ?? keys, installIdentity: identity)
                try JSONEncoder().encode(upgraded).write(to: marker, options: .atomic)
            }
        } else {
            let contents = try fm.contentsOfDirectory(atPath: context.path)
            guard contents.isEmpty else { throw SophonProtocolError.corrupt("续传上下文缺少归属信息") }
            try JSONEncoder().encode(expected).write(to: marker, options: .atomic)
        }
        try ensureDirectory(context.appendingPathComponent("files", isDirectory: true))
        return SophonResumeCache(root: root, context: context, expectedKeys: Set(keys ?? []))
    }

    /// Establish the owner marker without adopting a non-empty unknown folder.
    static func ensureOwnedRoot(destination: URL, game: GameType, region: GameClientRegion = .cn) throws {
        let fm = FileManager.default
        let root = destination.appendingPathComponent(directoryName, isDirectory: true)
        if !exists(root) {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            do {
                let owner = Owner(format: formatVersion, game: game, region: region.rawValue, destination: destination.path)
                try JSONEncoder().encode(owner).write(to: root.appendingPathComponent("owner.json"), options: .atomic)
            } catch {
                if (try? fm.contentsOfDirectory(atPath: root.path).isEmpty) == true { try? fm.removeItem(at: root) }
                throw error
            }
        }
        guard try isOwned(at: destination, game: game, region: region) else { throw SophonProtocolError.corrupt("续传缓存不可用") }
    }

    /// Clean only a completely empty cache shell after its receipt was removed.
    static func cleanupEmptyOwnedRoot(destination: URL, game: GameType, region: GameClientRegion = .cn) throws {
        guard try isOwned(at: destination, game: game, region: region) else { return }
        let fm = FileManager.default
        let root = destination.appendingPathComponent(directoryName, isDirectory: true)
        var contents = Set(try fm.contentsOfDirectory(atPath: root.path))
        if contents == ["contexts", "owner.json"] {
            let contexts = root.appendingPathComponent("contexts", isDirectory: true)
            try requireDirectory(contexts)
            guard try fm.contentsOfDirectory(atPath: contexts.path).isEmpty else { return }
            try fm.removeItem(at: contexts)
            contents.remove("contexts")
        }
        guard contents == ["owner.json"] else { return }
        let owner = root.appendingPathComponent("owner.json")
        try requireRegular(owner)
        try fm.removeItem(at: owner)
        if try fm.contentsOfDirectory(atPath: root.path).isEmpty { try fm.removeItem(at: root) }
    }

    private struct InstallIdentity: Decodable {
        let game: GameType
        let region: String
        let mode: String
        let targetVersion: String
    }

    /// Called only after the installed release and registry state committed.
    /// Legacy hash-only markers can still be matched by the committed journal;
    /// richer markers also cover predownloads made with an older manifest.
    static func cleanupCommittedUpdate(destination: URL, game: GameType, region: GameClientRegion = .cn, identity: String,
                                       targetVersion: String) -> [String] {
        let fm = FileManager.default
        let root = destination.appendingPathComponent(directoryName, isDirectory: true)
        guard exists(root) else { return [] }
        var warnings: [String] = []
        do {
            guard try isOwned(at: destination, game: game, region: region) else { return [] }
            let contexts = root.appendingPathComponent("contexts", isDirectory: true)
            guard exists(contexts) else { return [] }
            try requireDirectory(contexts)
            for name in try fm.contentsOfDirectory(atPath: contexts.path) {
                guard name.count == 64, name.allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
                let context = contexts.appendingPathComponent(name, isDirectory: true)
                do {
                    try requireDirectory(context)
                    let marker = context.appendingPathComponent("context.json")
                    try requireRegular(marker)
                    let attrs = try fm.attributesOfItem(atPath: marker.path)
                    guard let length = (attrs[.size] as? NSNumber)?.intValue, length <= 32 * 1024 * 1024 else { continue }
                    let stored = try JSONDecoder().decode(Context.self, from: Data(contentsOf: marker))
                    let keys = stored.keys ?? []
                    guard stored.format == formatVersion, stored.identity == name,
                          keys.count <= 200_000, Set(keys).count == keys.count,
                          keys.allSatisfy({ $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) } }) else { continue }
                    let exact = name == hash(identity)
                    let matchesRelease: Bool
                    if let raw = stored.installIdentity, hash(raw) == name,
                       let decoded = try? JSONDecoder().decode(InstallIdentity.self, from: Data(raw.utf8)) {
                        matchesRelease = decoded.game == game && decoded.region == region.rawValue && decoded.mode == "update"
                            && decoded.targetVersion == targetVersion
                    } else { matchesRelease = false }
                    guard exact || matchesRelease else { continue }
                    let cache = SophonResumeCache(root: root, context: context, expectedKeys: Set(keys))
                    let patches = context.appendingPathComponent("patches", isDirectory: true)
                    if exists(patches) { _ = try SophonPatchCache.cleanupCommittedContext(at: patches) }
                    try cache.cleanup(ownedKeys: Set(keys))
                    if exists(context) { warnings.append("已保留无法确认归属的预下载缓存：\(name.prefix(12))") }
                } catch { warnings.append("预下载缓存清理未完成：\(error.localizedDescription)") }
            }
            try cleanupEmptyOwnedRoot(destination: destination, game: game, region: region)
        } catch { warnings.append("预下载缓存清理未完成：\(error.localizedDescription)") }
        return warnings
    }

    func locations(for path: String) throws -> (key: String, data: URL, checkpoint: URL) {
        try validateAncestors()
        let key = Self.hash(path)
        guard expectedKeys.contains(key) else { throw SophonProtocolError.corrupt("续传文件不属于当前清单") }
        let directory = context.appendingPathComponent("files", isDirectory: true)
        try Self.requireDirectory(directory)
        let data = directory.appendingPathComponent(key + ".data")
        let legacy = directory.appendingPathComponent(key + ".json")
        let current = directory.appendingPathComponent(key + ".resume")
        let checkpoint: URL
        if Self.exists(legacy) {
            guard !Self.exists(current) else { throw SophonProtocolError.corrupt("存在冲突的续传记录，已保留现有文件") }
            checkpoint = legacy
        } else {
            checkpoint = current
        }
        if Self.exists(data) { try Self.requireRegular(data) }
        if Self.exists(checkpoint) { try Self.requireRegular(checkpoint) }
        return (key, data, checkpoint)
    }

    func checkpoint(at url: URL, key: String, count: Int, dataExists: Bool) throws -> Checkpoint {
        try validateAncestors()
        let byteCount = (count + 7) / 8
        let initial = Checkpoint(format: Self.formatVersion, key: key, bits: Data(count: byteCount))
        guard Self.exists(url) else {
            guard !dataExists else { throw SophonProtocolError.corrupt("续传缓存数据缺少归属记录") }
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw Self.posixError(at: url) }
            guard Darwin.close(fd) == 0 else { throw Self.posixError(at: url) }
            try Self.synchronizeDirectory(url.deletingLastPathComponent())
            return initial
        }
        try Self.requireRegular(url)
        let attrs = try manager.attributesOfItem(atPath: url.path)
        // An empty marker is used both for an initial checkpoint and after a
        // filling the file. Existing bytes are only candidates until verified
        // against the manifest by the downloader or the fresh-install commit.
        if url.pathExtension == "resume", (attrs[.size] as? NSNumber)?.intValue == 0 {
            return Checkpoint(format: Self.formatVersion, key: key,
                              bits: Data(repeating: dataExists ? 0xff : 0, count: byteCount))
        }
        guard ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= byteCount * 4 + 2048 else {
            throw SophonProtocolError.corrupt("续传缓存记录无效")
        }
        guard let decoded = try? JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: url)),
              decoded.format == Self.formatVersion, decoded.key == key, decoded.bits.count == byteCount else {
            throw SophonProtocolError.corrupt("续传缓存记录损坏，已保留现有文件")
        }
        return decoded
    }

    /// Conservative estimate from persisted checkpoints and actual file
    /// lengths. Flagged chunks are rehashed by the downloader before use;
    /// a separate per-batch free-space check covers corrupt checkpoints and
    /// concurrent changes in available space.
    func estimatedRemainingBytes(for file: SophonFile) throws -> UInt64 {
        let location = try locations(for: file.path)
        guard Self.exists(location.data) else { return file.size }
        let checkpoint = try checkpoint(at: location.checkpoint, key: location.key,
                                        count: file.chunks.count, dataExists: true)
        let attrs = try manager.attributesOfItem(atPath: location.data.path)
        let currentSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        var remaining: UInt64 = 0
        for (index, chunk) in file.chunks.enumerated() {
            let end = chunk.offset + chunk.uncompressedSize
            if checkpoint.contains(index), end <= currentSize { continue }
            guard remaining <= UInt64.max - chunk.uncompressedSize else {
                throw SophonProtocolError.corrupt("预下载资源大小溢出")
            }
            remaining += chunk.uncompressedSize
        }
        return remaining
    }

    func save(_ checkpoint: Checkpoint, to url: URL) throws {
        try validateAncestors()
        if Self.exists(url) { try Self.requireRegular(url) }
        try JSONEncoder().encode(checkpoint).write(to: url, options: .atomic)
    }

    /// A completed bitmap can cost an entire allocation unit per game asset
    /// on exFAT. Keep its directory entry as the ownership marker. The old
    /// bitmap and the compact form are both safe to reopen across a crash.
    func compactCompleted(_ url: URL) throws {
        guard url.pathExtension == "resume" else { return }
        try validateAncestors()
        let fd = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError(at: url) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.posixError(at: url) }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw SophonProtocolError.corrupt("续传缓存文件不是可安全写入的独立文件")
        }
        if info.st_size > 0, ftruncate(fd, 0) != 0 { throw Self.posixError(at: url) }
    }

    private static func posixError(at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
    }

    static func synchronizeDirectory(_ directory: URL) throws {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(at: directory) }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw posixError(at: directory) }
    }

    /// Remove only files explicitly named by the validated context manifest.
    /// Unknown or symbolic-link entries are left alone and prevent directory removal.
    func cleanup(ownedKeys: Set<String>, preservingContext: Bool = false) throws {
        try validateAncestors()
        guard ownedKeys.isSubset(of: expectedKeys) else { throw SophonProtocolError.corrupt("续传清理范围无效") }
        let directory = context.appendingPathComponent("files", isDirectory: true)
        try Self.requireDirectory(directory)
        for key in ownedKeys {
            let legacy = directory.appendingPathComponent(key + ".json")
            let current = directory.appendingPathComponent(key + ".resume")
            guard !(Self.exists(legacy) && Self.exists(current)) else {
                throw SophonProtocolError.corrupt("存在冲突的续传记录，已保留现有文件")
            }
            for suffix in [".data", ".json", ".resume"] {
                let url = directory.appendingPathComponent(key + suffix)
                if Self.exists(url) {
                    try Self.requireRegular(url)
                    try manager.removeItem(at: url)
                }
            }
        }
        if preservingContext { return }
        guard try manager.contentsOfDirectory(atPath: directory.path).isEmpty else { return }
        guard Set(try manager.contentsOfDirectory(atPath: context.path)) == ["files", "context.json"] else { return }
        try manager.removeItem(at: directory)
        let marker = context.appendingPathComponent("context.json")
        try Self.requireRegular(marker)
        try manager.removeItem(at: marker)
        guard try manager.contentsOfDirectory(atPath: context.path).isEmpty else { return }
        try manager.removeItem(at: context)
        let contexts = root.appendingPathComponent("contexts", isDirectory: true)
        guard try manager.contentsOfDirectory(atPath: contexts.path).isEmpty else { return }
        guard Set(try manager.contentsOfDirectory(atPath: root.path)) == ["contexts", "owner.json"] else { return }
        try manager.removeItem(at: contexts)
        let owner = root.appendingPathComponent("owner.json")
        try Self.requireRegular(owner)
        try manager.removeItem(at: owner)
        if try manager.contentsOfDirectory(atPath: root.path).isEmpty { try manager.removeItem(at: root) }
    }

    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).lowercaseHexString
    }
    private func validateAncestors() throws {
        try Self.requireDirectory(root)
        try Self.requireRegular(root.appendingPathComponent("owner.json"))
        try Self.requireDirectory(root.appendingPathComponent("contexts", isDirectory: true))
        try Self.requireDirectory(context)
        try Self.requireRegular(context.appendingPathComponent("context.json"))
        try Self.requireDirectory(context.appendingPathComponent("files", isDirectory: true))
    }
    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
    private static func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if exists(url) { try requireDirectory(url) }
        else { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
    }
    private static func requireDirectory(_ url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw SophonProtocolError.corrupt("续传目录无效或包含符号链接")
        }
    }
    private static func requireRegular(_ url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else {
            throw SophonProtocolError.corrupt("续传文件无效或为符号链接")
        }
    }
}
