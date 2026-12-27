import CryptoKit
import Darwin
import Foundation

/// Validates the package manifests shipped with the installed client while its
/// bookmark is held. Download caches and staged updates do not supply evidence.
nonisolated enum InstalledPackageIntegrityVerifier {
    private typealias Result = FileIntegrityVerifier.VerificationResult
    typealias Entry = VersionChecker.PkgVersionEntry

    struct Stamp: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified, modifiedNS, changed, changedNS: Int
        let birth, birthNS: Int?

        init(_ info: stat, includeBirthTime: Bool = false) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw POSIXError(.EINVAL) }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNS = info.st_ctimespec.tv_nsec
            birth = includeBirthTime ? info.st_birthtimespec.tv_sec : nil
            birthNS = includeBirthTime ? info.st_birthtimespec.tv_nsec : nil
        }

        init(_ fd: Int32, includeBirthTime: Bool = false) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
            try self.init(info, includeBirthTime: includeBirthTime)
        }

        /// Rename changes ctime but not content identity. Update commits use
        /// this comparison after the file has already been hashed once.
        func matchesContent(_ previous: Stamp) -> Bool {
            device == previous.device && inode == previous.inode && size == previous.size
                && modified == previous.modified && modifiedNS == previous.modifiedNS
                && birth == previous.birth && birthNS == previous.birthNS
        }

        func matchesCache(_ previous: Stamp, portable: Bool) -> Bool {
            guard portable else { return self == previous }
            // exFAT file IDs and device numbers can change after a remount.
            // The receipt's volume UUID and path bind these metadata stamps.
            return size == previous.size && modified == previous.modified && modifiedNS == previous.modifiedNS
                && changed == previous.changed && changedNS == previous.changedNS
                && birth == previous.birth && birthNS == previous.birthNS
        }
    }

    struct Identity: Codable, Equatable, Sendable {
        let game: String
        let root: String
        let version: String
        let manifests: [String: String]
        let volumeUUID: String?
    }

    struct Receipt: Codable, Sendable {
        let identity: Identity
        var files: [String: Stamp]
        var completed: Bool?
    }

    struct CacheVolume: Equatable, Sendable {
        let device: Int32
        let fileSystem: String
        let uuid: String?

        var isExFAT: Bool { fileSystem == "exfat" }
        var canCache: Bool { fileSystem == "apfs" || (isExFAT && uuid != nil) }

        static func read(at root: String) -> Self? {
            var volume = statfs(), info = stat()
            guard statfs(root, &volume) == 0, stat(root, &info) == 0 else { return nil }
            let fileSystem = withUnsafeBytes(of: &volume.f_fstypename) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            var uuid: String?
            if fileSystem == "exfat" {
                let values = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey])
                uuid = values?.volumeUUIDString.flatMap { UUID(uuidString: $0)?.uuidString }
            }
            return Self(device: info.st_dev, fileSystem: fileSystem, uuid: uuid)
        }
    }

    /// Read-only evidence from the installed version's own manifests and the
    /// last successful integrity pass. It lets update planning prove an
    /// unchanged target entry without hashing the same bytes again.
    struct LocalEvidence: Sendable {
        let root: String
        let localEntries: [String: Entry]
        let receipt: Receipt?
        let volume: CacheVolume?
        let allowReceipt: Bool

        func currentStamp(path: String) -> Stamp? {
            var info = stat()
            guard lstat(root + "/" + path, &info) == 0 else { return nil }
            return try? Stamp(info, includeBirthTime: volume?.isExFAT == true)
        }

        func declaredMD5(path: String) -> String? { localEntries[path.lowercased()]?.md5 }

        /// The installed file still matches the receipt from a previous pass,
        /// regardless of what the new release expects. Callers can then use
        /// the installed manifest digest instead of reading the file again.
        func verifiedLocalStamp(path: String) -> Stamp? {
            let key = path.lowercased()
            guard allowReceipt, let cached = receipt?.files[key] else { return nil }
            var info = stat()
            guard lstat(root + "/" + path, &info) == 0,
                  let stamp = try? Stamp(info, includeBirthTime: volume?.isExFAT == true),
                  stamp.device == volume?.device,
                  stamp.matchesCache(cached, portable: volume?.isExFAT == true) else { return nil }
            return stamp
        }

        /// True only when the installed manifest declares the same target
        /// digest, and the file's metadata still matches the receipt written
        /// after that manifest was verified.
        func verifiedStamp(path: String, targetSize: UInt64, targetMD5: String) -> Stamp? {
            let key = path.lowercased()
            guard allowReceipt,
                  let local = localEntries[key],
                  local.fileSize == Int64(targetSize),
                  local.md5.caseInsensitiveCompare(targetMD5) == .orderedSame,
                  let cached = receipt?.files[key] else { return nil }
            var info = stat()
            guard lstat(root + "/" + path, &info) == 0,
                  let stamp = try? Stamp(info, includeBirthTime: volume?.isExFAT == true),
                  stamp.device == volume?.device,
                  stamp.matchesCache(cached, portable: volume?.isExFAT == true) else { return nil }
            return stamp
        }
    }

    private struct PayloadVerification: Sendable {
        let result: Result
        let receipt: Receipt?
        let receiptPath: String?
    }

    @concurrent static func verify(gameType: GameType, root: URL, expectedVersion: String?, expectedExecutable: String? = nil,
                                  cacheDirectory: URL,
                                  forceFullScan: Bool = false,
                                  progress: (@Sendable (Double?) async -> Void)? = nil) async throws
        -> FileIntegrityVerifier.VerificationResult {
        do {
            try Task.checkCancellation()
            guard root.isFileURL, let canonical = realpath(root.path, nil) else { throw POSIXError(.ENOENT) }
            defer { free(canonical) }
            let path = String(cString: canonical)
            let names = try manifestNames(at: path)
            let config = try readMetadata(path + "/config.ini")
            let version = try installedVersion(config)
            guard expectedVersion == nil || expectedVersion == version else {
                throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("校验清单版本与当前游戏版本不匹配或无法确认"))
            }
            let executable: String?
            if let expectedExecutable {
                guard let canonical = realpath(expectedExecutable, nil) else {
                    throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("校验清单与游戏或版本不匹配"))
                }
                defer { free(canonical) }
                executable = String(cString: canonical)
            } else {
                executable = gameType.firstExistingExecutable(at: path)
            }
            var manifests: [String: String] = [:]
            var entries: [String: Entry] = [:]
            for name in names {
                let bytes = try readMetadata(path + "/" + name)
                manifests[name] = SHA256.hash(data: bytes).lowercaseHexString
                for entry in try VersionChecker.parsePkgVersion(bytes) {
                    let key = entry.remoteName.lowercased()
                    let components = entry.remoteName.split(separator: "/", omittingEmptySubsequences: false)
                    guard !entry.remoteName.contains("\0"), !entry.remoteName.contains(":"),
                          components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                          components.first?.lowercased() != SophonInstaller.resumeDirectoryName,
                          components.first?.lowercased() != SophonInstaller.transactionDirectoryName else {
                        throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("pkg_version 路径越界: %@", entry.remoteName))
                    }
                    if let previous = entries[key] {
                        guard previous.remoteName == entry.remoteName, previous.fileSize == entry.fileSize,
                              previous.md5.caseInsensitiveCompare(entry.md5) == .orderedSame else {
                            throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("pkg_version 条目字段无效"))
                        }
                    } else { entries[key] = entry }
                }
                if name == "pkg_version" {
                    // Bind the primary manifest to the same executable the launcher will open.
                    let allowed = Set(gameType.executableNames.map { $0.lowercased() })
                    let declared = entries.values.filter { allowed.contains($0.remoteName.split(separator: "/").last?.lowercased() ?? "") }
                    guard !declared.isEmpty,
                          executable == nil || declared.contains(where: {
                              URL(fileURLWithPath: path + "/" + $0.remoteName).path == executable
                          }) else {
                        throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("校验清单与游戏或版本不匹配"))
                    }
                }
            }
            let volume = CacheVolume.read(at: path)
            let identity = Identity(game: gameType.rawValue, root: path, version: version, manifests: manifests,
                                    volumeUUID: volume?.uuid)
            let payload = try await verifyPayload(entries: entries, identity: identity, volume: volume,
                                                 cacheDirectory: cacheDirectory, forceFullScan: forceFullScan, progress: progress)
            // Manifests or version may have changed while reading a large game.
            guard try manifestNames(at: path) == names, try readMetadata(path + "/config.ini") == config else {
                throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("校验清单与游戏或版本不匹配"))
            }
            for (name, digest) in manifests {
                try Task.checkCancellation()
                guard try SHA256.hash(data: readMetadata(path + "/" + name)).lowercaseHexString == digest else {
                    throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("校验清单与游戏或版本不匹配"))
                }
            }
            try Task.checkCancellation()
            guard volume == CacheVolume.read(at: path) else {
                throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("校验清单与游戏或版本不匹配"))
            }
            let result = payload.result
            if result.passed, var receipt = payload.receipt, receipt.completed != true, let path = payload.receiptPath {
                receipt.completed = true
                _ = saveReceipt(receipt, at: path)
            }
            if result.passed { await progress?(1) }
            return result
        } catch is CancellationError { throw CancellationError() }
        catch { return Result(status: .unsupported, totalFiles: 0, verifiedFiles: 0, errors: [error.localizedDescription]) }
    }

    private struct ManifestState {
        let path: String
        let names: [String]
        let config: Data
        let version: String
        let manifests: [String: String]
        let entries: [String: Entry]
    }

    /// Read the installed manifests once for update planning. The same
    /// validation as a full verification applies to every path.
    private static func readManifestState(gameType: GameType, root: URL) throws -> ManifestState {
        guard root.isFileURL, let canonical = realpath(root.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(canonical) }
        let path = String(cString: canonical)
        let names = try manifestNames(at: path)
        let config = try readMetadata(path + "/config.ini")
        let version = try installedVersion(config)
        var manifests: [String: String] = [:]
        var entries: [String: Entry] = [:]
        for name in names {
            let bytes = try readMetadata(path + "/" + name)
            manifests[name] = SHA256.hash(data: bytes).lowercaseHexString
            for entry in try VersionChecker.parsePkgVersion(bytes) {
                let key = entry.remoteName.lowercased()
                let components = entry.remoteName.split(separator: "/", omittingEmptySubsequences: false)
                guard !entry.remoteName.contains("\0"), !entry.remoteName.contains(":"),
                      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                      components.first?.lowercased() != SophonInstaller.resumeDirectoryName,
                      components.first?.lowercased() != SophonInstaller.transactionDirectoryName else {
                    throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("pkg_version 路径越界: %@", entry.remoteName))
                }
                if let previous = entries[key] {
                    guard previous.remoteName == entry.remoteName, previous.fileSize == entry.fileSize,
                          previous.md5.caseInsensitiveCompare(entry.md5) == .orderedSame else {
                        throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("pkg_version 条目字段无效"))
                    }
                } else { entries[key] = entry }
            }
        }
        return ManifestState(path: path, names: names, config: config, version: version,
                             manifests: manifests, entries: entries)
    }

    /// Load the installed version's manifests and the receipt from its last
    /// successful pass. Returns nil when the directory is not a valid install
    /// or has no reusable evidence; callers then fall back to hashing.
    static func loadLocalEvidence(gameType: GameType, root: URL, cacheDirectory: URL) -> LocalEvidence? {
        guard let state = try? readManifestState(gameType: gameType, root: root) else { return nil }
        let volume = CacheVolume.read(at: state.path)
        let identity = Identity(game: gameType.rawValue, root: state.path, version: state.version,
                                manifests: state.manifests, volumeUUID: volume?.uuid)
        let cachePath = physicalCacheDirectory(cacheDirectory)
        let key = SHA256.hash(data: Data((gameType.rawValue + "\n" + state.path).utf8)).lowercaseHexString
        let allowReceipt = volume?.canCache == true
            && cachePath.map { $0 != state.path && !$0.hasPrefix(state.path + "/") } == true
        var receipt: Receipt?
        if allowReceipt, let cachePath, let data = try? readMetadata(cachePath + "/" + key + ".plist"),
           let previous = try? PropertyListDecoder().decode(Receipt.self, from: data),
           previous.identity == identity {
            receipt = previous
        }
        let canReuse = allowReceipt && (volume?.isExFAT != true || receipt?.completed == true)
        return LocalEvidence(root: state.path, localEntries: state.entries,
                             receipt: canReuse ? receipt : nil, volume: volume, allowReceipt: allowReceipt)
    }

    /// After a verified update, publish the new version's receipt so the next
    /// launch or manual check can reuse metadata instead of hashing every file.
    /// verified must contain a metadata stamp captured at the moment each
    /// target file was proven against the new official manifest. Re-stat here
    /// so a file changed after verification is never blessed retroactively.
    @discardableResult
    static func seedReceipt(gameType: GameType, root: URL, expectedVersion: String,
                            verified: [String: Stamp], cacheDirectory: URL) -> Bool {
        guard let state = try? readManifestState(gameType: gameType, root: root),
              state.version == expectedVersion,
              let volume = CacheVolume.read(at: state.path) else { return false }
        let cachePath = physicalCacheDirectory(cacheDirectory)
        guard let cachePath, cachePath != state.path, !cachePath.hasPrefix(state.path + "/"),
              volume.canCache else { return false }
        let key = SHA256.hash(data: Data((gameType.rawValue + "\n" + state.path).utf8)).lowercaseHexString
        var files: [String: Stamp] = [:]
        for (entryKey, proven) in verified {
            guard let entry = state.entries[entryKey],
                  let current = fileStamp(at: state.path + "/" + entry.remoteName,
                                          includeBirthTime: volume.isExFAT),
                  current == proven, current.device == volume.device, current.size == entry.fileSize else { continue }
            files[entryKey] = current
        }
        guard files.count == state.entries.count else { return false }
        let identity = Identity(game: gameType.rawValue, root: state.path, version: state.version,
                                manifests: state.manifests, volumeUUID: volume.uuid)
        return saveReceipt(Receipt(identity: identity, files: files, completed: true),
                           at: cachePath + "/" + key + ".plist")
    }

    /// Metadata-only stamp of a path. It is used to prove that a file which
    /// was hashed earlier in this update has not changed since.
    static func fileStamp(at path: String, includeBirthTime: Bool = false) -> Stamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return try? Stamp(info, includeBirthTime: includeBirthTime)
    }

    private static func manifestNames(at path: String) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: path)
        guard names.contains("pkg_version") else {
            throw FileIntegrityVerifier.VerificationError.manifestMissing(L10n.text("缺少 pkg_version 文件清单，无法校验游戏文件"))
        }
        return ["pkg_version"] + names.filter { !$0.hasPrefix(".") && $0.hasSuffix("_pkg_version") }.sorted()
    }

    private static func installedVersion(_ config: Data) throws -> String {
        guard let text = String(data: config, encoding: .utf8) else {
            throw VersionChecker.VersionError.versionParseFailed(L10n.text("config.ini 不是有效 UTF-8"))
        }
        var versions: [String] = []
        var inGeneral = false
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("["), line.hasSuffix("]") { inGeneral = line.lowercased() == "[general]"; continue }
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if inGeneral, pair.count == 2, pair[0].lowercased() == "game_version" {
                versions.append(pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
            }
        }
        guard versions.count == 1, !versions[0].isEmpty,
              (try? SophonMetadataClient.compareVersions(versions[0], versions[0])) == .orderedSame else {
            throw VersionChecker.VersionError.versionParseFailed(L10n.text("未在 [General] 中找到有效 game_version"))
        }
        return versions[0]
    }

    private static func openFile(_ path: String) throws -> FileHandle {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func readMetadata(_ path: String) throws -> Data {
        let file = try openFile(path)
        defer { try? file.close() }
        let stamp = try Stamp(file.fileDescriptor)
        guard stamp.size <= 128 * 1024 * 1024 else { throw POSIXError(.EFBIG) }
        let bytes = try file.read(upToCount: Int(stamp.size) + 1) ?? Data()
        guard bytes.count == Int(stamp.size), try Stamp(file.fileDescriptor) == stamp else { throw POSIXError(.EIO) }
        return bytes
    }

    private enum FileOutcome: Sendable {
        case verified(Stamp)
        case missing, corrupt
        case unreadable(String)
    }

    private struct FileCheck: Sendable {
        let outcome: FileOutcome
        let hashed: Bool
        let hashedBytes: Int64
        let cached: Bool
    }

    /// A scan has a single progress stream. Reads may finish in any order;
    /// never call the consumer concurrently, even when a callback suspends.
    private actor PayloadProgress {
        let total: Double
        let report: @Sendable (Double?) async -> Void
        var completed = 0.0
        var meter = IntegrityProgressMeter()
        var reporting = false

        init(total: Double, report: @escaping @Sendable (Double?) async -> Void) {
            self.total = max(total, 1)
            self.report = report
        }

        func advance(_ bytes: Int64) async {
            completed += Double(bytes)
            guard !reporting, let sample = meter.sample(completed / total) else { return }
            reporting = true
            await report(sample)
            reporting = false
        }
    }

    private static func classify(_ error: Error, path: String) -> FileOutcome {
        if (error as? POSIXError)?.code == .ENOENT { return .missing }
        return .unreadable(L10n.text("pkg_version 文件无法验证: %@: %@", path, error.localizedDescription))
    }

    @concurrent private static func checkEntry(_ entry: Entry, root: String, cached: Stamp?, volume: CacheVolume?,
                                               progress: PayloadProgress?) async throws -> FileCheck {
        let weight = max(1, entry.fileSize)
        var accounted: Int64 = 0
        var hashed = false, reused = false
        var hashedBytes: Int64 = 0
        let outcome: FileOutcome
        do {
            try Task.checkCancellation()
            let file = try openFile(root + "/" + entry.remoteName)
            defer { try? file.close() }
            let stamp = try Stamp(file.fileDescriptor, includeBirthTime: volume?.isExFAT == true)
            if let cached, stamp.device == volume?.device,
               stamp.matchesCache(cached, portable: volume?.isExFAT == true) {
                reused = true
                outcome = .verified(stamp)
            } else if stamp.size != entry.fileSize {
                outcome = .corrupt
            } else {
                hashed = true
                var digest = Insecure.MD5()
                while true {
                    try Task.checkCancellation()
                    let count = try autoreleasepool {
                        guard let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty else { return 0 }
                        digest.update(data: block)
                        return block.count
                    }
                    if count == 0 { break }
                    hashedBytes += Int64(count)
                    if let progress {
                        let bytes = min(weight - accounted, Int64(count))
                        accounted += bytes
                        await progress.advance(bytes)
                    }
                }
                let after = try Stamp(file.fileDescriptor, includeBirthTime: volume?.isExFAT == true)
                outcome = after == stamp && digest.finalize().lowercaseHexString == entry.md5.lowercased()
                    ? .verified(stamp) : .corrupt
            }
        } catch is CancellationError { throw CancellationError() }
        catch { outcome = classify(error, path: entry.remoteName) }
        if let progress, accounted < weight { await progress.advance(weight - accounted) }
        return FileCheck(outcome: outcome, hashed: hashed, hashedBytes: hashedBytes, cached: reused)
    }

    @concurrent private static func verifyPayload(entries: [String: Entry], identity: Identity, volume: CacheVolume?,
                                                  cacheDirectory: URL, forceFullScan: Bool,
                                                  progress: (@Sendable (Double?) async -> Void)?) async throws -> PayloadVerification {
        let root = identity.root
        let key = SHA256.hash(data: Data((identity.game + "\n" + root).utf8)).lowercaseHexString
        let cachePath = physicalCacheDirectory(cacheDirectory)
        let allowReceipt = volume?.canCache == true && cachePath.map { $0 != root && !$0.hasPrefix(root + "/") } == true
        let receiptPath = cachePath.map { $0 + "/" + key + ".plist" }
        var receipt = Receipt(identity: identity, files: [:], completed: nil)
        if allowReceipt, let receiptPath, let data = try? readMetadata(receiptPath),
           let previous = try? PropertyListDecoder().decode(Receipt.self, from: data), previous.identity == identity {
            receipt = previous
        }
        var dirty = false
        var lastSave = ContinuousClock.now
        func save() {
            guard allowReceipt, dirty, let receiptPath else { return }
            if saveReceipt(receipt, at: receiptPath) { dirty = false }
            lastSave = .now
        }
        defer { save() }
        var verified: [String: Stamp] = [:]
        var missing: [String] = [], corrupt: [String] = [], errors: [String] = []
        let ordered = entries.sorted { $0.key < $1.key }.map(\.value)
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let total = ordered.reduce(0.0) { $0 + Double(max(1, $1.fileSize)) }
        let tracker = progress.map { PayloadProgress(total: total, report: $0) }
        await tracker?.advance(0)
        // Workers only see immutable evidence. Merge results and checkpoint
        // receipts in one place so a slower writer cannot lose another result.
        let canReuse = allowReceipt && !forceFullScan && (volume?.isExFAT != true || receipt.completed == true)
        let cachedStamps = canReuse ? receipt.files : [:]
        let cacheDevice = volume?.device
        var hashedFiles = 0, cachedFiles = 0
        var hashedBytes: Int64 = 0
        try await IntegrityWorkers.forEach(ordered, at: rootURL) { entry in
            let previous = cachedStamps[entry.remoteName.lowercased()]
            return try await checkEntry(entry, root: root, cached: previous, volume: volume, progress: tracker)
        } consume: { entry, check in
            let path = entry.remoteName
            let key = path.lowercased()
            hashedFiles += check.hashed ? 1 : 0
            cachedFiles += check.cached ? 1 : 0
            hashedBytes += check.hashedBytes
            var reusableStamp: Stamp?
            switch check.outcome {
            case .verified(let stamp):
                verified[path] = stamp
                if allowReceipt && stamp.device == cacheDevice { reusableStamp = stamp }
            case .missing: missing.append(path)
            case .corrupt: corrupt.append(path)
            case .unreadable(let detail): errors.append(detail)
            }
            if allowReceipt, receipt.files[key] != reusableStamp {
                receipt.files[key] = reusableStamp
                dirty = true
                if lastSave.duration(to: .now) >= .seconds(15) { save() }
            }
        }

        // Holding a descriptor pins the old inode, not its current pathname.
        // Reopen all verified paths, including receipt hits, after the last hash.
        var stableCount = 0
        for entry in ordered {
            try Task.checkCancellation()
            let path = entry.remoteName
            guard let stamp = verified[path] else { continue }
            do {
                let file = try openFile(root + "/" + path)
                defer { try? file.close() }
                if try Stamp(file.fileDescriptor, includeBirthTime: volume?.isExFAT == true) == stamp {
                    stableCount += 1
                    continue
                }
                corrupt.append(path)
            } catch let error as POSIXError where error.code == .ENOENT { missing.append(path) }
            catch { errors.append(L10n.text("pkg_version 文件无法验证: %@: %@", path, error.localizedDescription)) }
            if receipt.files.removeValue(forKey: path.lowercased()) != nil { dirty = true }
        }
        let result = Result(status: stableCount == entries.count ? .passed : .failed, totalFiles: entries.count,
                            verifiedFiles: stableCount, missingFiles: missing.sorted(),
                            corruptedFiles: corrupt.sorted(), errors: errors.sorted(),
                            hashedFiles: hashedFiles, cachedFiles: cachedFiles, hashedBytes: hashedBytes)
        return PayloadVerification(result: result, receipt: allowReceipt ? receipt : nil, receiptPath: receiptPath)
    }

    private static func saveReceipt(_ receipt: Receipt, at path: String) -> Bool {
        do {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(receipt).write(to: url, options: .atomic)
            return true
        } catch {
            // Unavailable receipts affect performance, never the file result.
            return false
        }
    }

    /// Foundation can spell /private/var as /var even after resolving a URL.
    /// Keep a physical path string for O_NOFOLLOW_ANY and the containment test.
    private static func physicalCacheDirectory(_ directory: URL) -> String? {
        guard directory.isFileURL else { return nil }
        var existing = directory.standardizedFileURL
        var missing: [String] = []
        while true {
            if let path = realpath(existing.path, nil) {
                defer { free(path) }
                return ([String(cString: path)] + missing.reversed()).joined(separator: "/")
            }
            guard errno == ENOENT, existing.path != "/" else { return nil }
            missing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
    }
}
