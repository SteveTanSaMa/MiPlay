//
//  WineRuntimeProvider.swift
//  MiPlay
//

import Foundation
import Darwin

/// All supported game clients are mainland builds. Give managed Wine an
/// explicit locale instead of inheriting the developer shell's C/en locale.
/// This selects Wine's default language; existing in-game preferences remain
/// owned by the game and are never rewritten here.
enum ManagedWineLocale {
    nonisolated static func environment(adding values: [String: String] = [:]) -> [String: String] {
        var environment = values
        for key in ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"] {
            environment[key] = "zh_CN.UTF-8"
        }
        environment["LANGUAGE"] = "zh_CN:zh"
        return environment
    }
}

// Source: Architecture Design -> Service Contract -> WineRuntimeProvider
// Source: Architecture Design -> ADR 006 -> fixed Wine executable and prefix

/// Keeps the fixed Wine/shared prefix as migration seeds and leases an isolated
/// writable runtime and prefix for each game.
public actor WineRuntimeProvider {
    public struct PreparedPrefix: Sendable, Equatable {
        public let url: URL

        internal init(url: URL) {
            self.url = url
        }

        public var path: String { url.path }
    }

    public enum WineError: Error, LocalizedError, Sendable {
        case wineNotInstalled
        case prefixCreationFailed(String)
        case environmentNotReady(String)
        case wineBinaryNotFound(String)
        case prefixBusy
        case recoveryRequired(String)
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .wineNotInstalled: return L10n.text("Wine 运行时未安装")
            case .prefixCreationFailed(let detail): return L10n.text("Wine 前缀创建失败: %@", String(describing: detail))
            case .environmentNotReady(let detail): return L10n.text("Wine 环境未就绪: %@", String(describing: detail))
            case .wineBinaryNotFound(let path): return L10n.text("Wine 二进制文件未找到: %@", String(describing: path))
            case .prefixBusy: return L10n.text("Wine 游戏环境正在被占用")
            case .recoveryRequired(let detail): return L10n.text("Wine prefix 需要恢复: %@", String(describing: detail))
            case .cancelled: return L10n.text("Wine 环境准备已取消")
            }
        }
    }

    private let processManager: ProcessManager
    private let fileSystemRepository: GameFileSystemRepository
    private let logWriter: LogWriter?
    /// 读取 `AppData.gameEnvironmentSettings`（Metal HUD / 帧率 / Retina / 左 Command）。
    /// 可选依赖：测试与旧调用点不传时使用默认值（Retina 开、左 Command 不映射）。
    private let persistenceStore: PersistenceStore?
    private var activePrefixLease: SharedWinePrefixLease?
    private var prefixLockDescriptor: Int32?
    private var gameLocks: [String: WineGameEnvironmentStorage.GameLease] = [:]
    private var activeGamePrefixLeases: [String: SharedWinePrefixLease] = [:]
    /// 已验证过的 wine binary 指纹（见 `load(runtime:)`）。
    private var verifiedBinaryFingerprints: Set<String> = []

    public init(
        processManager: ProcessManager,
        fileSystemRepository: GameFileSystemRepository,
        logWriter: LogWriter? = nil,
        persistenceStore: PersistenceStore? = nil
    ) {
        self.processManager = processManager
        self.fileSystemRepository = fileSystemRepository
        self.logWriter = logWriter
        self.persistenceStore = persistenceStore
        self.activePrefixLease = nil
    }

    deinit {
        if let descriptor = prefixLockDescriptor { close(descriptor) }
    }

    /// Loads only a runtime identity produced by WineVersionManager.
    ///
    /// 一次启动流程里会有多个调用方请求同一 runtime（readiness → lease →
    /// 编排器 → prefix 准备，共 4–6 次）。每次 `wine --version` 都要拉起一个
    /// wine 进程，因此这里按 binary 指纹（路径 + 大小 + 修改时间）在进程内缓存
    /// 验证结果：同一 binary 只探针一次；runtime 被重新下载/替换后指纹变化，
    /// 会重新验证。
    internal func load(runtime: ManagedWineRuntime) async throws -> URL {
        guard let descriptor = WineRuntimeDescriptor.approved(tag: runtime.identity) else {
            throw WineError.environmentNotReady(L10n.text("不是已批准的 Wine runtime"))
        }
        let runtimeRoot = runtime.rootURL.resolvingSymlinksInPath().standardizedFileURL
        let wineBinaryURL = runtime.binaryURL
        if runtime.gameID != nil {
            try WineGameEnvironmentStorage.validate(runtime: runtime, support: await fileSystemRepository.appSupportDirectory())
        }
        let expectedSource = descriptor.sourceRoot(support: await fileSystemRepository.appSupportDirectory())
            .resolvingSymlinksInPath().standardizedFileURL
        let sourceIsManaged = runtimeRoot == expectedSource
        guard (runtime.gameID != nil || sourceIsManaged),
              wineBinaryURL.deletingLastPathComponent().deletingLastPathComponent()
                .resolvingSymlinksInPath().standardizedFileURL == runtimeRoot,
              FileManager.default.fileExists(atPath: wineBinaryURL.path) else {
            throw WineError.wineBinaryNotFound(wineBinaryURL.path)
        }
        guard FileManager.default.isExecutableFile(atPath: wineBinaryURL.path) else {
            throw WineError.environmentNotReady(L10n.text("Wine binary 不可执行"))
        }
        if let fingerprint = Self.binaryFingerprint(at: wineBinaryURL),
           verifiedBinaryFingerprints.contains(fingerprint) {
            await logWriter?.record(.init(
                level: .info,
                module: "WineRuntimeProvider",
                eventName: "wine.runtime.readiness",
                wineTag: runtime.tagName,
                phase: "binaryCheck",
                result: "completed",
                messageCode: "wine.runtime.ready",
                fields: ["reasonCode": "cachedBinaryVerification"]
            ))
            return wineBinaryURL
        }
        await logWriter?.record(.init(
            level: .info,
            module: "WineRuntimeProvider",
            eventName: "wine.runtime.readiness",
            wineTag: runtime.tagName,
            phase: "binaryCheck",
            result: "inProgress",
            messageCode: "wine.runtime.check_started"
        ))
        do {
            let output = try await processManager.launchAndWait(
                executablePath: wineBinaryURL.path,
                arguments: ["--version"],
                environment: ManagedWineLocale.environment(),
                timeout: 10
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !output.isEmpty else { throw WineError.environmentNotReady(L10n.text("Wine 版本检测无输出")) }
            if let fingerprint = Self.binaryFingerprint(at: wineBinaryURL) {
                verifiedBinaryFingerprints.insert(fingerprint)
            }
            await logWriter?.record(.init(
                level: .info,
                module: "WineRuntimeProvider",
                eventName: "wine.runtime.readiness",
                wineTag: runtime.tagName,
                phase: "binaryCheck",
                result: "completed",
                messageCode: "wine.runtime.ready"
            ))
            return wineBinaryURL
        } catch let error as WineError { throw error }
        catch is CancellationError { throw WineError.cancelled }
        catch { throw WineError.environmentNotReady(error.localizedDescription) }
    }

    /// Legacy test/migration seam. Production code must use `load(runtime:)`.
    internal func load(runtimePath: String) async throws -> String {
        let runtimeURL = URL(fileURLWithPath: runtimePath)
        let rootURL: URL
        switch runtimeURL.lastPathComponent {
        case "wine":
            rootURL = runtimeURL.deletingLastPathComponent().deletingLastPathComponent()
        case "bin":
            rootURL = runtimeURL.deletingLastPathComponent()
        default:
            rootURL = runtimeURL
        }
        let runtime = ManagedWineRuntime(
            tagName: rootURL.lastPathComponent,
            rootURL: rootURL
        )
        return try await load(runtime: runtime).path
    }

    /// Acquires the exclusive lease for the shared prefix. The lease is held by
    /// the launch orchestrator from preparation through process cleanup.
    internal func acquireSharedPrefixLease(runtimeIdentity: String = WineVersionManager.fixedRuntimeTag) async throws -> SharedWinePrefixLease {
        let prefixURL = await sharedPrefixURL()
        // Do not suspend between checking ownership and publishing the lease.
        guard activePrefixLease == nil else { throw WineError.prefixBusy }
        let parent = prefixURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lockURL = parent.appendingPathComponent(".miplay-shared-prefix.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw WineError.environmentNotReady(L10n.text("无法锁定共享 Wine prefix")) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw WineError.prefixBusy
        }
        let prefix = SharedWinePrefix(
            identity: WineVersionManager.sharedPrefixIdentity,
            url: prefixURL,
            runtimeIdentity: runtimeIdentity
        )
        let lease = SharedWinePrefixLease(prefix: prefix)
        prefixLockDescriptor = descriptor
        activePrefixLease = lease
        return lease
    }

    internal func releaseSharedPrefixLease(_ lease: SharedWinePrefixLease) throws {
        guard activePrefixLease?.id == lease.id else {
            throw WineError.recoveryRequired(L10n.text("共享 prefix lease 释放顺序不一致"))
        }
        activePrefixLease = nil
        if let descriptor = prefixLockDescriptor {
            close(descriptor)
            prefixLockDescriptor = nil
        }
    }

    /// Read-only projection for settings and recovery. Never creates or upgrades
    /// an environment, and does not acquire a launch lease.
    internal func gameEnvironmentSnapshot(gameID: String, variant: WineRuntimeVariant = .stable) async throws -> ManagedGameWineEnvironmentSnapshot? {
        try WineGameEnvironmentStorage.snapshot(support: await fileSystemRepository.appSupportDirectory(), gameID: gameID, variant: variant)?.snapshot
    }

    internal func gameEnvironmentSnapshots(gameID: String) async throws -> [ManagedGameWineEnvironmentSnapshot] {
        let support = await fileSystemRepository.appSupportDirectory()
        return try WineRuntimeVariant.allCases.compactMap {
            try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID, variant: $0)?.snapshot
        }
    }

    internal func gameEnvironment(gameID: String, variant: WineRuntimeVariant = .stable) async throws -> ManagedGameWineEnvironmentSnapshot? {
        try await gameEnvironmentSnapshot(gameID: gameID, variant: variant)
    }

    internal func hasGameEnvironment(gameID: String, variant: WineRuntimeVariant = .stable) async -> Bool {
        (try? await gamePrefixURL(gameID: gameID, variant: variant)) != nil
    }

    internal func gamePrefixURL(gameID: String, variant: WineRuntimeVariant = .stable) async throws -> URL? {
        try WineGameEnvironmentStorage.snapshot(support: await fileSystemRepository.appSupportDirectory(),
                                               gameID: gameID, variant: variant, includeCold: true)?.snapshot.prefix.url
    }


    /// Reclaims Wine storage the library no longer references: retired
    /// (non-selectable) experimental trees, orphaned game environments,
    /// superseded generations and disposable prefix caches. Best effort: every
    /// candidate is re-validated, a busy game is skipped, and failures are
    /// swallowed so maintenance can never block startup or a launch.
    internal func maintainEnvironmentStorage(knownGameIDs: Set<String>, busyGameIDs: Set<String>) async {
        let support = await fileSystemRepository.appSupportDirectory().resolvingSymlinksInPath().standardizedFileURL
        let selectable = Set(WineRuntimeVariant.selectableCases.map(\.runtimeTag))
        var reclaimed = 0
        for tag in WineEnvironmentMaintenance.experimentalTags(support: support) where !selectable.contains(tag) {
            let root = support.appendingPathComponent("WineExperiments/\(tag)", isDirectory: true)
            guard !WineEnvironmentMaintenance.hasLiveProcess(in: root) else { continue }
            do {
                try FileManager.default.removeItem(at: root)
                reclaimed += 1
            } catch {
                await logWriter?.warning("退役 Wine 版本清理跳过: \(tag)", module: "WineRuntimeProvider")
            }
        }
        var grouped: [String: [WineEnvironmentMaintenance.GameEnvironment]] = [:]
        for environment in WineEnvironmentMaintenance.enumerate(support: support) {
            grouped[environment.gameID, default: []].append(environment)
        }
        for (gameID, environments) in grouped {
            guard !busyGameIDs.contains(gameID),
                  let lease = try? WineGameEnvironmentStorage.GameLease.acquireIfAvailable(
                    gameID: gameID, support: support) else { continue }
            defer { withExtendedLifetime(lease) {} }
            let directories = Set(environments.map(\.keyDirectory))
            let orphaned = !knownGameIDs.contains(gameID)
            for directory in directories {
                guard !WineEnvironmentMaintenance.hasLiveProcess(in: directory) else { continue }
                if orphaned {
                    do { try FileManager.default.removeItem(at: directory); reclaimed += 1 }
                    catch { await logWriter?.warning("孤儿 Wine 环境清理跳过: \(gameID)", module: "WineRuntimeProvider") }
                    continue
                }
                guard let current = environments.first(where: { $0.keyDirectory == directory && $0.isCurrent })?.generationURL else { continue }
                for environment in environments where environment.keyDirectory == directory && environment.generationURL != current {
                    do { try FileManager.default.removeItem(at: environment.generationURL); reclaimed += 1 }
                    catch { continue }
                }
                WineEnvironmentMaintenance.removeDisposableCaches(
                    inPrefix: current.appendingPathComponent("prefix", isDirectory: true))
                guard let selected = environments.first(where: { $0.generationURL == current }),
                      selected.variant.descriptor.supportsColdStorage else { continue }
                do {
                    if try WineGameEnvironmentStorage.reclaimIdleRuntime(
                        support: support, gameID: gameID, variant: selected.variant, expectedGeneration: current
                    ) { reclaimed += 1 }
                } catch {
                    await logWriter?.warning("保留未确认可还原的 Wine 副本：\(selected.tag)", module: "WineRuntimeProvider")
                }
            }
        }
        if reclaimed > 0 {
            await logWriter?.info("Wine 环境维护回收 \(reclaimed) 项", module: "WineRuntimeProvider")
        }
    }

    /// One-time migration away from artifacts the app can no longer use: the
    /// retired CrossOver runtime, its stable-layout game environments, stale
    /// experiment trees of now-managed versions, and a shared prefix seeded by
    /// a runtime outside `retainedTags`. Best effort.
    internal func migrateLegacyWineStorage(retainedTags: Set<String>, resetSharedPrefix: Bool) async {
        let support = await fileSystemRepository.appSupportDirectory().resolvingSymlinksInPath().standardizedFileURL
        var reclaimed = 0
        // 1. A retired experiment tree for a now-managed version is unusable.
        for tag in retainedTags {
            guard let descriptor = WineRuntimeDescriptor.approved(tag: tag),
                  !descriptor.variant.isExperimental else { continue }
            let stale = descriptor.experimentRoot(support: support)
            if WineGameEnvironmentStorage.exists(stale), !WineEnvironmentMaintenance.hasLiveProcess(in: stale) {
                try? FileManager.default.removeItem(at: stale)
                reclaimed += 1
            }
        }
        // 2. Stable-layout game directories that only contain retired runtimes.
        var legacyByKey: [URL: (gameID: String, tags: Set<String>)] = [:]
        for legacy in WineEnvironmentMaintenance.legacyStableGenerations(support: support, retainedTags: retainedTags) {
            var entry = legacyByKey[legacy.keyDirectory] ?? (legacy.gameID, [])
            entry.gameID = legacy.gameID
            entry.tags.insert(legacy.tag)
            legacyByKey[legacy.keyDirectory] = entry
        }
        for (keyDirectory, entry) in legacyByKey where entry.tags.isDisjoint(with: retainedTags) {
            guard !WineEnvironmentMaintenance.hasLiveProcess(in: keyDirectory) else { continue }
            guard let lease = try? WineGameEnvironmentStorage.GameLease.acquireIfAvailable(
                gameID: entry.gameID, support: support) else { continue }
            withExtendedLifetime(lease) {}
            try? FileManager.default.removeItem(at: keyDirectory)
            reclaimed += 1
        }
        // 3. Retired runtime directories.
        for directory in WineEnvironmentMaintenance.legacyRuntimeDirectories(support: support, retainedTags: retainedTags) {
            guard !WineEnvironmentMaintenance.hasLiveProcess(in: directory) else { continue }
            try? FileManager.default.removeItem(at: directory)
            reclaimed += 1
        }
        // 4. A seed bootstrapped by a different runtime must be rebuilt.
        if resetSharedPrefix {
            let shared = support.appendingPathComponent("WinePrefixes/shared", isDirectory: true)
            if WineGameEnvironmentStorage.exists(shared), !WineEnvironmentMaintenance.hasLiveProcess(in: shared) {
                try? FileManager.default.removeItem(at: shared)
                reclaimed += 1
            }
        }
        if reclaimed > 0 {
            await logWriter?.info("已迁移并清理 \(reclaimed) 项旧 Wine 资产", module: "WineRuntimeProvider")
        }
    }

    /// Locks the current generation without consulting/changing the Wine seed.
    /// Recovery must use this API so an upgrade cannot hide an old journal.
    internal func acquireExistingGameEnvironment(gameID: String, variant: WineRuntimeVariant = .stable) async throws -> ManagedGameWineEnvironment? {
        let support = await fileSystemRepository.appSupportDirectory()
        try acquireGameLock(gameID: gameID, support: support)
        do {
            // Another variant can retain an orphan wineserver after a crash.
            try await confirmOtherVariantsStopped(gameID: gameID, excluding: variant, support: support)
            guard let stored = try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID, variant: variant) else {
                releaseGameLock(gameID: gameID)
                return nil
            }
            return installGameLease(gameID: gameID, snapshot: stored.snapshot)
        } catch {
            releaseGameLock(gameID: gameID)
            throw error
        }
    }

    /// A whole generation is published atomically. Only the first migration or
    /// a changed Wine seed copies files; later calls preserve the user's prefix.
    internal func acquireGameEnvironment(gameID: String, runtime sourceRuntime: ManagedWineRuntime) async throws -> ManagedGameWineEnvironment {
        guard sourceRuntime.gameID == nil,
              let descriptor = WineRuntimeDescriptor.approved(tag: sourceRuntime.tagName),
              descriptor.variant.isSelectable,
              descriptor.variant.isAvailable() else {
            throw WineError.environmentNotReady(L10n.text("未批准的游戏 Wine 运行时组合"))
        }
        let variant = descriptor.variant
        let support = await fileSystemRepository.appSupportDirectory()
        try acquireGameLock(gameID: gameID, support: support)
        do {
            _ = try await load(runtime: sourceRuntime)
            let expectedSource = descriptor.sourceRoot(support: support)
                .resolvingSymlinksInPath().standardizedFileURL
            guard sourceRuntime.rootURL.resolvingSymlinksInPath().standardizedFileURL == expectedSource else {
                throw WineError.environmentNotReady(L10n.text("Wine 迁移源不属于本应用数据目录"))
            }
            try await confirmOtherVariantsStopped(gameID: gameID, excluding: variant, support: support)
            let shared = await sharedPrefixURL()
            // Seed readers can coexist across different games. Bootstrap and
            // legacy recovery take the same lock exclusively.
            let seedLock = try acquireSeedReadLock(prefix: shared)
            defer { close(seedLock) }
            let stamp = try WineGameEnvironmentStorage.stamp(runtime: sourceRuntime.rootURL)
            if let restored = try WineGameEnvironmentStorage.restoreColdRuntime(
                for: descriptor, support: support, gameID: gameID, source: sourceRuntime, sourceStamp: stamp) {
                return installGameLease(gameID: gameID, snapshot: restored.snapshot)
            }
            let previous = try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID, variant: variant)
            let canReuseLayout = previous.map { $0.generationURL.lastPathComponent.count <= 36 } ?? false
            if let previous, canReuseLayout, previous.manifest.sourceStamp == stamp {
                return installGameLease(gameID: gameID, snapshot: previous.snapshot)
            }
            let fingerprint = try WineGameEnvironmentStorage.fingerprint(runtime: sourceRuntime.rootURL)
            if let previous, canReuseLayout, previous.manifest.sourceStamp != nil,
               previous.manifest.sourceFingerprint == fingerprint {
                try WineGameEnvironmentStorage.updateSourceIdentity(previous, sourceRuntime: sourceRuntime,
                                                                    stamp: stamp, fingerprint: fingerprint)
                return installGameLease(gameID: gameID, snapshot: previous.snapshot)
            }
            var migrationBase = previous
            if migrationBase == nil, !variant.isExperimental {
                for other in WineRuntimeVariant.selectableCases where other != variant && !other.isExperimental {
                    if let existing = try WineGameEnvironmentStorage.snapshot(
                        support: support, gameID: gameID, variant: other, includeCold: true
                    ) {
                        migrationBase = existing
                        break
                    }
                }
            }
            let sourcePrefix: URL
            if let previous = migrationBase, previous.runtimePresent {
                sourcePrefix = previous.snapshot.prefix.url
                try await observePrefixStopped(runtime: previous.snapshot.runtime, prefixURL: sourcePrefix, timeout: 2)
                // A crash may leave a deployment journal without a persisted
                // recovery record. The game lock plus non-destructive -w allow
                // completing that transaction before migrating this prefix.
                try GraphicsRuntimeDeployment.recoverPending(
                    runtimeRootURL: previous.snapshot.runtime.rootURL, prefixURL: sourcePrefix)
                // Old manifests can disagree just because Finder changed metadata.
                // Verify the restored runtime before adopting the new identity.
                if canReuseLayout, previous.manifest.sourceStamp == nil,
                   try WineGameEnvironmentStorage.fingerprint(runtime: previous.snapshot.runtime.rootURL) == fingerprint {
                    try WineGameEnvironmentStorage.updateSourceIdentity(previous, sourceRuntime: sourceRuntime,
                                                                        stamp: stamp, fingerprint: fingerprint)
                    return installGameLease(gameID: gameID, snapshot: previous.snapshot)
                }
            } else if let cold = migrationBase {
                sourcePrefix = cold.snapshot.prefix.url
            } else {
                sourcePrefix = shared
                if !variant.isExperimental, WineGameEnvironmentStorage.exists(shared) {
                    try await observePrefixStopped(runtime: sourceRuntime, prefixURL: shared, timeout: 2)
                }
            }
            for prefix in [sourcePrefix, shared] {
                guard !WineGameEnvironmentStorage.exists(prefix.appendingPathComponent(".miplay-graphics-deployment")),
                      !WineGameEnvironmentStorage.exists(prefix.appendingPathComponent(".miplay-arm64-dxmt-deployment")) else {
                    throw WineError.recoveryRequired(L10n.text("请先恢复旧 Wine 图形部署事务，再建立独立游戏环境"))
                }
            }
            let stored = try WineGameEnvironmentStorage.publish(support: support, gameID: gameID,
                sourceRuntime: sourceRuntime, fingerprint: fingerprint, sourceStamp: stamp,
                previous: migrationBase, sharedPrefix: shared)
            return installGameLease(gameID: gameID, snapshot: stored.snapshot)
        } catch {
            releaseGameLock(gameID: gameID)
            throw error
        }
    }

    internal func releaseGamePrefixLease(_ lease: SharedWinePrefixLease) throws {
        guard let gameID = activeGamePrefixLeases.first(where: { $0.value.id == lease.id })?.key else {
            throw WineError.recoveryRequired(L10n.text("游戏 Wine 环境 lease 释放顺序不一致"))
        }
        releaseGameLock(gameID: gameID)
    }

    internal func prepareGamePrefix(runtime: ManagedWineRuntime, lease: SharedWinePrefixLease) async throws -> PreparedPrefix {
        guard runtime.gameID != nil, owns(lease, runtime: runtime) else {
            throw WineError.environmentNotReady(L10n.text("缺少独立游戏 runtime 或有效 lease"))
        }
        let marker = lease.prefix.url.appendingPathComponent(WineGameEnvironmentStorage.preparedMarkerName)
        let expected = Data(runtime.rootURL.standardizedFileURL.path.utf8)
        var isPrepared = false
        if WineGameEnvironmentStorage.exists(marker) {
            let attributes = try FileManager.default.attributesOfItem(atPath: marker.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 4096 else {
                throw WineError.recoveryRequired(L10n.text("游戏 Wine 准备标记无效"))
            }
            isPrepared = try Data(contentsOf: marker) == expected
        }
        let prefix = try await prepareSharedPrefix(runtime: runtime, lease: lease, forceWineboot: !isPrepared)
        await applyPasswordFont(runtime: runtime, prefix: prefix.url)
        // Each new generation needs wineboot before a renderer is deployed.
        // drive_c alone cannot prove that Wine has refreshed paths/builtins for
        // this copied runtime; otherwise the game's first launch overwrites it.
        if !isPrepared { try expected.write(to: marker, options: .atomic) }
        return prefix
    }

    private func applyPasswordFont(runtime: ManagedWineRuntime, prefix: URL) async {
        guard WineRuntimeDescriptor.approved(tag: runtime.identity)?.variant.isExperimental != true else { return }
        guard let assets = LaunchCompatibilityEnvironment.bundledAssetRootURL() else { return }
        do {
            let installed = try WinePasswordFont.install(in: prefix, assets: assets)
            let commands = WinePasswordFont.missingRegistrationCommands(in: prefix)
            for arguments in commands {
                _ = try await processManager.launchAndWait(
                    executablePath: runtime.rootURL.appendingPathComponent("bin/wine").path,
                    arguments: arguments,
                    environment: ManagedWineLocale.environment(adding: ["WINEPREFIX": prefix.path]),
                    workingDirectory: prefix.path, timeout: 15
                )
            }
            if installed || !commands.isEmpty {
                await logWriter?.record(.init(
                    level: .info, module: "WineRuntimeProvider", eventName: "wine.fonts",
                    gameID: runtime.gameID, wineTag: runtime.identity, phase: "install", result: "completed",
                    messageCode: "wine.fonts.password_mask_installed"
                ))
            }
        } catch {
            await logWriter?.record(.init(
                level: .warning, module: "WineRuntimeProvider", eventName: "wine.fonts",
                gameID: runtime.gameID, wineTag: runtime.identity, phase: "install", result: "failed",
                errorCategory: "unknown", messageCode: "wine.fonts.password_mask_unavailable"
            ))
        }
    }

    /// Read-only quiescence check under the update's game lock. No generation
    /// is created and an existing wineserver is never terminated.
    internal func confirmGameStoppedForUpdate(gameID: String) async throws {
        for environment in try await gameEnvironmentSnapshots(gameID: gameID) {
            try await observePrefixStopped(runtime: environment.runtime, prefixURL: environment.prefix.url, timeout: 2)
        }
    }

    internal func confirmGamePrefixStopped(runtime: ManagedWineRuntime, lease: SharedWinePrefixLease, timeout: TimeInterval = 2) async throws {
        try await confirmSharedPrefixStopped(runtime: runtime, lease: lease, timeout: timeout)
    }

    internal func shutdownGamePrefix(runtime: ManagedWineRuntime, lease: SharedWinePrefixLease) async throws {
        try await shutdownSharedPrefix(runtime: runtime, lease: lease)
        guard owns(lease, runtime: runtime), runtime.gameID != nil,
              FileManager.default.isExecutableFile(atPath: runtime.rootURL.appendingPathComponent("bin/wineserver").path) else { return }
        try await WineOrphanDeviceCleanup.terminate(runtimeURL: runtime.rootURL, prefixURL: lease.prefix.url)
    }

    private func acquireGameLock(gameID: String, support: URL) throws {
        guard gameLocks[gameID] == nil,
              let lease = try WineGameEnvironmentStorage.GameLease.acquireIfAvailable(gameID: gameID, support: support)
        else { throw WineError.prefixBusy }
        gameLocks[gameID] = lease
        do {
            for variant in WineRuntimeVariant.allCases {
                try WineGameEnvironmentStorage.removeAbandonedStaging(support: support, gameID: gameID, variant: variant)
            }
        }
        catch { releaseGameLock(gameID: gameID); throw error }
    }

    private func confirmOtherVariantsStopped(gameID: String, excluding variant: WineRuntimeVariant, support: URL) async throws {
        // Managed (non-experimental) versions share one game directory, so a
        // generation from another managed tag is the same tree, not an orphan.
        // Only the retired experiment layout gets a separate per-variant tree.
        for other in WineRuntimeVariant.allCases
        where other != variant && other.isExperimental != variant.isExperimental {
            guard let stored = try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID, variant: other) else { continue }
            try await observePrefixStopped(runtime: stored.snapshot.runtime, prefixURL: stored.snapshot.prefix.url, timeout: 2)
        }
    }

    private func releaseGameLock(gameID: String) {
        activeGamePrefixLeases.removeValue(forKey: gameID)
        gameLocks.removeValue(forKey: gameID)
    }

    private func installGameLease(gameID: String, snapshot: ManagedGameWineEnvironmentSnapshot) -> ManagedGameWineEnvironment {
        let lease = SharedWinePrefixLease(prefix: snapshot.prefix)
        activeGamePrefixLeases[gameID] = lease
        return ManagedGameWineEnvironment(gameID: gameID, runtime: snapshot.runtime, lease: lease)
    }

    private func acquireSeedReadLock(prefix: URL) throws -> Int32 {
        let parent = prefix.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let descriptor = open(parent.appendingPathComponent(".miplay-shared-prefix.lock").path,
                              O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw WineError.environmentNotReady(L10n.text("无法锁定 Wine 迁移源")) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { close(descriptor); throw WineError.prefixBusy }
        return descriptor
    }

    private func owns(_ lease: SharedWinePrefixLease, runtime: ManagedWineRuntime) -> Bool {
        if let gameID = runtime.gameID {
            return activeGamePrefixLeases[gameID]?.id == lease.id && lease.prefix.runtimeIdentity == runtime.identity
        }
        return activePrefixLease?.id == lease.id && lease.prefix.runtimeIdentity == runtime.identity
    }

    /// Applies the Wine "Mac Driver" display and keyboard properties the
    /// supported games rely on: user-configured Retina/keyboard settings and
    /// the fixed window movement policy used by Mission Control.
    ///
    /// 值已经写进 prefix 就跳过：`wine reg add` 会冷启动 wineserver，实测约
    /// 3.7s（warm 0.66s），是启动流程里最大的一段固定开销。注册表在 wineserver
    /// 退出时落盘（每次启动清理都会 `wineserver -k`），因此 wine 未运行时
    /// `user.reg` 就是权威值；prefix 被重建后文件缺失，会自动回到写入路径。
    private func applyManagedDisplaySettings(wineBinary: String, prefixPath: String) async {
        let desired = await desiredDisplaySettings()
        var appliedKeys: [String] = []
        var failedKeys: [String] = []
        for (key, value) in desired.registryValues.sorted(by: { $0.key < $1.key }) {
            if Self.macDriverValue(forKey: key, atPrefixPath: prefixPath) == value { continue }
            do {
                _ = try await processManager.launchAndWait(
                    executablePath: wineBinary,
                    arguments: [
                        "reg", "add", "HKCU\\Software\\Wine\\Mac Driver",
                        "/v", key, "/t", "REG_SZ", "/d", value, "/f"
                    ],
                    environment: ManagedWineLocale.environment(adding: ["WINEPREFIX": prefixPath]),
                    workingDirectory: prefixPath,
                    timeout: 15
                )
                appliedKeys.append(key)
            } catch {
                failedKeys.append(key)
            }
        }

        if !appliedKeys.isEmpty || !failedKeys.isEmpty {
            await logWriter?.record(.init(
                level: failedKeys.isEmpty ? .info : .warning,
                module: "WineRuntimeProvider",
                eventName: "wine.display.settings",
                phase: "apply",
                result: failedKeys.isEmpty ? "completed" : "failed",
                errorCategory: failedKeys.isEmpty ? "none" : "unknown",
                messageCode: failedKeys.isEmpty
                    ? "wine.display.settings_applied"
                    : "wine.display.settings_failed",
                fields: ["itemCount": String(appliedKeys.count)]
            ))
        } else {
            await logWriter?.record(.init(
                level: .info,
                module: "WineRuntimeProvider",
                eventName: "wine.display.settings",
                phase: "apply",
                result: "completed",
                messageCode: "wine.display.settings_already_applied",
                fields: ["reasonCode": "alreadyApplied"]
            ))
        }
    }

    /// AppData 里持久化的显示/按键设置；没有 store 时返回默认值。
    private func desiredDisplaySettings() async -> GameEnvironmentSettings {
        guard let persistenceStore,
              let appData = try? await persistenceStore.readAppData() else {
            return GameEnvironmentSettings()
        }
        return appData.gameEnvironmentSettings
    }

    /// 读取 prefix 的 `user.reg`，返回
    /// `HKCU\Software\Wine\Mac Driver\<key>` 的当前值（无则 nil）。只读文件，
    /// 不拉起任何 wine 进程。
    nonisolated internal static func macDriverValue(forKey key: String, atPrefixPath prefixPath: String) -> String? {
        let registryURL = URL(fileURLWithPath: prefixPath, isDirectory: true)
            .appendingPathComponent("user.reg")
        guard let content = try? String(contentsOf: registryURL, encoding: .utf8) else { return nil }
        var inMacDriverSection = false
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inMacDriverSection = line.contains(#"Software\\Wine\\Mac Driver"#)
                continue
            }
            guard inMacDriverSection, line.hasPrefix("\"\(key)\"=") else { continue }
            // 形如 `"RetinaMode"="y"`：取最后一个引号对之间的内容。
            let components = line.components(separatedBy: "\"")
            return components.count >= 4 ? components[components.count - 2] : nil
        }
        return nil
    }

    /// wine binary 身份指纹（路径 + 大小 + 修改时间）。runtime 被替换后指纹变化。
    nonisolated internal static func binaryFingerprint(at url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? UInt64,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return "\(url.path)|\(size)|\(modified.timeIntervalSince1970)"
    }

    /// Stops the managed wineserver for the leased shared prefix. Wine keeps
    /// this service alive after the last Windows process exits, so releasing
    /// only the Swift lease would not fully release the prefix.
    internal func shutdownSharedPrefix(
        runtime: ManagedWineRuntime,
        lease: SharedWinePrefixLease
    ) async throws {
        guard owns(lease, runtime: runtime) else {
            throw WineError.recoveryRequired(L10n.text("共享 prefix lease 已失效"))
        }
        let runtimeRoot = runtime.rootURL.resolvingSymlinksInPath().standardizedFileURL
        let serverURL = runtimeRoot.appendingPathComponent("bin/wineserver")
        guard FileManager.default.fileExists(atPath: serverURL.path) else { return }
        guard FileManager.default.isExecutableFile(atPath: serverURL.path) else {
            throw WineError.environmentNotReady(L10n.text("managed wineserver 不可执行"))
        }
        let processID = try await processManager.launch(
            executablePath: serverURL.path,
            arguments: ["-k"],
            environment: ManagedWineLocale.environment(adding: ["WINEPREFIX": lease.prefix.url.path]),
            workingDirectory: lease.prefix.url.path
        )
        let result = try await processManager.waitForTermination(processID: processID, timeout: 10)
        // `wineserver -k` exits 1 when no server is running. That state already
        // satisfies this call's goal (no managed server left behind), so it is
        // accepted alongside the clean kill.
        guard !result.terminatedBySignal, result.statusCode == 0 || result.statusCode == 1 else {
            throw WineError.recoveryRequired(L10n.text("managed wineserver -k 未确认: 退出码 %@", String(describing: result.statusCode)))
        }
        try await confirmSharedPrefixStopped(runtime: runtime, lease: lease, timeout: 10)
    }

    /// Observes the old prefix without terminating it. This is required before
    /// recovering graphics after a launcher restart: the game may still live.
    /// A timeout terminates only this short-lived waiter, never the server/game.
    internal func confirmSharedPrefixStopped(
        runtime: ManagedWineRuntime,
        lease: SharedWinePrefixLease,
        timeout: TimeInterval = 2
    ) async throws {
        guard owns(lease, runtime: runtime) else {
            throw WineError.recoveryRequired(L10n.text("共享 prefix lease 已失效"))
        }
        try await observePrefixStopped(runtime: runtime, prefixURL: lease.prefix.url, timeout: timeout)
    }

    private func observePrefixStopped(runtime: ManagedWineRuntime, prefixURL: URL, timeout: TimeInterval) async throws {
        let server = runtime.rootURL.appendingPathComponent("bin/wineserver")
        guard FileManager.default.isExecutableFile(atPath: server.path) else {
            throw WineError.recoveryRequired(L10n.text("无法确认旧 Wine 会话是否结束：wineserver 不可用"))
        }
        do {
            _ = try await processManager.launchAndWait(
                executablePath: server.path, arguments: ["-w"],
                environment: ManagedWineLocale.environment(adding: ["WINEPREFIX": prefixURL.path]),
                timeout: timeout
            )
        } catch {
            throw WineError.recoveryRequired(L10n.text("旧 Wine 会话尚未确认结束，请先正常退出游戏后重试：%@", String(describing: error.localizedDescription)))
        }
    }

    internal func sharedPrefixURL() async -> URL {
        await fileSystemRepository.appSupportDirectory()
            .appendingPathComponent("WinePrefixes/shared", isDirectory: true)
    }

    /// Runs `wine wineboot -u` with the same binary that will launch the game.
    /// When a lease is supplied, ownership remains with the caller.
    internal func prepareSharedPrefix(
        runtime: ManagedWineRuntime,
        lease: SharedWinePrefixLease? = nil,
        forceWineboot: Bool = false
    ) async throws -> PreparedPrefix {
        let variant = WineRuntimeDescriptor.approved(tag: runtime.tagName)?.variant
        guard variant?.isSelectable == true else {
            throw WineError.environmentNotReady(L10n.text("未批准的游戏 Wine 运行时组合"))
        }
        let isExperimental = variant?.isExperimental == true
        if isExperimental {
            guard runtime.gameID != nil, let lease, owns(lease, runtime: runtime) else {
                throw WineError.environmentNotReady(L10n.text("实验 Wine 只能准备已租用的独立游戏 prefix"))
            }
        }
        await logWriter?.record(.init(
            level: .info,
            module: "WineRuntimeProvider",
            eventName: "wine.prefix.readiness",
            wineTag: runtime.tagName,
            phase: "prepare",
            result: "inProgress",
            messageCode: "wine.prefix.prepare_started"
        ))
        try Task.checkCancellation()
        let prefixLease: SharedWinePrefixLease
        let ownsLease: Bool
        if let lease {
            guard owns(lease, runtime: runtime) else {
                throw WineError.environmentNotReady(L10n.text("共享 prefix lease 与 runtime 不匹配"))
            }
            prefixLease = lease
            ownsLease = false
        } else {
            prefixLease = try await acquireSharedPrefixLease(runtimeIdentity: runtime.identity)
            ownsLease = true
        }
        let wineBinary = try await load(runtime: runtime).path
        let prefixURL = prefixLease.prefix.url
        let prefixPath = prefixURL.path
        let alreadyReady = isSharedPrefixReady(at: prefixURL) && !forceWineboot
        if alreadyReady {
            await applyManagedDisplaySettings(wineBinary: wineBinary, prefixPath: prefixPath)
            await logWriter?.record(.init(
                level: .info,
                module: "WineRuntimeProvider",
                eventName: "wine.prefix.readiness",
                wineTag: runtime.tagName,
                phase: "prepare",
                result: "completed",
                messageCode: "wine.prefix.ready"
            ))
            if ownsLease { try releaseSharedPrefixLease(prefixLease) }
            return PreparedPrefix(url: prefixURL)
        }

        let prefixExistedBefore = FileManager.default.fileExists(atPath: prefixPath)
        do {
            try FileManager.default.createDirectory(at: prefixURL, withIntermediateDirectories: true)
            let bootstrap = variant?.usesCXPreview == true
                ? WineCompatibilityCatalog.PrefixBootstrap(suppressOptionalInstallers: true, timeoutSeconds: 180)
                : (WineCompatibilityCatalog.profile(for: runtime.identity)?.prefixBootstrap ?? .standard)
            let environment = ManagedWineLocale.environment(adding: [
                "WINEPREFIX": prefixPath,
                "WINEDLLOVERRIDES": bootstrap.dllOverrides
            ])
            _ = try await processManager.launchAndWait(
                executablePath: wineBinary,
                arguments: ["wineboot", "-u"],
                environment: environment,
                workingDirectory: prefixPath,
                timeout: TimeInterval(bootstrap.timeoutSeconds)
            )
            try Task.checkCancellation()
            guard FileManager.default.fileExists(atPath: prefixURL.appendingPathComponent("drive_c").path) else {
                throw WineError.prefixCreationFailed(L10n.text("wineboot 完成但 drive_c 未生成"))
            }
            await applyManagedDisplaySettings(wineBinary: wineBinary, prefixPath: prefixPath)
            await logWriter?.record(.init(
                level: .info,
                module: "WineRuntimeProvider",
                eventName: "wine.prefix.readiness",
                wineTag: runtime.tagName,
                phase: "prepare",
                result: "completed",
                messageCode: "wine.prefix.ready"
            ))
            if ownsLease { try releaseSharedPrefixLease(prefixLease) }
            return PreparedPrefix(url: prefixURL)
        } catch is CancellationError {
            await logWriter?.record(.init(
                level: .warning,
                module: "WineRuntimeProvider",
                eventName: "wine.prefix.readiness",
                wineTag: runtime.tagName,
                phase: "prepare",
                result: "cancelled",
                errorCategory: "userCancelled",
                messageCode: "wine.prefix.cancelled"
            ))
            if !prefixExistedBefore {
                do { try FileManager.default.removeItem(at: prefixURL) }
                catch {
                    if ownsLease { try? releaseSharedPrefixLease(prefixLease) }
                    throw WineError.recoveryRequired(L10n.text("准备已取消，未完成前缀清理失败: %@", String(describing: error.localizedDescription)))
                }
            }
            if ownsLease { try? releaseSharedPrefixLease(prefixLease) }
            throw WineError.cancelled
        } catch let error as WineError {
            await logWriter?.record(.init(
                level: .error,
                module: "WineRuntimeProvider",
                eventName: "wine.prefix.readiness",
                wineTag: runtime.tagName,
                phase: "prepare",
                result: "failed",
                errorCategory: "processStartFailed",
                messageCode: "wine.prefix.failed"
            ))
            let originalDetail = error.localizedDescription
            if !prefixExistedBefore {
                do { try FileManager.default.removeItem(at: prefixURL) }
                catch {
                    if ownsLease { try? releaseSharedPrefixLease(prefixLease) }
                    throw WineError.recoveryRequired(L10n.text("%@; 未完成前缀清理失败: %@", String(describing: originalDetail), String(describing: error.localizedDescription)))
                }
            }
            if ownsLease { try? releaseSharedPrefixLease(prefixLease) }
            throw error
        } catch {
            await logWriter?.record(.init(
                level: .error,
                module: "WineRuntimeProvider",
                eventName: "wine.prefix.readiness",
                wineTag: runtime.tagName,
                phase: "prepare",
                result: "failed",
                errorCategory: "processStartFailed",
                messageCode: "wine.prefix.failed"
            ))
            let originalDetail = error.localizedDescription
            if !prefixExistedBefore {
                do { try FileManager.default.removeItem(at: prefixURL) }
                catch {
                    if ownsLease { try? releaseSharedPrefixLease(prefixLease) }
                    throw WineError.recoveryRequired(L10n.text("%@; 未完成前缀清理失败: %@", String(describing: originalDetail), String(describing: error.localizedDescription)))
                }
            }
            if ownsLease { try? releaseSharedPrefixLease(prefixLease) }
            throw WineError.prefixCreationFailed(originalDetail)
        }
    }

    /// Legacy shared-seed test seam. The historical gameID never selected an
    /// isolated environment. Production game launch must acquireGameEnvironment
    /// and prepareGamePrefix using the returned runtime and lease.
    internal func preparePrefix(for gameID: String, runtimePath: String) async throws -> String {
        let runtimeURL = URL(fileURLWithPath: runtimePath)
        let rootURL: URL
        switch runtimeURL.lastPathComponent {
        case "wine":
            rootURL = runtimeURL.deletingLastPathComponent().deletingLastPathComponent()
        case "bin":
            rootURL = runtimeURL.deletingLastPathComponent()
        default:
            rootURL = runtimeURL
        }
        let runtime = ManagedWineRuntime(
            tagName: rootURL.lastPathComponent,
            rootURL: rootURL
        )
        _ = gameID
        return try await prepareSharedPrefix(runtime: runtime).path
    }

    /// Legacy seed projection only; use gameEnvironmentSnapshot for a game.
    internal func isPrefixReady(for gameID: String) async -> Bool {
        _ = gameID
        return await isSharedPrefixReady()
    }

    /// Legacy seed test seam. A game path is optional until migration and must
    /// be queried with gamePrefixURL; this method intentionally never guesses it.
    internal func getPrefixPath(for gameID: String) async -> String {
        _ = gameID
        return await sharedPrefixURL().path
    }

    internal func isSharedPrefixReady() async -> Bool {
        isSharedPrefixReady(at: await sharedPrefixURL())
    }

    private func isSharedPrefixReady(at prefixURL: URL) -> Bool {
        let root = prefixURL.resolvingSymlinksInPath().standardizedFileURL
        let parent = root.deletingLastPathComponent()
        return root.path.hasPrefix(parent.path + "/")
            && FileManager.default.fileExists(atPath: root.appendingPathComponent("drive_c").path)
            && FileManager.default.fileExists(atPath: root.appendingPathComponent("dosdevices").path)
    }
}
