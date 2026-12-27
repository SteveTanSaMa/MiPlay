import CryptoKit
import Darwin
import Foundation

/// User-selected libraries are immutable, per-game inputs. A separate journal
/// identifies the exact installed file to restore, independent of that selection.
nonisolated struct GameDLLReplacementStore: Sendable {
    struct Selection: Codable, Sendable, Equatable {
        let sha256: String
        let size: UInt64
    }

    private struct SelectionRecord: Codable { let selection: Selection? }
    private static let selectionLock = NSLock()

    struct Pending: Codable, Sendable, Equatable {
        let gameType: GameType
        let root: String
        let version: String?
        let officialSHA256: String
        let officialSize: UInt64
        let replacement: Selection
        let manifestSHA256: String?
    }

    struct Restoration: Sendable {
        let url: URL
        let pending: Pending

        func requireRoot(_ root: URL) throws {
            guard try GameDLLReplacementStore.canonicalRoot(root) == pending.root else {
                throw GameDLLReplacementStore.failure(root)
            }
        }

        func requireCurrentManifest(_ root: URL) throws {
            try requireRoot(root)
            if let expected = pending.manifestSHA256 {
                let manifest = root.appendingPathComponent("pkg_version")
                guard try GameDLLReplacementStore.digest(manifest).sha256 == expected else {
                    throw GameDLLReplacementStore.failure(manifest)
                }
            }
        }

        func persist() throws {
            if let saved: Pending = try GameDLLReplacementStore.read(Pending.self, at: url) {
                guard saved == pending else { throw GameDLLReplacementStore.failure(url) }
                return
            }
            try GameDLLReplacementStore.write(pending, to: url)
        }

        func clear() throws {
            guard let saved: Pending = try GameDLLReplacementStore.read(Pending.self, at: url) else { return }
            guard saved == pending else { throw GameDLLReplacementStore.failure(url) }
            try FileManager.default.removeItem(at: url)
        }
    }

    let support: URL

    init(support: URL) { self.support = support }

    func selection(for gameType: GameType) throws -> Selection? {
        try Self.withSelectionLock {
            let url = selectionURL(for: gameType)
            if let record = try Self.read(SelectionRecord.self, at: url) {
                if let selected = record.selection { try Self.validate(selected) }
                return record.selection
            }
            return try migrateLegacySelection(for: gameType)
        }
    }

    @concurrent func importLibrary(from source: URL, for gameType: GameType) async throws -> Selection {
        try Task.checkCancellation()
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        guard source.lastPathComponent.lowercased() == "mhypbase.dll" else { throw Self.failure(source) }
        let selected = try Self.digest(source)
        try Self.requirePE64(source)
        try copyImported(source, selection: selected, for: gameType)
        try Self.withSelectionLock {
            try Self.write(SelectionRecord(selection: selected), to: selectionURL(for: gameType))
        }
        return selected
    }

    func removeSelection(for gameType: GameType) throws {
        // Keep a tombstone so a previously migrated legacy file is not selected
        // again on the next launch. Backups and pending recovery remain intact.
        try Self.withSelectionLock {
            try Self.write(SelectionRecord(selection: nil), to: selectionURL(for: gameType))
        }
    }

    func hasWork(for game: Game, root: URL) throws -> Bool {
        if try selection(for: game.type) != nil { return true }
        if try Self.read(Pending.self, at: pendingURL(for: game.type, root: root)) != nil { return true }
        guard game.type == .zenlessZoneZero else { return false }
        return (try GameLaunchDLLReplacement.verified(
            root.appendingPathComponent("mhypbase.dll"), size: Self.legacyReplacement.size,
            sha256: Self.legacyReplacement.sha256)) != nil
    }

    func pendingRestoration(for game: Game, root: URL) throws -> GameLaunchDLLReplacement? {
        let url = try pendingURL(for: game.type, root: root)
        guard let pending = try Self.read(Pending.self, at: url) else {
            return try legacyPolicy(for: game, root: root)
        }
        try Self.validate(pending.replacement)
        guard pending.gameType == game.type, pending.root == (try Self.canonicalRoot(root)),
              Self.isDigest(pending.officialSHA256), pending.officialSize > 0 else { throw Self.failure(url) }
        let restoration = Restoration(url: url, pending: pending)
        let target = root.appendingPathComponent("mhypbase.dll")
        // A complete official update may have happened outside MiPlay. Only the
        // current manifest's verified DLL can supersede an old recovery record.
        if try GameLaunchDLLReplacement.verified(target, size: pending.officialSize, sha256: pending.officialSHA256) == nil,
           try GameLaunchDLLReplacement.verified(target, size: pending.replacement.size, sha256: pending.replacement.sha256) == nil,
           let binding = try? officialBinding(root: root),
           binding.selection.sha256 != pending.officialSHA256 {
            try restoration.clear()
            return nil
        }
        return policy(for: pending, restoration: restoration)
    }

    func configured(for game: Game, root: URL) throws -> GameLaunchDLLReplacement? {
        guard let selected = try selection(for: game.type) else { return nil }
        _ = try GameLaunchDLLReplacement.requireVerified(payloadURL(for: game.type, selection: selected),
                                                         size: selected.size, sha256: selected.sha256)
        let binding = try officialBinding(root: root)
        let pending = Pending(gameType: game.type, root: try Self.canonicalRoot(root), version: game.version,
                              officialSHA256: binding.selection.sha256, officialSize: binding.selection.size,
                              replacement: selected, manifestSHA256: binding.manifest)
        return policy(for: pending, restoration: Restoration(url: try pendingURL(for: game.type, root: root), pending: pending))
    }

    private func policy(for pending: Pending, restoration: Restoration) -> GameLaunchDLLReplacement {
        GameLaunchDLLReplacement(replacementURL: payloadURL(for: pending.gameType, selection: pending.replacement),
            backupURL: directory(for: pending.gameType).appendingPathComponent("official/\(pending.officialSHA256)/mhypbase.dll"),
            officialSHA256: pending.officialSHA256, officialSize: pending.officialSize,
            replacementSHA256: pending.replacement.sha256, replacementSize: pending.replacement.size, restoration: restoration)
    }

    private func officialBinding(root: URL) throws -> (selection: Selection, manifest: String) {
        let url = root.appendingPathComponent("pkg_version")
        let before = try Self.digest(url)
        let entries = try VersionChecker.parsePkgVersion(Data(contentsOf: url))
            .filter { $0.remoteName.lowercased() == "mhypbase.dll" }
        guard let entry = entries.first, entry.fileSize > 0,
              entries.allSatisfy({ $0.remoteName == entry.remoteName && $0.fileSize == entry.fileSize && $0.md5.lowercased() == entry.md5.lowercased() }) else {
            throw Self.failure(url)
        }
        let target = root.appendingPathComponent("mhypbase.dll")
        guard let stamp = try GameLaunchDLLReplacement.stamp(at: target), stamp.size == UInt64(entry.fileSize) else {
            throw Self.failure(target)
        }
        let hasher = try StreamingFileHasher<Insecure.MD5>(path: target.path)
        defer { hasher.close() }
        let result = try hasher.hash(length: stamp.size + 1)
        guard result.bytes == stamp.size, result.digest == entry.md5.lowercased() else { throw Self.failure(target) }
        let selected = try Self.digest(target)
        guard try GameLaunchDLLReplacement.stamp(at: target) == stamp, try Self.digest(url) == before else {
            throw Self.failure(target)
        }
        return (selected, before.sha256)
    }

    private func directory(for gameType: GameType) -> URL {
        support.appendingPathComponent("GameCompatibility/\(gameType.rawValue)", isDirectory: true)
    }

    private func selectionURL(for gameType: GameType) -> URL { directory(for: gameType).appendingPathComponent("selection.json") }

    private func payloadURL(for gameType: GameType, selection: Selection) -> URL {
        directory(for: gameType).appendingPathComponent("imports/\(selection.sha256)/mhypbase.dll")
    }

    private func pendingURL(for gameType: GameType, root: URL) throws -> URL {
        let key = SHA256.hash(data: Data(try Self.canonicalRoot(root).utf8)).lowercaseHexString
        return directory(for: gameType).appendingPathComponent("pending/\(key).json")
    }

    private func copyImported(_ source: URL, selection: Selection, for gameType: GameType) throws {
        let destination = payloadURL(for: gameType, selection: selection)
        if try GameLaunchDLLReplacement.stamp(at: destination) != nil {
            _ = try GameLaunchDLLReplacement.requireVerified(destination, size: selection.size, sha256: selection.sha256)
            return
        }
        let sourceStamp = try GameLaunchDLLReplacement.requireVerified(source, size: selection.size, sha256: selection.sha256)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try GameLaunchDLLReplacement.copyAtomically(from: source, sourceStamp: sourceStamp, to: destination,
                                                       replacing: nil, size: selection.size, sha256: selection.sha256)
        } catch {
            // Another import may have committed this exact content meanwhile.
            guard try GameLaunchDLLReplacement.verified(destination, size: selection.size, sha256: selection.sha256) != nil else {
                throw error
            }
        }
    }

    private static let legacyReplacement = Selection(sha256: "941558c9761eadecfebe13f5aeef131e35abf11370e0eb798cbc2d1e356f04f1", size: 24_056_296)
    private static let legacyOfficial = Selection(sha256: "cb96b55bb398fc4ecd6947f55dd184d9fed8a603618a3d89b7ee72e148237f84", size: 26_730_848)

    private func migrateLegacySelection(for gameType: GameType) throws -> Selection? {
        guard gameType == .zenlessZoneZero else { return nil }
        let source = directory(for: gameType).appendingPathComponent("3.3.0/replacement/mhypbase.dll")
        guard try GameLaunchDLLReplacement.stamp(at: source) != nil else { return nil }
        try copyImported(source, selection: Self.legacyReplacement, for: gameType)
        let url = selectionURL(for: gameType)
        do {
            try Self.write(SelectionRecord(selection: Self.legacyReplacement), to: url, exclusively: true)
            return Self.legacyReplacement
        } catch let error as POSIXError where error.code == .EEXIST {
            // An explicit import or removal from another app instance wins.
            let current = try Self.read(SelectionRecord.self, at: url)?.selection
            if let current { try Self.validate(current) }
            return current
        }
    }

    private func legacyPolicy(for game: Game, root: URL) throws -> GameLaunchDLLReplacement? {
        guard game.type == .zenlessZoneZero,
              try GameLaunchDLLReplacement.verified(root.appendingPathComponent("mhypbase.dll"), size: Self.legacyReplacement.size,
                                                     sha256: Self.legacyReplacement.sha256) != nil else { return nil }
        let oldBackup = directory(for: game.type).appendingPathComponent("3.3.0/official/mhypbase.dll")
        let stamp = try GameLaunchDLLReplacement.requireVerified(oldBackup, size: Self.legacyOfficial.size, sha256: Self.legacyOfficial.sha256)
        let pending = Pending(gameType: game.type, root: try Self.canonicalRoot(root), version: "3.3.0",
                              officialSHA256: Self.legacyOfficial.sha256, officialSize: Self.legacyOfficial.size,
                              replacement: Self.legacyReplacement, manifestSHA256: nil)
        let restoration = Restoration(url: try pendingURL(for: game.type, root: root), pending: pending)
        let policy = policy(for: pending, restoration: restoration)
        if try GameLaunchDLLReplacement.stamp(at: policy.backupURL) == nil {
            try FileManager.default.createDirectory(at: policy.backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try GameLaunchDLLReplacement.copyAtomically(from: oldBackup, sourceStamp: stamp, to: policy.backupURL,
                replacing: nil, size: Self.legacyOfficial.size, sha256: Self.legacyOfficial.sha256)
        }
        try restoration.persist()
        return policy
    }

    static func canonicalRoot(_ root: URL) throws -> String {
        guard root.isFileURL, let path = realpath(root.path, nil) else { throw failure(root) }
        defer { free(path) }
        return String(cString: path)
    }

    private static func digest(_ url: URL) throws -> Selection {
        guard let stamp = try GameLaunchDLLReplacement.stamp(at: url), stamp.size > 0 else { throw failure(url) }
        let hasher = try StreamingFileHasher<SHA256>(path: url.path)
        defer { hasher.close() }
        let result = try hasher.hash(length: stamp.size + 1)
        guard result.bytes == stamp.size, try GameLaunchDLLReplacement.stamp(at: url) == stamp else { throw failure(url) }
        return Selection(sha256: result.digest, size: stamp.size)
    }

    private static func requirePE64(_ url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let dos = try handle.read(upToCount: 64) ?? Data()
        guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { throw failure(url) }
        let offset = dos[60..<64].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << ($1.offset * 8) }
        guard offset >= 64, offset <= size, size - offset >= 26 else { throw failure(url) }
        try handle.seek(toOffset: offset)
        let pe = try handle.read(upToCount: 26) ?? Data()
        guard pe.count == 26, Array(pe.prefix(6)) == [0x50, 0x45, 0, 0, 0x64, 0x86],
              pe[23] & 0x20 != 0, pe[24] == 0x0b, pe[25] == 0x02 else { throw failure(url) }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private static func validate(_ selection: Selection) throws {
        guard isDigest(selection.sha256), selection.size > 0, selection.size < UInt64.max else { throw POSIXError(.EINVAL) }
    }

    private static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        guard let stamp = try GameLaunchDLLReplacement.stamp(at: url) else { return nil }
        guard stamp.size < 1024 * 1024 else { throw failure(url) }
        let data = try Data(contentsOf: url)
        guard try GameLaunchDLLReplacement.stamp(at: url) == stamp else { throw failure(url) }
        return try JSONDecoder().decode(type, from: data)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL, exclusively: Bool = false) throws {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { _ = try GameLaunchDLLReplacement.stamp(at: url) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".miplay-dll-record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try encoder.encode(value).write(to: temporary, options: .withoutOverwriting)
        let fd = open(temporary.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw failure(url) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw failure(url) }
        let renamed = exclusively ? renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) : rename(temporary.path, url.path)
        guard renamed == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw failure(url) }
        defer { close(parent) }
        guard fsync(parent) == 0 else { throw failure(url) }
    }

    private static func failure(_ url: URL) -> FileIntegrityVerifier.VerificationError {
        .readFailed(L10n.text("游戏文件校验失败：%@", url.path))
    }

    private static func withSelectionLock<T>(_ operation: () throws -> T) rethrows -> T {
        selectionLock.lock()
        defer { selectionLock.unlock() }
        return try operation()
    }
}
