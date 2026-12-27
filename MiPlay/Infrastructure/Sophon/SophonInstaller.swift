import Foundation
import CryptoKit
import Darwin

nonisolated public enum SophonInstallMode: Sendable { case install, update, updateConfirmedMainland }
nonisolated public struct SophonProgress: Sendable {
    public let fractionCompleted: Double?
    public let message: String
    public let bytesCompleted: Int64
    public let bytesTotal: Int64?
    public let isTransferring: Bool

    init(fractionCompleted: Double?, message: String, bytesCompleted: Int64, bytesTotal: Int64?, isTransferring: Bool = false) {
        self.fractionCompleted = fractionCompleted
        self.message = message
        self.bytesCompleted = bytesCompleted
        self.bytesTotal = bytesTotal
        self.isTransferring = isTransferring
    }
}
nonisolated public struct SophonInstallResult: Sendable { public let version: String }

/// Installs current official game resources into an authorized directory.
/// Fresh installs retain the original all-or-nothing transaction. Updates use
/// a durable per-file transaction and continue forward after interruption.
public actor SophonInstaller {
    nonisolated public static let transactionDirectoryName = ".miplay-sophon-transaction"
    nonisolated public static let resumeDirectoryName = SophonResumeCache.directoryName
    nonisolated static let preDownloadSpaceReserve: UInt64 = 2 * 1024 * 1024 * 1024
    let metadata: SophonMetadataClient
    let chunkTransport: SophonChunkTransport
    let patchClient: SophonPatchClient
    let session: URLSession
    let preDownloadAvailableBytes: @Sendable (URL) throws -> UInt64
    /// Optional app-owned integrity receipts. When present, update planning
    /// reuses metadata from a previous verified pass instead of rehashing.
    let integrityCacheDirectory: URL?
    let fm = FileManager.default
    let transactionName = SophonInstaller.transactionDirectoryName
    var incrementalReceiptDigest: String?
    private let installReceiptName = "committed-install.json"
    private struct ReceiptAuthorization {
        let destination: String
        let game: GameType
        let region: GameClientRegion
        let digest: String
    }
    private var receiptAuthorization: ReceiptAuthorization?

    public init(session: URLSession = .shared, preDownloadAvailableBytes: (@Sendable (URL) throws -> UInt64)? = nil,
                integrityCacheDirectory: URL? = nil) {
        self.metadata = SophonMetadataClient(session: session)
        self.chunkTransport = SophonChunkTransport(configuration: session.configuration)
        self.patchClient = SophonPatchClient(session: session)
        self.session = session
        self.integrityCacheDirectory = integrityCacheDirectory
        self.preDownloadAvailableBytes = preDownloadAvailableBytes ?? { url in
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: url.path)
            guard let free = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value else {
                throw SophonProtocolError.unsupported("无法读取目标磁盘空间")
            }
            return free
        }
    }

    /// The caller retains the token through transaction and registration work.
    internal func acquireExclusiveAccess(destination: URL) throws -> SophonDirectoryLock {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        return try SophonDirectoryLock.acquire(at: root)
    }

    func operationLock(at root: URL, holding supplied: SophonDirectoryLock?) throws -> SophonDirectoryLock {
        if let supplied {
            try supplied.validate(at: root)
            return supplied
        }
        return try SophonDirectoryLock.acquire(at: root)
    }

    private struct CacheRepairNeeded: Error {
        let paths: Set<String>
    }

    nonisolated struct UpdatePrefetchSpaceError: LocalizedError {
        let targetVersion: String

        var errorDescription: String? {
            L10n.text("下载更新的磁盘空间不足，需保留至少 2 GiB；已下载的资源可以稍后继续")
        }
    }

    private struct Operation: Codable {
        let path: String
        let hadExisting: Bool
        let installedMD5: String
        let deletion: Bool?
        let originalMD5: String?
        var channelAsset: Bool? = nil

        var usesInstallCache: Bool {
            channelAsset != true && path != "config.ini" && path != ".miplay-sophon-install.json"
        }
    }
    private struct Journal: Codable {
        let version: Int
        let game: GameType
        var region: GameClientRegion? = nil
        let destination: String
        var committed: Bool
        var operations: [Operation]
        var createdDirectories: [String]
        let installMode: String?
        let targetVersion: String?
        // Earlier transactions stored every source in staged/. A new install
        // promotes the manifest assets from this verified cache instead.
        var installCacheIdentity: String?
    }
    private struct ResumeIdentity: Encodable {
        let game: GameType
        let region: String
        let mode: String
        let sourceVersion: String
        let targetVersion: String
        let manifests: [String]
    }

    /// True means the directory must not be launched or modified until recovery.
    public func hasPendingTransaction(destination: URL) -> Bool {
        fm.fileExists(atPath: destination.appendingPathComponent(transactionName).path)
    }

    /// Identifies a transaction without changing any files. A directory with
    /// no trustworthy journal must not be claimed as one of our transactions.
    public func hasRecoverableTransaction(destination: URL, game: GameType, region: GameClientRegion = .cn) throws -> Bool {
        guard let actualRegion = try recoverableTransactionRegion(destination: destination, game: game) else { return false }
        guard actualRegion == region else { throw SophonProtocolError.corrupt("安装事务与客户端区域不匹配") }
        return true
    }

    public func recoverableTransactionRegion(destination: URL, game: GameType) throws -> GameClientRegion? {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        var status = stat()
        guard lstat(work.path, &status) == 0 else {
            if errno == ENOENT { return nil }
            throw SophonProtocolError.corrupt("无法检查安装事务，请保留目录并重试")
        }
        if let conversion = try pendingConversion(destination: root, game: game) { return conversion.source }
        if let journal = try incrementalJournal(at: root, game: game, region: nil) {
            return journal.region ?? .cn
        }
        let journal = try trustedJournal(work: work, root: root, game: game, region: nil)
        return journal.region ?? .cn
    }

    private func trustedJournal(work: URL, root: URL, game: GameType, region: GameClientRegion?) throws -> Journal {
        let workAttributes = try fm.attributesOfItem(atPath: work.path)
        guard workAttributes[.type] as? FileAttributeType == .typeDirectory else {
            throw SophonProtocolError.corrupt("安装事务目录无效，请保留目录并进行人工恢复")
        }
        let journalURL = work.appendingPathComponent("journal.json")
        guard let attributes = try? fm.attributesOfItem(atPath: journalURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular else {
            throw SophonProtocolError.corrupt("安装事务缺少有效恢复记录，请保留目录并进行人工恢复")
        }
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
        guard journal.version == 1, journal.game == game, region == nil || (journal.region ?? .cn) == region,
              try canonicalDestination(URL(fileURLWithPath: journal.destination, isDirectory: true)).path == root.path else {
            throw SophonProtocolError.corrupt("安装事务与游戏目录不匹配")
        }
        _ = try SophonGameProfile.gameID(for: game, region: journal.region ?? .cn)
        return journal
    }

    /// Roll back an interrupted transaction. Never removes an unrecognized file.
    @discardableResult
    public func recover(destination: URL, game: GameType, region: GameClientRegion = .cn, holding suppliedLock: SophonDirectoryLock? = nil) throws -> SophonInstallResult? {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        guard fm.fileExists(atPath: root.path) else { return nil }
        let directoryLock = try operationLock(at: root, holding: suppliedLock)
        defer { if suppliedLock == nil { directoryLock.release() } }
        guard try pendingConversion(destination: root, game: game) == nil else {
            throw SophonProtocolError.unsupported("发现未完成的转服事务，请继续转服")
        }
        if var journal = try incrementalJournal(at: root, game: game, region: region) {
            return try recoverIncrementalUpdate(&journal, root: root)
        }
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        guard fm.fileExists(atPath: work.path) else { return nil }
        let journal = try trustedJournal(work: work, root: root, game: game, region: region)
        var completedInstall: SophonInstallResult?
        if journal.committed, journal.installMode == "install" {
            guard let version = journal.targetVersion else {
                throw SophonProtocolError.corrupt("已提交安装缺少版本记录，已保留恢复事务")
            }
            try verifyCommittedInstall(journal, root: root, game: game, region: region, version: version)
            try publishCommittedInstallReceipt(journal, root: root, game: game, region: region)
            if let identity = journal.installCacheIdentity {
                let paths = journal.operations.filter(\.usesInstallCache).map(\.path)
                let context = root.appendingPathComponent(Self.resumeDirectoryName)
                    .appendingPathComponent("contexts").appendingPathComponent(SophonResumeCache.hash(identity))
                if fm.fileExists(atPath: context.path),
                   let cache = try? SophonResumeCache.open(destination: root, game: game, region: region, identity: identity, filePaths: paths) {
                    try? cache.cleanup(ownedKeys: Set(paths.map(SophonResumeCache.hash)))
                }
            }
            completedInstall = SophonInstallResult(version: version)
        }
        if !journal.committed {
            let stagedRoot = work.appendingPathComponent("staged", isDirectory: true)
            let backupRoot = work.appendingPathComponent("backup", isDirectory: true)
            var directoriesToSync = Set<URL>()
            let cache: SophonResumeCache?
            if let identity = journal.installCacheIdentity {
                guard journal.installMode == "install", try SophonResumeCache.isOwned(at: root, game: game, region: region),
                      journal.operations.allSatisfy({ !$0.hadExisting && $0.deletion != true }) else {
                    throw SophonProtocolError.corrupt("安装事务与游戏目录不匹配")
                }
                cache = try SophonResumeCache.open(destination: root, game: game, region: region, identity: identity,
                                                   filePaths: journal.operations.filter(\.usesInstallCache).map(\.path))
            } else { cache = nil }
            for op in journal.operations.reversed() {
                let target = try safeURL(root: root, path: op.path)
                if let cache, op.usesInstallCache {
                    let source = try cache.locations(for: op.path)
                    guard fm.fileExists(atPath: source.checkpoint.path) else {
                        throw SophonProtocolError.corrupt("续传缓存数据缺少归属记录")
                    }
                    if !fm.fileExists(atPath: source.data.path), fm.fileExists(atPath: target.path) {
                        let unique = try openResumeFile(target, writing: true)
                        defer { try? unique.close() }
                        guard try fileMD5(target, honorCancellation: false) == op.installedMD5 else {
                            throw SophonProtocolError.corrupt(L10n.text("恢复时发现已修改的文件：%@", op.path))
                        }
                        try fm.moveItem(at: target, to: source.data)
                        directoriesToSync.insert(target.deletingLastPathComponent())
                        directoriesToSync.insert(source.data.deletingLastPathComponent())
                    }
                    continue
                }
                let staged = try safeURL(root: stagedRoot, path: op.path)
                let backup = try safeURL(root: backupRoot, path: op.path)
                if fm.fileExists(atPath: backup.path) {
                    if fm.fileExists(atPath: target.path) {
                        guard op.deletion != true else {
                            throw SophonProtocolError.corrupt("恢复时发现删除路径已被占用：\(op.path)")
                        }
                        guard try fileMD5(target, honorCancellation: false) == op.installedMD5 else {
                            throw SophonProtocolError.corrupt(L10n.text("恢复时发现已修改的文件：%@", op.path))
                        }
                        try fm.removeItem(at: target)
                    }
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: backup, to: target)
                } else if !op.hadExisting && !fm.fileExists(atPath: staged.path) && fm.fileExists(atPath: target.path) {
                    guard try fileMD5(target, honorCancellation: false) == op.installedMD5 else {
                        throw SophonProtocolError.corrupt(L10n.text("恢复时发现已修改的文件：%@", op.path))
                    }
                    try fm.removeItem(at: target)
                } else if op.deletion == true && !fm.fileExists(atPath: target.path) {
                    throw SophonProtocolError.corrupt("恢复时缺少已删除文件的备份：\(op.path)")
                } else if op.hadExisting && op.deletion != true && !fm.fileExists(atPath: staged.path) {
                    throw SophonProtocolError.corrupt("恢复时缺少原始文件备份：\(op.path)")
                }
            }
            // Persist returned cache entries before removing the only journal
            // that can identify their final paths after a disconnection.
            for directory in directoriesToSync { try synchronizeDirectory(directory) }
            // Remove only directories which the transaction planned to create,
            // and only while empty; unrelated user files are never removed.
            for path in journal.createdDirectories.sorted(by: { $0.count > $1.count }) {
                let directory = try safeURL(root: root, path: path)
                var isDirectory: ObjCBool = false
                if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
                   try fm.contentsOfDirectory(atPath: directory.path).isEmpty {
                    try fm.removeItem(at: directory)
                }
            }
        }
        try fm.removeItem(at: work)
        return completedInstall
    }

    public func run(game: GameType, region: GameClientRegion = .cn, destination: URL, mode: SophonInstallMode, holding suppliedLock: SophonDirectoryLock? = nil,
                    expectedUpdateVersion: String? = nil,
                    progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        _ = try SophonGameProfile.gameID(for: game, region: region)
        if case .install = mode {} else {
            guard game.contentCapabilities(for: region).sophonUpdate else {
                throw SophonProtocolError.unsupported("此客户端暂不支持 Sophon 更新")
            }
            return try await runIncrementalUpdate(game: game, region: region, destination: destination, mode: mode,
                                                  holding: suppliedLock, expectedVersion: expectedUpdateVersion, progress: progress)
        }
        guard game.contentCapabilities(for: region).sophonInstall else {
            throw SophonProtocolError.unsupported("此游戏暂不支持 Sophon 安装")
        }
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        if !fm.fileExists(atPath: root.path) {
            guard suppliedLock == nil else {
                throw SophonProtocolError.corrupt("游戏目录已变化，无法使用已有下载锁")
            }
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let directoryLock = try operationLock(at: root, holding: suppliedLock)
        defer { if suppliedLock == nil { directoryLock.release() } }
        guard !hasPendingTransaction(destination: root) else {
            throw SophonProtocolError.corrupt("发现未完成的安装事务，必须先恢复")
        }
        if let completed = try readCommittedInstallReceipt(root: root, game: game, region: region) { return completed }
        let contents = try fm.contentsOfDirectory(atPath: root.path)
        if !contents.isEmpty {
            guard contents == [Self.resumeDirectoryName], try SophonResumeCache.isOwned(at: root, game: game, region: region) else {
                throw SophonProtocolError.unsupported("安装目录必须为空")
            }
        }
        await progress(.init(fractionCompleted: nil, message: "正在获取官方游戏清单", bytesCompleted: 0, bytesTotal: nil))
        let build = try await metadata.fetchBuild(for: game, region: region, audioLanguages: ["zh-cn"])
        let (files, byPath) = try await loadFiles(build: build, root: root, emptyInstallRoot: true)
        if region != .cn {
            let executable = SophonGameProfile.executable(for: game, region: region).lowercased()
            guard byPath[executable] != nil else {
                throw SophonProtocolError.corrupt("游戏清单与所选客户端不匹配")
            }
            if game == .genshinImpact {
                let otherRegion: GameClientRegion = region == .global ? .cn : .global
                let other = SophonGameProfile.executable(for: game, region: otherRegion).lowercased()
                guard byPath[other] == nil else { throw SophonProtocolError.corrupt("游戏清单与所选客户端不匹配") }
            }
        }
        let channelSDK = region == .channel ? try await metadata.fetchChannelSDK(for: game) : nil
        let identity = try resumeContextIdentity(game: game, mode: "install", sourceVersion: "", build: build)
        let cache = try SophonResumeCache.open(destination: root, game: game, region: region, identity: identity,
                                               filePaths: files.map { $0.0.path })
        var total: Int64 = 0
        for (file, _) in files {
            for chunk in file.chunks {
                guard let bytes = Int64(exactly: chunk.compressedSize), bytes <= Int64.max - total else {
                    throw SophonProtocolError.corrupt("资源大小溢出")
                }
                total += bytes
            }
        }

        var recheckPaths = Set<String>()
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        while true {
            try Task.checkCancellation()
            do {
                return try await installFiles(files, game: game, region: region, root: root, work: work, version: build.version,
                                              channelSDK: channelSDK, cache: cache, identity: identity, total: total,
                                              recheckPaths: recheckPaths, progress: progress)
            } catch {
                do { try recover(destination: root, game: game, region: region, holding: directoryLock) }
                catch { throw SophonProtocolError.corrupt(L10n.text("下载失败且恢复未完成：%@", error.localizedDescription)) }
                guard let repair = error as? CacheRepairNeeded else { throw error }
                if let repeated = repair.paths.intersection(recheckPaths).sorted().first {
                    throw SophonProtocolError.corrupt(L10n.text("游戏文件校验失败：%@", repeated))
                }
                recheckPaths.formUnion(repair.paths)
                await progress(.init(fractionCompleted: nil, message: "正在检查已有游戏文件", bytesCompleted: 0, bytesTotal: nil))
            }
        }
    }

    private func installFiles(_ files: [(SophonFile, SophonCategory)], game: GameType, region: GameClientRegion, root: URL, work: URL,
                              version: String, channelSDK: SophonChannelSDK?, cache: SophonResumeCache, identity: String, total: Int64,
                              recheckPaths: Set<String>,
                              progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        let stagedRoot = work.appendingPathComponent("staged", isDirectory: true)
        try fm.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
        var journal = Journal(version: 1, game: game, region: region == .cn ? nil : region, destination: root.path, committed: false,
                              operations: [], createdDirectories: [], installMode: "install", targetVersion: version)
        do { try saveJournal(journal, work: work) }
        catch { try? fm.removeItem(at: work); throw error }

        let ownedKeys = try await cacheDownloads(files, cache: cache, stagedRoot: nil, total: total,
                                                 message: "正在下载游戏资源", verifyAtInstallCommit: true,
                                                 recheckPaths: recheckPaths, progress: progress)
        var channelAssets: [(path: String, md5: String)] = []
        if let channelSDK {
            guard total <= Int64.max - Int64(channelSDK.archiveSize) else {
                throw SophonProtocolError.corrupt("资源大小溢出")
            }
            await progress(.init(fractionCompleted: nil, message: "正在下载并校验 B 服渠道组件",
                                 bytesCompleted: total, bytesTotal: total + Int64(channelSDK.archiveSize)))
            channelAssets = try await stageChannelSDK(channelSDK, for: game, stagedRoot: stagedRoot,
                                                     occupiedPaths: Set(files.map { $0.0.path.lowercased() }))
        }
        let channelPaths = Set(channelAssets.map(\.path))
        let config = try updatedConfig(mode: .install, game: game, region: region, version: version, sourceVersion: "", existing: nil)
        try config.write(to: safeURL(root: stagedRoot, path: "config.ini"), options: .atomic)
        let marker = try JSONEncoder().encode(InstallIdentity(game: game, region: region.rawValue))
        let markerPath = ".miplay-sophon-install.json"
        try marker.write(to: safeURL(root: stagedRoot, path: markerPath), options: .atomic)
        var pending = files.map { ($0.0.path, $0.0.md5.lowercased()) }
        pending.append(contentsOf: channelAssets)
        pending.append(("config.ini", SophonMetadataClient.md5(config)))
        pending.append((markerPath, SophonMetadataClient.md5(marker)))
        var directories = Set<String>()
        for (path, md5) in pending {
            let target = try safeURL(root: root, path: path)
            guard !fm.fileExists(atPath: target.path) else {
                throw SophonProtocolError.corrupt(L10n.text("目标文件在下载期间发生变化：%@", path))
            }
            journal.operations.append(Operation(path: path, hadExisting: false, installedMD5: md5,
                                                deletion: nil, originalMD5: nil,
                                                channelAsset: channelPaths.contains(path) ? true : nil))
            let parts = path.split(separator: "/")
            for count in 1..<parts.count {
                let directory = parts.prefix(count).joined(separator: "/")
                if directories.insert(directory).inserted,
                   !fm.fileExists(atPath: try safeURL(root: root, path: directory).path) {
                    journal.createdDirectories.append(directory)
                }
            }
        }
        journal.installCacheIdentity = identity
        try saveJournal(journal, work: work)
        try synchronizeDirectory(work)
        try synchronizeDirectory(root)
        await progress(.init(fractionCompleted: 0, message: ScheduledTask.sophonCommitPhaseDescription,
                             bytesCompleted: 0, bytesTotal: nil))
        try Task.checkCancellation()

        // Once files start moving, either finish or roll the journal back. An
        // old compact marker (even on a full-sized sparse file) proves no bytes.
        let manifests = Dictionary(uniqueKeysWithValues: files.map { ($0.0.path, $0.0) })
        var reportedPercent = 0
        var damaged = Set<String>()
        var directoriesToSync = Set([root, stagedRoot, cache.context.appendingPathComponent("files", isDirectory: true)])
        for (index, op) in journal.operations.enumerated() {
            let target = try safeURL(root: root, path: op.path)
            let staged: URL
            if let file = manifests[op.path] {
                let location = try cache.locations(for: file.path)
                _ = try cache.checkpoint(at: location.checkpoint, key: location.key,
                                         count: file.chunks.count, dataExists: true)
                staged = location.data
                let unique = try openResumeFile(staged, writing: true)
                try unique.close()
            } else {
                staged = try safeURL(root: stagedRoot, path: op.path)
            }
            if try fileMD5(staged, honorCancellation: false, noFollow: true) != op.installedMD5 {
                guard op.usesInstallCache else {
                    throw SophonProtocolError.corrupt("暂存文件在提交前发生变化：\(op.path)")
                }
                damaged.insert(op.path)
            }
            // Discover the rest of the damage in this pass. No further paths
            // are promoted until rollback and selective chunk repair finish.
            guard damaged.isEmpty else { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: target.path) else {
                throw SophonProtocolError.corrupt(L10n.text("目标路径在下载期间被占用：%@", op.path))
            }
            try fm.moveItem(at: staged, to: target)
            directoriesToSync.insert(target.deletingLastPathComponent())
            let percent = min(99, (index + 1) * 99 / journal.operations.count)
            if percent > reportedPercent {
                reportedPercent = percent
                await progress(.init(fractionCompleted: Double(percent) / 100,
                                     message: ScheduledTask.sophonCommitPhaseDescription, bytesCompleted: 0, bytesTotal: nil))
            }
        }
        guard damaged.isEmpty else { throw CacheRepairNeeded(paths: damaged) }
        for path in journal.createdDirectories {
            directoriesToSync.insert(try safeURL(root: root, path: path))
        }
        for directory in directoriesToSync { try synchronizeDirectory(directory) }
        journal.committed = true
        try saveJournal(journal, work: work)
        try synchronizeDirectory(work)
        try publishCommittedInstallReceipt(journal, root: root, game: game, region: region)
        try? cache.cleanup(ownedKeys: ownedKeys)
        try fm.removeItem(at: work)
        await progress(.init(fractionCompleted: 0.99, message: ScheduledTask.sophonCommitPhaseDescription,
                             bytesCompleted: total, bytesTotal: total))
        return SophonInstallResult(version: version)
    }

    /// Caches only official pre-release differential archives in the release cache.
    public func preDownload(game: GameType, region: GameClientRegion = .cn, destination: URL, confirmedMainland: Bool = false,
                            expectedVersion: String, holding suppliedLock: SophonDirectoryLock? = nil,
                            progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        guard game.contentCapabilities(for: region).sophonPredownload else {
            throw SophonProtocolError.unsupported("此游戏暂不支持 Sophon 预下载")
        }
        return try await cacheUpdateResources(game: game, region: region, destination: destination, confirmedMainland: confirmedMainland,
                                              preDownloadVersion: expectedVersion, holding: suppliedLock, progress: progress)
    }

    /// Downloads the released build without opening an install journal or replacing live game files.
    public func downloadUpdate(game: GameType, region: GameClientRegion = .cn, destination: URL, confirmedMainland: Bool = false,
                               holding suppliedLock: SophonDirectoryLock? = nil,
                               progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        guard game.contentCapabilities(for: region).sophonUpdate else {
            throw SophonProtocolError.unsupported("此游戏暂不支持 Sophon 更新")
        }
        return try await cacheUpdateResources(game: game, region: region, destination: destination, confirmedMainland: confirmedMainland,
                                              preDownloadVersion: nil, holding: suppliedLock, progress: progress)
    }

    private func cacheUpdateResources(game: GameType, region: GameClientRegion, destination: URL, confirmedMainland: Bool,
                                      preDownloadVersion: String?, holding suppliedLock: SophonDirectoryLock?,
                                      progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        let directoryLock = try operationLock(at: root, holding: suppliedLock)
        defer { if suppliedLock == nil { directoryLock.release() } }
        guard !hasPendingTransaction(destination: root) else {
            throw SophonProtocolError.corrupt("游戏存在未完成的下载事务，请先恢复")
        }
        try verifyInstallation(game: game, region: region, root: root, confirmedMainland: confirmedMainland)
        let sourceVersion = try installedVersion(at: root)
        let audio = try installedAudioLanguages(game: game, region: region, root: root)
        await progress(.init(fractionCompleted: nil, message: preDownloadVersion != nil ? "正在获取预下载清单" : "正在获取官方游戏清单",
                             bytesCompleted: 0, bytesTotal: nil))
        if let preDownloadVersion {
            guard let upcoming = try await metadata.fetchPreDownloadBuild(for: game, region: region, audioLanguages: audio) else {
                throw SophonProtocolError.unsupported("当前没有可用的预下载版本")
            }
            guard upcoming.version == preDownloadVersion,
                  try SophonMetadataClient.compareVersions(upcoming.version, sourceVersion) == .orderedDescending else {
                throw SophonProtocolError.unsupported("预下载版本已变化或已安装，请重新检查")
            }
            return try await cachePredownloadArchives(build: upcoming, sourceVersion: sourceVersion, root: root, progress: progress)
        }
        let build = try await metadata.fetchBuild(for: game, region: region, audioLanguages: audio)
        guard try SophonMetadataClient.compareVersions(build.version, sourceVersion) != .orderedAscending else {
            throw SophonProtocolError.unsupported("官方更新版本已变化，请重新检查更新")
        }
        let (files, _) = try await loadFiles(build: build, root: root)
        let evidence = integrityCacheDirectory.flatMap {
            InstalledPackageIntegrityVerifier.loadLocalEvidence(gameType: game, root: root, cacheDirectory: $0)
        }
        var plans: [(file: SophonFile, category: SophonCategory, target: URL)] = []
        plans.reserveCapacity(files.count)
        for (file, category) in files { plans.append((file, category, try safeURL(root: root, path: file.path))) }
        await progress(.init(fractionCompleted: nil, message: L10n.text("正在检查已有游戏文件（%@/%@）", "0", String(files.count)), bytesCompleted: 0, bytesTotal: nil))
        var needs: [(SophonFile, SophonCategory)] = []
        var completed = 0
        var lastScanProgress = ContinuousClock.now
        // Size and the last verified receipt answer most entries without
        // reading bytes. Parallel readers keep large installations from
        // turning this scan into minutes of serial I/O.
        try await IntegrityWorkers.forEach(plans, at: root) { plan -> Bool in
            try Task.checkCancellation()
            let file = plan.file
            var matches = false
            var info = stat()
            if lstat(plan.target.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFREG else {
                    throw SophonProtocolError.unsupported(L10n.text("目标不是普通文件：%@", file.path))
                }
                // A receipt proves the installed content. If its declared MD5
                // already equals the target, no bytes need to be read. A
                // different size can never match and is skipped as well.
                if let evidence, evidence.verifiedLocalStamp(path: file.path) != nil {
                    matches = UInt64(info.st_size) == file.size
                        && evidence.declaredMD5(path: file.path)?.caseInsensitiveCompare(file.md5) == .orderedSame
                } else if UInt64(info.st_size) == file.size {
                    do {
                        let reader = try StreamingFileHasher<Insecure.MD5>(path: plan.target.path)
                        defer { reader.close() }
                        matches = try reader.hash().digest.caseInsensitiveCompare(file.md5) == .orderedSame
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // A running launcher may temporarily move a file while
                        // it prepares the game. If it actually disappeared,
                        // cache the official replacement; preserve other errors.
                        var after = stat()
                        guard lstat(plan.target.path, &after) != 0 else { throw error }
                    }
                }
            }
            return !matches
        } consume: { plan, needsUpdate in
            if needsUpdate { needs.append((plan.file, plan.category)) }
            completed += 1
            let now = ContinuousClock.now
            if completed == plans.count || now - lastScanProgress >= .milliseconds(500) {
                lastScanProgress = now
                await progress(.init(fractionCompleted: nil,
                                     message: L10n.text("正在检查已有游戏文件（%@/%@）", String(completed), String(plans.count)),
                                     bytesCompleted: 0, bytesTotal: nil))
            }
        }
        guard !needs.isEmpty else {
            await progress(.init(fractionCompleted: 1, message: "更新资源已就绪", bytesCompleted: 0, bytesTotal: 0))
            return SophonInstallResult(version: build.version)
        }
        let identity = try resumeContextIdentity(game: game, mode: "update", sourceVersion: sourceVersion, build: build)
        let cache = try SophonResumeCache.open(destination: root, game: game, region: region, identity: identity,
                                               filePaths: files.map { $0.0.path })
        await progress(.init(fractionCompleted: nil, message: "正在检查可用差分资源", bytesCompleted: 0, bytesTotal: nil))
        let groups = try await planPatches(needs: needs, build: build, sourceVersion: sourceVersion, cache: cache,
                                           root: root, evidence: evidence)
        let patchCache = groups.isEmpty ? nil : try openPatchCache(cache)
        let plannedPaths = Set(groups.values.flatMap { $0.1.map { $0.path.lowercased() } })
        let fullNeeds = needs.filter { !plannedPaths.contains($0.0.path.lowercased()) }

        func estimateFullSpace() throws -> UInt64 {
            var required: UInt64 = 0
            for (file, _) in fullNeeds {
                let remaining = try cache.estimatedRemainingBytes(for: file)
                guard required <= UInt64.max - remaining else { throw SophonProtocolError.corrupt("预下载资源大小溢出") }
                required += remaining
            }
            return required
        }

        var estimatedRemaining = try estimateFullSpace()
        if let patchCache {
            for (_, (object, candidates)) in groups {
                let ranges = candidates.map { $0.offset..<($0.offset + $0.length) }
                let remaining = try await patchCache.estimatedRemainingBytes(object, ranges: ranges)
                guard estimatedRemaining <= UInt64.max - remaining else { throw SophonProtocolError.corrupt("预下载资源大小溢出") }
                estimatedRemaining += remaining
            }
        }
        let checkSpace = spaceCheck(root: root, failure: UpdatePrefetchSpaceError(targetVersion: build.version))
        if estimatedRemaining > 0 { try checkSpace(estimatedRemaining) }

        let patchPlan: PatchDownloadPlan?
        if let patchCache {
            patchPlan = try await patchDownloadPlan(groups: groups, cache: patchCache)
        } else {
            patchPlan = nil
        }
        var fullBytes: Int64 = 0
        for (file, _) in fullNeeds {
            for chunk in file.chunks {
                guard let bytes = Int64(exactly: chunk.compressedSize), fullBytes <= Int64.max - bytes else {
                    throw SophonProtocolError.corrupt("资源大小溢出")
                }
                fullBytes += bytes
            }
        }
        guard let patchBytes = Int64(exactly: patchPlan?.totalBytes ?? 0), patchBytes <= Int64.max - fullBytes else {
            throw SophonProtocolError.corrupt("资源大小溢出")
        }
        let total = patchBytes + fullBytes

        // Patch and full downloads each report their own bytes, including
        // verified cache hits. Use one plan to measure both kinds of resource.
        func combinedProgress(after previousBytes: Int64) -> @Sendable (SophonProgress) async -> Void {
            { update in
                let completed = previousBytes + update.bytesCompleted
                await progress(.init(fractionCompleted: total > 0 ? Double(completed) / Double(total) : nil,
                                     message: update.message, bytesCompleted: completed, bytesTotal: total,
                                     isTransferring: update.isTransferring))
            }
        }

        if let patchCache, let patchPlan {
            try await transferPatchPlan(patchPlan, cache: patchCache, predownload: false,
                                        checkSpace: checkSpace, progress: combinedProgress(after: 0))
        }
        let fullRemaining = try estimateFullSpace()
        if fullRemaining > 0 { try checkSpace(fullRemaining) }
        let fullMessage = groups.isEmpty ? "正在下载游戏资源" : "正在下载完整资源（阶段进度）"
        _ = try await cacheDownloads(fullNeeds, cache: cache, stagedRoot: nil, total: fullBytes, message: fullMessage,
                                     spaceCheck: { try checkSpace($0) }, progress: combinedProgress(after: patchBytes))
        await progress(.init(fractionCompleted: 1, message: "更新资源已就绪",
                             bytesCompleted: total, bytesTotal: total))
        return SophonInstallResult(version: build.version)
    }

    private func cachePredownloadArchives(build: SophonBuild, sourceVersion: String, root: URL,
                                          progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        // The branch supplies the target manifest digests for the cache identity.
        // Only metadata for the official compressed patches is needed during play.
        let categories = try await patchClient.fetch(build: build, from: sourceVersion)
        var groups: PatchGroups = [:]
        for category in categories {
            for patch in category.files {
                try Task.checkCancellation()
                guard !Self.isProtectedUpdatePath(patch.path),
                      patch.originalPath.map({ !Self.isProtectedUpdatePath($0) }) ?? true else { continue }
                addPatch(patch, category: category, groups: &groups)
            }
        }
        var bytes: UInt64 = 0
        if !groups.isEmpty {
            let identity = try resumeContextIdentity(game: build.game, mode: "update", sourceVersion: sourceVersion, build: build)
            let cache = try SophonResumeCache.open(destination: root, game: build.game, region: build.region, identity: identity, filePaths: nil)
            let patchCache = try openPatchCache(cache)
            let plan = try await patchDownloadPlan(groups: groups, cache: patchCache)
            var remaining: UInt64 = 0
            for group in plan.groups {
                let missing = try await patchCache.estimatedRemainingBytes(group.object, ranges: group.ranges)
                guard remaining <= UInt64.max - missing else { throw SophonProtocolError.corrupt("预下载资源大小溢出") }
                remaining += missing
            }
            let checkSpace = spaceCheck(root: root, failure: SophonProtocolError.unsupported(
                "磁盘可用空间不足，预下载需要额外空间并保留至少 2 GiB；已下载的资源可以稍后继续"
            ))
            if remaining > 0 { try checkSpace(remaining) }
            try await transferPatchPlan(plan, cache: patchCache, predownload: true, checkSpace: checkSpace, progress: progress)
            bytes = plan.totalBytes
        }
        await progress(.init(fractionCompleted: 1, message: "预下载缓存已就绪，正式更新时将校验资源",
                             bytesCompleted: Int64(bytes), bytesTotal: Int64(bytes)))
        return SophonInstallResult(version: build.version)
    }

    private func spaceCheck(root: URL, failure: any Error) -> @Sendable (UInt64) throws -> Void {
        let availableBytes = preDownloadAvailableBytes
        return { required in
            let free = try availableBytes(root)
            guard free >= Self.preDownloadSpaceReserve, required <= free - Self.preDownloadSpaceReserve else {
                throw failure
            }
        }
    }

    func installedVersion(at root: URL) throws -> String {
        let config = try String(contentsOf: safeURL(root: root, path: "config.ini"), encoding: .utf8)
        let values = config.components(separatedBy: .newlines).compactMap { line -> String? in
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return pair.count == 2 && pair[0].lowercased() == "game_version" ? pair[1] : nil
        }
        guard values.count == 1, !values[0].isEmpty else { throw SophonProtocolError.corrupt("游戏配置缺少唯一版本号") }
        return values[0]
    }

    func resumeContextIdentity(game: GameType, mode: String, sourceVersion: String, build: SophonBuild) throws -> String {
        let identity = ResumeIdentity(game: game, region: build.region.rawValue, mode: mode, sourceVersion: sourceVersion,
                                      targetVersion: build.version,
                                      manifests: build.categories.map { "\($0.categoryID):\($0.manifestMD5)" }.sorted())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let value = String(data: try encoder.encode(identity), encoding: .utf8) else {
            throw SophonProtocolError.corrupt("无法生成续传上下文")
        }
        return value
    }

    func loadFiles(build: SophonBuild, root: URL, emptyInstallRoot: Bool = false) async throws -> ([(SophonFile, SophonCategory)], [String: SophonFile]) {
        var files: [(SophonFile, SophonCategory)] = []
        var byPath: [String: SophonFile] = [:]
        for category in build.categories {
            try Task.checkCancellation()
            let manifest = try await metadata.downloadManifest(category)
            for file in manifest {
                // Fresh installs write only to hashed private cache paths during download.
                // Resolve and recheck the destination components when planning and promoting.
                if emptyInstallRoot { _ = try validatedComponents(of: file.path) }
                else { _ = try safeURL(root: root, path: file.path) }
                guard file.flags == 0 || file.flags == 64 else { throw SophonProtocolError.unsupported("未知文件类型：\(file.path)") }
                if file.flags == 64 { continue }
                try validateFile(file)
                let key = file.path.lowercased()
                if let existing = byPath[key] {
                    guard existing == file else { throw SophonProtocolError.corrupt("资源分类中的文件冲突：\(file.path)") }
                } else {
                    byPath[key] = file
                    files.append((file, category))
                }
            }
        }
        guard !files.isEmpty else { throw SophonProtocolError.corrupt("游戏清单为空") }
        guard byPath["config.ini"] == nil, byPath[".miplay-sophon-install.json"] == nil else {
            throw SophonProtocolError.corrupt("游戏清单包含受保护的配置文件")
        }
        return (files, byPath)
    }

    private typealias PatchGroups = [String: (SophonPatchObject, [SophonPatchFile])]

    private struct PatchDownloadGroup {
        let object: SophonPatchObject
        let ranges: [Range<UInt64>]
        let selectedBytes: UInt64
    }

    private struct PatchDownloadPlan {
        let groups: [PatchDownloadGroup]
        let totalBytes: UInt64
    }

    /// Sort and size the selected cache segments identically for pre-download
    /// and update. Overlapping ranges are counted once by the cache.
    private func patchDownloadPlan(groups: PatchGroups, cache: SophonPatchCache) async throws -> PatchDownloadPlan {
        var planned: [PatchDownloadGroup] = []
        var total: UInt64 = 0
        for (_, (object, candidates)) in groups.sorted(by: { $0.key < $1.key }) {
            let ranges = candidates.map { $0.offset..<($0.offset + $0.length) }
            let size = try await cache.selectedBytes(object, ranges: ranges)
            guard size <= UInt64(Int64.max), total <= UInt64(Int64.max) - size else {
                throw SophonProtocolError.corrupt("差分资源大小溢出")
            }
            total += size
            planned.append(PatchDownloadGroup(object: object, ranges: ranges, selectedBytes: size))
        }
        return PatchDownloadPlan(groups: planned, totalBytes: total)
    }

    private func transferPatchPlan(_ plan: PatchDownloadPlan, cache: SophonPatchCache, predownload: Bool,
                                   checkSpace: @escaping @Sendable (UInt64) throws -> Void,
                                   progress: @escaping @Sendable (SophonProgress) async -> Void) async throws {
        var patchCompleted: UInt64 = 0
        let totalBytes = plan.totalBytes
        for (index, group) in plan.groups.enumerated() {
            try Task.checkCancellation()
            let completedBefore = patchCompleted
            let message = predownload
                ? L10n.text("正在预下载差分资源（阶段进度，%@/%@ 组）", String(index + 1), String(plan.groups.count))
                : L10n.text("正在下载差分补丁（阶段进度）")
            await progress(.init(fractionCompleted: totalBytes == 0 ? nil : Double(completedBefore) / Double(totalBytes),
                                 message: message, bytesCompleted: Int64(completedBefore), bytesTotal: Int64(totalBytes)))
            try await cache.download(group.object, ranges: group.ranges, beforeWrite: { try checkSpace($0) },
                                     transferProgress: { completed, isTransferring in
                let current = completedBefore + min(completed, group.selectedBytes)
                await progress(.init(fractionCompleted: totalBytes == 0 ? nil : Double(current) / Double(totalBytes),
                                     message: message, bytesCompleted: Int64(current), bytesTotal: Int64(totalBytes),
                                     isTransferring: isTransferring))
            })
            patchCompleted += group.selectedBytes
        }
    }

    private func addPatch(_ patch: SophonPatchFile, category: SophonPatchCategory, groups: inout PatchGroups) {
        let object = SophonPatchObject(file: patch, category: category)
        let key = "\(object.prefix.absoluteString)\n\(object.id)\n\(object.size)"
        groups[key, default: (object, [])].1.append(patch)
    }

    private nonisolated static func isProtectedUpdatePath(_ path: String) -> Bool {
        let key = path.lowercased()
        return key == "config.ini" || key == ".miplay-sophon-install.json"
    }

    /// Released updates select cached patches against the installed source and
    /// verified target manifests. A complete FULL cache wins.
    private func planPatches(needs: [(SophonFile, SophonCategory)], build: SophonBuild,
                             sourceVersion: String, cache: SophonResumeCache, root: URL,
                             evidence: InstalledPackageIntegrityVerifier.LocalEvidence? = nil) async throws -> PatchGroups {
        guard build.diffTags.contains(sourceVersion) else { return [:] }
        // A fully verified FULL cache needs no patch metadata. In particular,
        // a temporary patch service failure must not prevent its reuse.
        var uncached: [(SophonFile, SophonCategory)] = []
        for entry in needs {
            try Task.checkCancellation()
            if try !hasVerifiedFullCache(entry.0, cache: cache) { uncached.append(entry) }
        }
        guard !uncached.isEmpty else { return [:] }
        // Failure to fetch or validate a declared patch is not evidence that
        // a FULL download is necessary. Surface it so retry can reuse cache
        // instead of silently increasing the user's network traffic.
        let categories = try await patchClient.fetch(build: build, from: sourceVersion,
                                                    allowCompressedFallback: build.region == .global)
        var byCategory: [String: [String: SophonPatchFile]] = [:]
        for category in categories {
            guard byCategory[category.id] == nil else { throw SophonProtocolError.corrupt("差分资源分类重复") }
            byCategory[category.id] = Dictionary(uniqueKeysWithValues: category.files.map { ($0.path.lowercased(), $0) })
        }
        var groups: PatchGroups = [:]
        for (file, category) in uncached {
            try Task.checkCancellation()
            guard let patchCategory = categories.first(where: { $0.id == category.id }),
                  let patch = byCategory[category.id]?[file.path.lowercased()],
                  patch.size == file.size, patch.md5.lowercased() == file.md5.lowercased() else { continue }
            if let original = patch.originalPath {
                guard !Self.isProtectedUpdatePath(original) else { continue }
                let source = try safeURL(root: root, path: original)
                guard fm.fileExists(atPath: source.path) else { continue }
                let attrs = try fm.attributesOfItem(atPath: source.path)
                guard (attrs[.size] as? NSNumber)?.uint64Value == patch.originalSize,
                      let originalMD5 = patch.originalMD5 else { continue }
                // No need to fetch an object that cannot apply to this source.
                // A verified source receipt avoids hashing it a second time.
                if let evidence, evidence.verifiedLocalStamp(path: original) != nil {
                    guard evidence.declaredMD5(path: original)?.caseInsensitiveCompare(originalMD5) == .orderedSame else { continue }
                } else {
                    guard try fileMD5(source) == originalMD5 else { continue }
                }
            } else if patch.originalSize != 0 || patch.originalMD5 != nil { continue }
            addPatch(patch, category: patchCategory, groups: &groups)
        }
        return groups
    }

    func hasVerifiedFullCache(_ file: SophonFile, cache: SophonResumeCache) throws -> Bool {
        guard try cache.estimatedRemainingBytes(for: file) == 0 else { return false }
        let location = try cache.locations(for: file.path)
        guard fm.fileExists(atPath: location.data.path) else { return false }
        let checkpoint = try cache.checkpoint(at: location.checkpoint, key: location.key,
                                              count: file.chunks.count, dataExists: true)
        let reader = try StreamingFileHasher<Insecure.MD5>(path: location.data.path)
        defer { reader.close() }
        for (index, chunk) in file.chunks.enumerated() {
            try Task.checkCancellation()
            guard checkpoint.contains(index) else { return false }
            let result = try reader.hash(offset: chunk.offset, length: chunk.uncompressedSize)
            guard result.bytes == chunk.uncompressedSize, result.digest == chunk.md5.lowercased() else { return false }
        }
        return true
    }

    func openPatchCache(_ cache: SophonResumeCache) throws -> SophonPatchCache {
        let directory = cache.context.appendingPathComponent("patches", isDirectory: true)
        if Darwin.mkdir(directory.path, mode_t(0o700)) != 0 && errno != EEXIST {
            throw SophonProtocolError.corrupt("无法创建差分缓存目录")
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw SophonProtocolError.corrupt("差分缓存目录不安全")
        }
        return SophonPatchCache(root: directory, session: session)
    }

    internal func stagePatch(source: URL, diff: URL, output: URL, entry: SophonPatchFile,
                             diffOffset: UInt64? = nil) throws -> Bool {
        try Task.checkCancellation()
        let oldFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard oldFD >= 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(oldFD) }
        let diffFD = Darwin.open(diff.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard diffFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(diffFD) }
        var oldInfo = stat()
        guard fstat(oldFD, &oldInfo) == 0, (oldInfo.st_mode & S_IFMT) == S_IFREG,
              oldInfo.st_size >= 0, UInt64(oldInfo.st_size) == entry.originalSize else { return false }
        let expectedSource = entry.originalMD5 ?? SophonMetadataClient.md5(Data())
        guard try fileMD5(source) == expectedSource else { return false }
        try createResumeFile(output)
        var success = false
        defer { if !success { try? fm.removeItem(at: output) } }
        let outputHandle = try openResumeFile(output, writing: true)
        do {
            let offset = diffOffset ?? entry.offset
            var usedRawFile = false
            // A new-file entry can store the complete target directly in the
            // patch object, rather than wrapping it in HDIFF13. Authenticate
            // the exact bounded range before treating it as a staged result.
            if entry.originalPath == nil, entry.originalMD5 == nil, entry.originalSize == 0,
               entry.length == entry.size {
                var diffInfo = stat()
                guard fstat(diffFD, &diffInfo) == 0, (diffInfo.st_mode & S_IFMT) == S_IFREG,
                      diffInfo.st_size >= 0, offset <= UInt64(diffInfo.st_size),
                      entry.length <= UInt64(diffInfo.st_size) - offset else { return false }
                let input = FileHandle(fileDescriptor: diffFD, closeOnDealloc: false)
                try input.seek(toOffset: offset)
                var remaining = entry.length
                var hash = Insecure.MD5()
                while remaining > 0 {
                    try Task.checkCancellation()
                    let copied = try autoreleasepool {
                        guard let data = try input.read(upToCount: Int(min(remaining, 1024 * 1024))), !data.isEmpty else {
                            return 0
                        }
                        hash.update(data: data)
                        try outputHandle.write(contentsOf: data)
                        return data.count
                    }
                    guard copied > 0 else { return false }
                    remaining -= UInt64(copied)
                }
                let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                usedRawFile = digest == entry.md5.lowercased()
                if !usedRawFile {
                    // It may instead be an HDIFF13 patch whose encoded length
                    // happens to equal the target size.
                    try outputHandle.truncate(atOffset: 0)
                    try outputHandle.seek(toOffset: 0)
                }
            }
            if !usedRawFile {
                try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: outputHandle.fileDescriptor,
                                      offset: offset, length: entry.length,
                                      oldSize: entry.originalSize, newSize: entry.size)
            }
            try outputHandle.synchronize()
            try outputHandle.close()
            try Task.checkCancellation()
            // The source was authenticated before applying the patch. Compare
            // its metadata afterwards instead of reading the same bytes again.
            var after = stat()
            guard fstat(oldFD, &after) == 0,
                  after.st_dev == oldInfo.st_dev, after.st_ino == oldInfo.st_ino,
                  after.st_size == oldInfo.st_size,
                  after.st_mtimespec.tv_sec == oldInfo.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == oldInfo.st_mtimespec.tv_nsec,
                  after.st_ctimespec.tv_sec == oldInfo.st_ctimespec.tv_sec,
                  after.st_ctimespec.tv_nsec == oldInfo.st_ctimespec.tv_nsec,
                  try fileMD5(output) == entry.md5.lowercased() else { return false }
            success = true
            return true
        } catch is CancellationError { try? outputHandle.close(); throw CancellationError() }
        catch SophonHDiff.Error.invalidOrUnsupportedPatch { try? outputHandle.close(); try Task.checkCancellation(); return false }
        catch { try? outputHandle.close(); throw error }
    }

    /// Resolve OS-level aliases such as /var before checking files below the
    /// authorized game root. Foundation standardization maps /private/var
    /// back to /var, so use realpath to obtain the physical ancestor.
    func canonicalDestination(_ destination: URL) throws -> URL {
        guard destination.isFileURL else { throw SophonProtocolError.unsupported("游戏目录无效") }
        var current = destination.standardizedFileURL
        var missing: [String] = []
        while !fm.fileExists(atPath: current.path) {
            guard current.path != "/", !current.lastPathComponent.isEmpty else {
                throw SophonProtocolError.unsupported("找不到游戏目录的现有父目录")
            }
            missing.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
        guard let raw = realpath(current.path, nil) else {
            throw SophonProtocolError.unsupported("无法解析游戏目录")
        }
        defer { free(raw) }
        var result = URL(fileURLWithPath: String(cString: raw), isDirectory: true)
        for part in missing.reversed() { result.appendPathComponent(part, isDirectory: true) }
        return result
    }

    func validateRoot(_ root: URL) throws {
        guard root.isFileURL, root.path != "/" else { throw SophonProtocolError.unsupported("游戏目录无效") }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in root.pathComponents.dropFirst() {
            current.appendPathComponent(component, isDirectory: true)
            if let attrs = try? fm.attributesOfItem(atPath: current.path),
               let type = attrs[.type] as? FileAttributeType, type == .typeSymbolicLink {
                throw SophonProtocolError.unsupported("游戏路径包含符号链接")
            }
        }
    }

    private func validatedComponents(of path: String) throws -> [Substring] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw SophonProtocolError.corrupt("清单包含非法文件路径")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              components.first?.lowercased() != transactionName.lowercased(),
              components.first?.lowercased() != Self.resumeDirectoryName.lowercased(),
              components.first?.lowercased() != Self.conversionCacheDirectoryName,
              components.first?.lowercased().hasPrefix(".miplay-sophon-conversion-") != true else {
            throw SophonProtocolError.corrupt("清单包含不安全的文件路径")
        }
        return components
    }

    func safeURL(root: URL, path: String) throws -> URL {
        var result = root
        for part in try validatedComponents(of: path) {
            result.appendPathComponent(String(part))
            if let attrs = try? fm.attributesOfItem(atPath: result.path),
               let type = attrs[.type] as? FileAttributeType, type == .typeSymbolicLink {
                throw SophonProtocolError.unsupported(L10n.text("游戏路径包含符号链接：%@", path))
            }
        }
        return result
    }

    func validateFile(_ file: SophonFile) throws {
        guard isMD5(file.md5), file.size <= UInt64(Int64.max) else { throw SophonProtocolError.corrupt("清单包含无效的文件校验信息") }
        var end: UInt64 = 0
        for chunk in file.chunks.sorted(by: { $0.offset < $1.offset }) {
            guard !chunk.name.isEmpty, !chunk.name.contains("/"), !chunk.name.contains("\\"),
                  chunk.name != ".", chunk.name != "..", isMD5(chunk.md5),
                  chunk.uncompressedSize <= 512 * 1024 * 1024,
                  chunk.compressedSize <= 512 * 1024 * 1024,
                  chunk.offset == end, chunk.uncompressedSize <= UInt64.max - end else {
                throw SophonProtocolError.corrupt("清单包含无效的文件分块：\(file.path)")
            }
            end += chunk.uncompressedSize
        }
        guard end == file.size else { throw SophonProtocolError.corrupt("文件分块长度不一致：\(file.path)") }
    }

    private func isMD5(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    func fileMD5(_ url: URL, honorCancellation: Bool = true, noFollow: Bool = false) throws -> String {
        _ = noFollow // Sophon paths must never follow the final symlink.
        let reader = try StreamingFileHasher<Insecure.MD5>(path: url.path)
        defer { reader.close() }
        return try reader.hash(honorCancellation: honorCancellation).digest
    }

    /// Do not follow a cache symlink or mutate a hard-linked installed/user
    /// file if a crash occurred after the commit but before cache cleanup.
    func openResumeFile(_ url: URL, writing: Bool) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, (writing ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw SophonProtocolError.corrupt("无法安全打开续传缓存文件") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              !writing || info.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw SophonProtocolError.corrupt("续传缓存文件不是可安全写入的独立文件")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func createResumeFile(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw SophonProtocolError.corrupt("无法安全创建续传缓存文件") }
        Darwin.close(descriptor)
    }

    private func saveJournal(_ journal: Journal, work: URL) throws {
        let destination = work.appendingPathComponent("journal.json")
        try JSONEncoder().encode(journal).write(to: destination, options: .atomic)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private func installReceiptPayload(at record: URL) throws -> URL {
        let attributes = try fm.attributesOfItem(atPath: record.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { return record }
        guard try fm.contentsOfDirectory(atPath: record.path) == ["receipt.json"] else {
            throw SophonProtocolError.corrupt("已提交安装凭据目录无效")
        }
        return record.appendingPathComponent("receipt.json")
    }

    private func readInstallReceiptBytes(root: URL, game: GameType, region: GameClientRegion) throws -> Data? {
        guard try SophonResumeCache.isOwned(at: root, game: game, region: region) else { return nil }
        let url = root.appendingPathComponent(Self.resumeDirectoryName, isDirectory: true)
            .appendingPathComponent(installReceiptName)
        guard (try? fm.attributesOfItem(atPath: url.path)) != nil else { return nil }
        let handle = try openResumeFile(installReceiptPayload(at: url), writing: false)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0, size <= 64 * 1024 * 1024 else { throw SophonProtocolError.corrupt("已提交安装凭据大小无效") }
        try handle.seek(toOffset: 0)
        guard let bytes = try handle.readToEnd(), bytes.count == Int(size) else {
            throw SophonProtocolError.corrupt("已提交安装凭据读取失败")
        }
        return bytes
    }

    private func receiptDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func publishCommittedInstallReceipt(_ journal: Journal, root: URL, game: GameType, region: GameClientRegion) throws {
        try SophonResumeCache.ensureOwnedRoot(destination: root, game: game, region: region)
        let cacheRoot = root.appendingPathComponent(Self.resumeDirectoryName, isDirectory: true)
        let receipt = cacheRoot.appendingPathComponent(installReceiptName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(journal)
        let digest = receiptDigest(data)
        if let existing = try readInstallReceiptBytes(root: root, game: game, region: region) {
            guard receiptDigest(existing) == digest else {
                throw SophonProtocolError.corrupt("已有不同的安装凭据，已保留供恢复")
            }
        } else {
            try publishReceiptData(data, at: receipt)
            try synchronizeDirectory(cacheRoot)
        }
        receiptAuthorization = ReceiptAuthorization(destination: root.path, game: game, region: region, digest: digest)
    }

    /// The install directory lock serializes publication. A nonempty directory
    /// can be renamed into place on exFAT, which supports neither hard links
    /// nor RENAME_EXCL. Until the rename the journal remains authoritative.
    private func publishReceiptData(_ data: Data, at receipt: URL) throws {
        let staging = receipt.deletingLastPathComponent().appendingPathComponent(".receipt-\(UUID().uuidString)")
        guard Darwin.mkdir(staging.path, mode_t(0o700)) == 0 else { throw posixError(at: staging) }
        let payload = staging.appendingPathComponent("receipt.json")
        defer { _ = Darwin.unlink(payload.path); _ = Darwin.rmdir(staging.path) }
        let descriptor = Darwin.open(payload.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw posixError(at: payload) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch { try? handle.close(); throw error }
        if Darwin.renamex_np(payload.path, receipt.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == ENOTSUP || errno == ENOSYS || errno == EINVAL else { throw posixError(at: receipt) }
        var existing = stat()
        guard lstat(receipt.path, &existing) != 0 else { throw POSIXError(.EEXIST) }
        guard errno == ENOENT else { throw posixError(at: receipt) }
        try synchronizeDirectory(staging)
        guard Darwin.rename(staging.path, receipt.path) == 0 else { throw posixError(at: receipt) }
    }

    private func posixError(at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
    }

    private func readCommittedInstallReceipt(root: URL, game: GameType, region: GameClientRegion) throws -> SophonInstallResult? {
        guard let data = try readInstallReceiptBytes(root: root, game: game, region: region) else { return nil }
        let journal = try JSONDecoder().decode(Journal.self, from: data)
        guard journal.version == 1, journal.game == game, (journal.region ?? .cn) == region, journal.committed,
              journal.installMode == "install", let version = journal.targetVersion,
              try canonicalDestination(URL(fileURLWithPath: journal.destination, isDirectory: true)).path == root.path else {
            throw SophonProtocolError.corrupt("已提交安装凭据与游戏目录不匹配")
        }
        try verifyCommittedInstall(journal, root: root, game: game, region: region, version: version)
        receiptAuthorization = ReceiptAuthorization(destination: root.path, game: game, region: region, digest: receiptDigest(data))
        return SophonInstallResult(version: version)
    }

    /// Acknowledge only a receipt validated or published by this installer
    /// instance. Call after registry and version persistence have succeeded.
    public func finalizeCommittedInstall(destination: URL, game: GameType, region: GameClientRegion = .cn, holding suppliedLock: SophonDirectoryLock? = nil) throws {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        let directoryLock = try operationLock(at: root, holding: suppliedLock)
        defer { if suppliedLock == nil { directoryLock.release() } }
        guard let authorization = receiptAuthorization, authorization.destination == root.path,
              authorization.game == game, authorization.region == region,
              let data = try readInstallReceiptBytes(root: root, game: game, region: region),
              receiptDigest(data) == authorization.digest else {
            throw SophonProtocolError.corrupt("安装凭据未验证或已变化，无法确认登记")
        }
        let directory = root.appendingPathComponent(Self.resumeDirectoryName, isDirectory: true)
        let receipt = directory.appendingPathComponent(installReceiptName)
        let payload = try installReceiptPayload(at: receipt)
        // Open with O_NOFOLLOW and ensure the path still names the same inode
        // immediately before unlinking it.
        let descriptor = Darwin.open(payload.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw SophonProtocolError.corrupt("安装凭据无法安全打开") }
        defer { Darwin.close(descriptor) }
        var opened = stat(), named = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_size > 0, opened.st_size <= 64 * 1024 * 1024 else {
            throw SophonProtocolError.corrupt("安装凭据大小无效")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let openedBytes = try handle.readToEnd(), openedBytes.count == Int(opened.st_size),
              receiptDigest(openedBytes) == authorization.digest,
              lstat(payload.path, &named) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG, (named.st_mode & S_IFMT) == S_IFREG,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
            throw SophonProtocolError.corrupt("安装凭据发生变化，已停止清理")
        }
        if payload.path == receipt.path {
            guard Darwin.unlink(receipt.path) == 0 else { throw posixError(at: receipt) }
        } else {
            // Remove publication in one rename. A crash between unlink and
            // rmdir must never leave an apparently committed empty receipt.
            let retired = directory.appendingPathComponent(".acknowledged-\(UUID().uuidString)")
            guard Darwin.rename(receipt.path, retired.path) == 0 else { throw posixError(at: receipt) }
            _ = Darwin.unlink(retired.appendingPathComponent("receipt.json").path)
            _ = Darwin.rmdir(retired.path)
        }
        // The game registration already committed before this cleanup. Some
        // external filesystems do not support directory fsync; a successfully
        // removed receipt must not turn a completed installation into failure.
        try? synchronizeDirectory(directory)
        receiptAuthorization = nil
        // Other version namespaces and unknown content are deliberately kept.
        try? SophonResumeCache.cleanupEmptyOwnedRoot(destination: root, game: game, region: region)
    }

    private func synchronizeDirectory(_ directory: URL) throws {
        try SophonResumeCache.synchronizeDirectory(directory)
    }

    /// A completed initial install may have been interrupted before the game
    /// registry persisted it. Revalidate every recorded target and the
    /// mandatory client identity before returning an install result.
    private func verifyCommittedInstall(_ journal: Journal, root: URL, game: GameType, region: GameClientRegion, version: String) throws {
        guard !version.isEmpty, version.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else {
            throw SophonProtocolError.corrupt("已提交安装的版本记录无效")
        }
        let executable = SophonGameProfile.executable(for: game, region: region).lowercased()
        var seen = Set<String>()
        for operation in journal.operations {
            let key = operation.path.lowercased()
            guard seen.insert(key).inserted, operation.deletion != true,
                  !operation.hadExisting, operation.originalMD5 == nil,
                  isMD5(operation.installedMD5) else {
                throw SophonProtocolError.corrupt("已提交安装的操作记录无效")
            }
            let target = try safeURL(root: root, path: operation.path)
            guard fm.fileExists(atPath: target.path),
                  try fileMD5(target, honorCancellation: false) == operation.installedMD5.lowercased() else {
                throw SophonProtocolError.corrupt("已提交安装的文件校验失败：\(operation.path)")
            }
        }
        var required = [executable, "config.ini", ".miplay-sophon-install.json"]
        if region == .channel, let path = game.bilibiliSDKRelativePath {
            required += [path.lowercased(), "sdk_pkg_version"]
        }
        guard seen.isSuperset(of: required) else {
            throw SophonProtocolError.corrupt("已提交安装缺少必要文件记录")
        }
        let markerURL = try safeURL(root: root, path: ".miplay-sophon-install.json")
        let marker = try JSONDecoder().decode(InstallIdentity.self, from: Data(contentsOf: markerURL))
        guard marker.game == game, marker.region == region.rawValue else { throw SophonProtocolError.corrupt("已提交安装的游戏来源无效") }
        let configURL = try safeURL(root: root, path: "config.ini")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        let versions = config.components(separatedBy: .newlines).compactMap { line -> String? in
            let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return pair.count == 2 && pair[0].lowercased() == "game_version" ? pair[1] : nil
        }
        guard versions == [version] else { throw SophonProtocolError.corrupt("已提交安装的版本与游戏配置不一致") }
        try verifyInstallation(game: game, region: region, root: root, confirmedMainland: false)
    }

    private struct InstallIdentity: Codable {
        let game: GameType
        let region: String
    }

    /// HoyoPlay package markers and language-specific game directories are
    /// independent of particular voice files, whose names change per release.
    func installedAudioLanguages(game: GameType, region: GameClientRegion = .cn, root: URL) throws -> Set<String> {
        let candidates = SophonGameProfile.audioResources(for: game, region: region)
        var result = Set<String>()
        for (language, marker, directory) in candidates {
            let markerURL = try safeURL(root: root, path: "Audio_\(marker)_pkg_version")
            let directoryURL = try safeURL(root: root, path: directory)
            if fm.fileExists(atPath: markerURL.path) || fm.fileExists(atPath: directoryURL.path) {
                result.insert(language)
            }
        }
        // Games without detectable installed voice resources receive the
        // mainland default, as they would on a new installation.
        return result.isEmpty ? ["zh-cn"] : result
    }

    func verifyInstallation(game: GameType, region: GameClientRegion, root: URL,
                            confirmedMainland: Bool, repairingExecutable: Bool = false, converting: Bool = false) throws {
        _ = try SophonGameProfile.gameID(for: game, region: region)
        let configURL = try safeURL(root: root, path: "config.ini")
        var config = try String(contentsOf: configURL, encoding: .utf8)
        if config.hasPrefix("\u{feff}") { config.removeFirst() }
        let identityKeys: Set<String> = ["channel", "sub_channel", "cps", "game_biz", "uapc"]
        var values: [String: String] = [:]
        var inGeneral = true
        let mismatch = SophonProtocolError.unsupported("游戏目录与所选客户端区域不匹配")
        for line in config.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("["), text.hasSuffix("]") {
                inGeneral = text.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).lowercased() == "general"
                continue
            }
            guard inGeneral, !text.hasPrefix("#"), !text.hasPrefix(";") else { continue }
            let pair = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            guard identityKeys.contains(key) else { continue }
            guard values.updateValue(pair[1], forKey: key) == nil else { throw mismatch }
        }

        let biz: String
        if region == .global {
            guard let globalBiz = game.definition.globalBiz,
                  values["channel"] == "1", ["0", "1"].contains(values["sub_channel"] ?? ""),
                  ["mihoyo", "gw_pc", "hoyoverse", "hoyoverse_pc"].contains(values["cps"]?.lowercased() ?? "") else {
                throw mismatch
            }
            biz = globalBiz
        } else if region == .channel {
            guard values["channel"] == "14", values["sub_channel"] == "0", values["cps"]?.lowercased() == "bilibili",
                  let sdkPath = game.bilibiliSDKRelativePath else { throw mismatch }
            for path in [sdkPath, "sdk_pkg_version"] {
                let sdkFile = try safeURL(root: root, path: path)
                let handle = try openResumeFile(sdkFile, writing: false)
                defer { try? handle.close() }
                guard try handle.seekToEnd() > 0 else { throw mismatch }
            }
            biz = game.definition.mainlandBiz
        } else {
            let publisher = values["cps"]?.lowercased()
            guard values["channel"] == "1", values["sub_channel"] == "1", publisher == "mihoyo" || (converting && publisher == "gw_pc") else {
                throw SophonProtocolError.unsupported("游戏渠道不是可确认的国服官服")
            }
            biz = game.definition.mainlandBiz
        }

        let executable = SophonGameProfile.executable(for: game, region: region)
        let executableURL = try safeURL(root: root, path: executable)
        let executableExists = fm.fileExists(atPath: executableURL.path)
        guard executableExists || repairingExecutable else { throw mismatch }
        if game == .genshinImpact {
            let otherRegion: GameClientRegion = region == .global ? .cn : .global
            let otherExecutable = SophonGameProfile.executable(for: game, region: otherRegion)
            let otherURL = try safeURL(root: root, path: otherExecutable)
            guard !fm.fileExists(atPath: otherURL.path) else { throw mismatch }
        }

        let publisher = values["cps"]?.lowercased()
        var hasIdentity = region == .global && (publisher == "hoyoverse" || publisher == "hoyoverse_pc")
        if let configuredBiz = values["game_biz"], !configuredBiz.isEmpty {
            guard configuredBiz.lowercased() == biz else { throw mismatch }
            hasIdentity = true
        }
        if let uapc = values["uapc"], !uapc.isEmpty {
            let oppositeSuffix = region == .global ? "_cn" : "_global"
            guard let accounts = try? JSONSerialization.jsonObject(with: Data(uapc.utf8)) as? [String: Any],
                  accounts[biz] != nil, !accounts.keys.contains(where: { $0.lowercased().hasSuffix(oppositeSuffix) }) else {
                throw mismatch
            }
            hasIdentity = true
        }

        let markerURL = try safeURL(root: root, path: ".miplay-sophon-install.json")
        if fm.fileExists(atPath: markerURL.path) {
            let handle = try openResumeFile(markerURL, writing: false)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 4097), data.count <= 4096,
                  let marker = try? JSONDecoder().decode(InstallIdentity.self, from: data),
                  marker.game == game, marker.region == region.rawValue else { throw mismatch }
            hasIdentity = true
        }
        let sharedExecutableRequiresIdentity = region == .global ? game != .genshinImpact :
            region == .cn && game.definition.requiresMainlandIdentityConfirmation
        if !hasIdentity && (!executableExists || sharedExecutableRequiresIdentity) {
            guard region == .cn && confirmedMainland else { throw mismatch }
        }
    }

    func updatedConfig(mode: SophonInstallMode, game: GameType, region: GameClientRegion, version: String, sourceVersion: String, existing: Data?) throws -> Data {
        guard !version.isEmpty, version.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else {
            throw SophonProtocolError.corrupt("游戏版本号无效")
        }
        switch mode {
        case .install:
            if region == .global {
                guard let biz = game.definition.globalBiz else {
                    throw SophonProtocolError.unsupported("此游戏缺少国际服客户端标识")
                }
                let publisher = game == .honkaiStarRail ? "hoyoverse_PC" : "mihoyo"
                let accounts = #"uapc={"\#(biz)":{"uapc":""},"hyp":{"uapc":""}}"#
                let config = "[General]\r\ngame_version=\(version)\r\nchannel=1\r\nsub_channel=1\r\ncps=\(publisher)\r\ngame_biz=\(biz)\r\n\(accounts)\r\n"
                return Data(config.utf8)
            }
            if region == .channel {
                let biz = game.definition.mainlandBiz
                let accounts = #"uapc={"\#(biz)":{"uapc":""},"hyp":{"uapc":""}}"#
                return Data("[General]\r\ngame_version=\(version)\r\nchannel=14\r\nsub_channel=0\r\ncps=bilibili\r\ngame_biz=\(biz)\r\n\(accounts)\r\n".utf8)
            }
            return Data("[General]\r\ngame_version=\(version)\r\nchannel=1\r\nsub_channel=1\r\ncps=mihoyo\r\n".utf8)
        case .update, .updateConfirmedMainland:
            guard let existing, var config = String(data: existing, encoding: .utf8) else {
                throw SophonProtocolError.corrupt("游戏配置无法读取")
            }
            let regex = try NSRegularExpression(pattern: "(?im)^[ \\t]*game_version[ \\t]*=[^\\r\\n]*")
            let range = NSRange(config.startIndex..<config.endIndex, in: config)
            guard regex.numberOfMatches(in: config, range: range) == 1,
                  config.components(separatedBy: .newlines).contains(where: { line in
                      let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                      return pair.count == 2 && pair[0].lowercased() == "game_version" && pair[1] == sourceVersion
                  }) else { throw SophonProtocolError.corrupt("游戏配置版本在下载期间发生变化") }
            config = regex.stringByReplacingMatches(in: config, range: range, withTemplate: "game_version=\(version)")
            return Data(config.utf8)
        }
    }
}
