//
//  GameLaunchSession.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import Foundation
import Darwin

// Source: Architecture Design -> Service Contract -> LaunchOrchestrator
// Source: Architecture Design -> ADR 007 -> running requires process health confirmation

/// Coordinates preflight, Wine prefix preparation, process health confirmation and
/// the committed Game state transition. Process and file objects never escape here.
actor GameLaunchSession {
    typealias LaunchError = LaunchOrchestrator.LaunchError
    typealias LaunchPhase = LaunchOrchestrator.LaunchPhase
    typealias LaunchResult = LaunchOrchestrator.LaunchResult

    private let gameID: String
    private let preLaunchValidator: PreLaunchValidator
    private let wineRuntimeProvider: WineRuntimeProvider
    private let wineVersionManager: WineVersionManager
    private let processManager: ProcessManager
    private let performanceOptionManager: PerformanceOptionManager
    private let gameRegistry: GameRegistry
    private let fileSystemRepository: GameFileSystemRepository
    private let logWriter: LogWriter
    private let applicationLauncher: ApplicationLauncher

    /// 通过 LaunchServices 启动的后台监控会话，实际游戏窗口持有 Dock 图标。
    private struct ActiveApplication: Sendable {
        let sessionID: UUID
        let pid: pid_t
        let logURL: URL
        let statusURL: URL
    }

    private struct NativeDualSenseSession {
        let directory: URL
        let lock: Int32

        static func acquire(in support: URL) -> Self? {
            // One session drives the physical Bluetooth output at a time.
            let path = support.appendingPathComponent("native-dualsense.lock").path
            let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return nil
            }
            // AF_UNIX paths have a short limit, including the pad socket name.
            var template = Array("/tmp/miplay-pad.XXXXXX".utf8CString)
            let directory = template.withUnsafeMutableBufferPointer { buffer -> URL? in
                guard let base = buffer.baseAddress, let created = mkdtemp(base) else { return nil }
                return URL(fileURLWithPath: String(cString: created), isDirectory: true)
            }
            guard let directory else {
                close(descriptor)
                return nil
            }
            return Self(directory: directory, lock: descriptor)
        }

        func release() {
            try? FileManager.default.removeItem(at: directory)
            close(lock)
        }
    }

    private var currentLaunchProcessID: UUID?
    private var installationLease: GameInstallationLease?
    private var currentGameID: String?
    /// 本次启动会话的进程退出事实是否已确认（`monitorProcess` 的退出等待返回后置位）。
    /// 用于区分"游戏可能仍在运行"与"进程已退出、只剩共享 prefix 清理"两种情况，
    /// 决定恢复入口能否在本次会话内重试（见 `canRetryProcessExitRecovery`）。
    private var sessionProcessExited = false
    private var cancellationRequested = false
    private var activeSecurityScopes: [UUID: SecurityScopedAccess] = [:]
    private var activePrefixLease: SharedWinePrefixLease?
    private var activeManagedRuntime: ManagedWineRuntime?
    private var nativeDualSenseSession: NativeDualSenseSession?
    /// A lease released by a crashed launcher does not prove its Wine child
    /// stopped. Until this observation succeeds, cleanup must never send -k.
    private var activePrefixQuiescenceVerified = false
    private var processRecoveryInProgress = false
    private var activeStagedGameFiles: [LaunchCompatibilityEnvironment.StagedGameFile] = []
    private var stagedGameLocation: GameLocation?
    private var activeApplication: ActiveApplication?
    private var activeDirectOutputLog: ApplicationLauncher.GameOutputLog?
    private var processMonitorTask: (sessionID: UUID, task: Task<Void, Never>)?
    private var winePreparationTask: Task<ManagedWineRuntime, Error>?
    private var lsfgPreparationTask: Task<LSFGLaunchEnvironment.Plan?, Error>?
    private var activeLaunchOperationID: UUID?
    private var launchRegistration: Game?
    private var enteredLaunching = false
    private var preparationRecoveryRecordID: String?

    init(
        gameID: String,
        preLaunchValidator: PreLaunchValidator,
        wineRuntimeProvider: WineRuntimeProvider,
        wineVersionManager: WineVersionManager,
        processManager: ProcessManager,
        performanceOptionManager: PerformanceOptionManager,
        gameRegistry: GameRegistry,
        fileSystemRepository: GameFileSystemRepository? = nil,
        logWriter: LogWriter,
        applicationLauncher: ApplicationLauncher = ApplicationLauncher()
    ) {
        self.gameID = gameID
        self.preLaunchValidator = preLaunchValidator
        self.wineRuntimeProvider = wineRuntimeProvider
        self.wineVersionManager = wineVersionManager
        self.processManager = processManager
        self.performanceOptionManager = performanceOptionManager
        self.gameRegistry = gameRegistry
        self.fileSystemRepository = fileSystemRepository ?? GameFileSystemRepository()
        self.logWriter = logWriter
        self.applicationLauncher = applicationLauncher
        self.activePrefixLease = nil
        self.activeManagedRuntime = nil
    }

    public func launch(game: Game, configuration: GameLaunchConfiguration = .standard,
                       verificationProgress: (@Sendable (Double?) async -> Void)? = nil) async -> LaunchResult {
        guard game.id == gameID else { return .failure(.processLaunchFailed(L10n.text("游戏会话标识不一致"))) }
        guard !processRecoveryInProgress else {
            return .failure(.recoveryRequired(L10n.text("现有游戏会话正在恢复，请稍后再启动")))
        }
        guard (activePrefixLease == nil && activeStagedGameFiles.isEmpty) || currentLaunchProcessID != nil else {
            return .failure(.recoveryRequired(L10n.text("当前游戏的启动准备尚未清理，请先恢复会话")))
        }
        guard currentLaunchProcessID == nil, currentGameID == nil else {
            return .failure(.gameAlreadyRunning(game.type.displayName))
        }
        currentGameID = game.id
        launchRegistration = game
        enteredLaunching = false
        sessionProcessExited = false
        cancellationRequested = false
        let operationID = UUID()
        activeLaunchOperationID = operationID
        // 启动耗时埋点：各阶段事件带 `durationMs`（从 launch.start 起算），
        // 用于比较优化前后的真实启动开销（日志时间戳只有秒级精度）。
        let launchStartedAt = ContinuousClock.now
        func elapsedMilliseconds() -> String {
            let elapsed = ContinuousClock.now - launchStartedAt
            let milliseconds = elapsed.components.seconds * 1000
                + elapsed.components.attoseconds / 1_000_000_000_000_000
            return String(milliseconds)
        }
        defer {
            if currentLaunchProcessID == nil, activePrefixLease == nil,
               activeStagedGameFiles.isEmpty,
               preparationRecoveryRecordID == nil {
                currentGameID = nil
                installationLease = nil
                launchRegistration = nil
                enteredLaunching = false
            }
        }

        // A previous MiPlay process can exit while its Wine child survives.
        // Its kernel lease is then released, but the shared renderer must not
        // be recovered or replaced for another game until that session is clear.
        let pendingRecoveries = await gameRegistry.pendingRecoveryRecords()
        if let recovery = pendingRecoveries.first(where: { LaunchOrchestrator.recoveryBlocksLaunch($0, gameID: game.id) }) {
            return .failure(.recoveryRequired(L10n.text("请先恢复现有游戏会话，再启动游戏：%@", String(describing: recovery.detail))))
        }

        await logWriter.info("开始启动游戏: \(game.type.displayName)", module: "LaunchOrchestrator")
        await logWriter.record(.init(
            level: .info,
            module: "LaunchOrchestrator",
            eventName: "launch.start",
            operationID: operationID,
            gameID: game.id,
            phase: "validation",
            result: "inProgress",
            messageCode: "launch.started",
            fields: configuration == .compatibility ? ["reasonCode": "compatibilityLaunchRequested"] : [:]
        ))

        let graphicsSettings: GraphicsLaunchSettings
        do {
            graphicsSettings = try await configuration.graphicsSettings(for: game.id, using: wineVersionManager)
        } catch {
            return await failLaunch(gameID: game.id, error: .wineEnvironmentError(error.localizedDescription))
        }
        let (validation, verifiedLease) = await preLaunchValidator.validateForLaunch(
            game: game, progress: verificationProgress, graphicsSettings: graphicsSettings
        )
        guard validation.isPassed, let verifiedLease else {
            await logWriter.error("启动校验未通过", module: "LaunchOrchestrator")
            await logWriter.record(.init(
                level: .error,
                module: "LaunchOrchestrator",
                eventName: "launch.preflight",
                operationID: operationID,
                gameID: game.id,
                phase: "validation",
                result: "failed",
                errorCategory: "permissionDenied",
                messageCode: "launch.preflight_failed"
            ))
            return await failLaunch(
                gameID: game.id,
                error: .validationFailed(validation.errors)
            )
        }
        installationLease = verifiedLease
        await verificationProgress?(nil) // Verification finished; Wine preparation is indeterminate.
        if cancellationRequested { return await cancelAfterFailure() }

        let location: GameLocation
        do {
            let registration = try await gameRegistry.beginGameLaunch(id: game.id, holding: verifiedLease)
            launchRegistration = registration
            enteredLaunching = true
            guard let registeredLocation = registration.location else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("没有有效 security-scoped bookmark"))
            }
            location = registeredLocation
        } catch GameRegistry.RegistrationError.permissionRequired(let detail) {
            return await failLaunch(gameID: game.id, error: .directoryAuthorization(detail))
        } catch {
            return await failLaunch(gameID: game.id, error: .persistenceFailed(error.localizedDescription))
        }

        do {
            let scopedAccess = try fileSystemRepository.acquireSecurityScopedAccess(location)
            var processID: UUID?
            var directHelperStatus: ApplicationLauncher.DirectHelperStatus?
            do {
                // Persist the refreshed bookmark before starting the child. The
                // scope remains held until the process exits or cleanup confirms
                // termination.
                if scopedAccess.resolvedLocation.requiresPersistenceUpdate(from: location) {
                    try await gameRegistry.updateResolvedLocation(
                        id: game.id,
                        location: scopedAccess.resolvedLocation
                    )
                }

                let resolvedURL = scopedAccess.url
                guard verifiedLease.matches(resolvedURL) else {
                    throw LaunchError.directoryAuthorization(L10n.text("游戏目录授权尚未确认"))
                }
                try Task.checkCancellation()
                guard !isCancellationRequested() else { throw LaunchError.cancelled }

                let supportDirectory = await fileSystemRepository.appSupportDirectory()
                // Bridge source resolution and the per-game environment lease.
                // Idle cleanup takes the exclusive form of this cross-process lock.
                let distribution = graphicsSettings.runtimeVariant.descriptor
                var runtimeUse = distribution.supportsColdStorage
                    ? try await WineRuntimeColdStorage.acquireUse(for: distribution, support: supportDirectory)
                    : nil
                defer { withExtendedLifetime(runtimeUse) {} }
                let sourceRuntime: ManagedWineRuntime
                let runtimePreparation = Task { [wineVersionManager] in
                    try await wineVersionManager.runtimeForLaunch(settings: graphicsSettings)
                }
                winePreparationTask = runtimePreparation
                defer { winePreparationTask = nil }
                do {
                    sourceRuntime = try await withTaskCancellationHandler {
                        try await runtimePreparation.value
                    } onCancel: {
                        runtimePreparation.cancel()
                    }
                } catch {
                    if isCancellationRequested() || Task.isCancelled { throw CancellationError() }
                    throw LaunchError.wineEnvironmentError(error.localizedDescription)
                }
                try Task.checkCancellation()
                guard !isCancellationRequested() else { throw CancellationError() }

                await logWriter.info("准备 Wine 环境: \(game.type.displayName)", module: "LaunchOrchestrator")
                let managedEnvironment = try await wineRuntimeProvider.acquireGameEnvironment(
                    gameID: game.id, runtime: sourceRuntime
                )
                withExtendedLifetime(runtimeUse) {}
                runtimeUse = nil
                let runtime = managedEnvironment.runtime
                activeManagedRuntime = runtime
                let prefixLease = managedEnvironment.lease
                activePrefixLease = prefixLease
                activePrefixQuiescenceVerified = false
                // Older MiPlay versions can leave a transaction without
                // participating in the installation read/write lease.
                guard !FileManager.default.fileExists(atPath: resolvedURL.appendingPathComponent(SophonInstaller.transactionDirectoryName).path) else {
                    throw LaunchError.recoveryRequired(L10n.text("游戏存在未完成的下载事务，请先恢复更新"))
                }
                try await wineRuntimeProvider.confirmGamePrefixStopped(runtime: runtime, lease: prefixLease)
                activePrefixQuiescenceVerified = true
                try recoverGraphics(runtime: runtime, prefixURL: prefixLease.prefix.url)
                let graphicsBackend = graphicsSettings.backend
                let graphicsStore = GraphicsComponentStore(supportDirectory: supportDirectory)
                let graphicsComponent: GraphicsComponentStore.Component
                if configuration == .compatibility {
                    guard let bundledRoot = LaunchCompatibilityEnvironment.bundledAssetRootURL() else {
                        throw LaunchError.graphicsComponents(L10n.text("未找到内置 DXMT 组件"))
                    }
                    graphicsComponent = try await graphicsStore.ensureBundledDXMTAvailable(
                        bundledDirectory: bundledRoot.appendingPathComponent("dxmt", isDirectory: true)
                    )
                } else if graphicsBackend == .dxmt {
                    graphicsComponent = try await graphicsStore.prepareDXMT(
                        bundledDirectory: LaunchCompatibilityEnvironment.resolvedAssetSourceRootURL().appendingPathComponent("dxmt")
                    )
                } else {
                    guard let imported = try await graphicsStore.selected(backend: .gptk) else {
                        throw LaunchError.graphicsComponents(L10n.text("请先在“图形组件”页的 GPTK 分组导入组件"))
                    }
                    graphicsComponent = imported
                }
                try Task.checkCancellation()
                let wineBinary = try await wineRuntimeProvider.load(runtime: runtime).path
                let prefix = try await wineRuntimeProvider.prepareGamePrefix(
                    runtime: runtime,
                    lease: prefixLease
                ).path
                guard let executablePath = game.type.firstExistingExecutable(at: resolvedURL.path) else {
                    throw LaunchError.gameFiles(L10n.text("未找到游戏可执行文件"))
                }

                let environmentSettings = configuration.environmentSettings(from: await wineVersionManager.gameEnvironmentSettings())
                let launchProfile = LaunchCompatibilityEnvironment.profile(for: game.type)
                let wantsVendorExtensions = environmentSettings.dlssCompatibility || launchProfile.requiresVendorExtensions
                // Complete all registry work before draining the utility Wine
                // server. A later registry command would recreate it without
                // the game's synchronization mode and can break MSYNC startup.
                try await GameLaunchPreparation.prepareRegistryAndDrainPrefix(
                    gameType: game.type, wineBinary: wineBinary, prefix: prefix,
                    enableVendorExtensions: wantsVendorExtensions,
                    processManager: processManager
                ) { [wineRuntimeProvider] in
                    try await wineRuntimeProvider.shutdownGamePrefix(runtime: runtime, lease: prefixLease)
                }

                // Source: Docs/05-implementation/implementation-notes.md
                // -> Launch Compatibility Environment -> staged before spawn.
                // No Wine utility may run after this drain: only the game can
                // start the next server, after its renderer files are in place.
                let compatibilityAssets = LaunchCompatibilityEnvironment.bundledAssetRootURL()
                let wineProfile = WineCompatibilityCatalog.profile(for: runtime.identity)
                var wineArtifacts = wineProfile?.bundledArtifacts(in: compatibilityAssets) ?? [:]
                if game.type != .genshinImpact { wineArtifacts[.passwordFallback] = nil }
                let graphicsStaging = try GraphicsRuntimeDeployment.stage(
                    component: graphicsComponent, runtimeRootURL: runtime.rootURL,
                    prefixURL: URL(fileURLWithPath: prefix, isDirectory: true),
                    enableVendorExtensions: wantsVendorExtensions, wineRuntimeTag: runtime.identity,
                    wineArtifacts: wineArtifacts,
                    enableWineInputCompatibility: launchProfile.requiresDInputCompatibility,
                    enableNativeDualSense: launchProfile.supportsNativeDualSenseHaptics,
                    enableDualSenseDeviceLookup: game.type == .genshinImpact,
                    acquireNativeDualSenseBridge: {
                        nativeDualSenseSession = NativeDualSenseSession.acquire(in: supportDirectory)
                        return nativeDualSenseSession != nil
                    }
                )
                if !graphicsStaging.nativeDualSenseApplied {
                    releaseNativeDualSenseSession()
                }
                if LaunchCompatibilityEnvironment.requiresGameFileWriteLease(gameType: game.type, gameDirectory: resolvedURL) {
                    guard scopedAccess.resolvedLocation.scope == .readWrite, verifiedLease.access == .install else {
                        throw LaunchError.directoryAuthorization(L10n.text("游戏目录没有写入授权"))
                    }
                }
                var staging = LaunchCompatibilityEnvironment.stage(
                    gameType: game.type,
                    gameDirectory: URL(fileURLWithPath: resolvedURL.path, isDirectory: true),
                    prefixURL: URL(fileURLWithPath: prefix, isDirectory: true),
                    runtimeRootURL: runtime.rootURL,
                    enableVendorExtensions: false,
                    stageRenderer: false,
                    gameFileLease: verifiedLease
                )
                staging.stagedFileCount += graphicsStaging.stagedFileCount
                staging.vendorExtensionsReady = graphicsStaging.vendorExtensionsReady
                activeStagedGameFiles = staging.stagedGameFiles
                stagedGameLocation = activeStagedGameFiles.isEmpty ? nil : scopedAccess.resolvedLocation
                let missingLaunchAssets = LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: game.type, staging: staging)
                guard missingLaunchAssets.isEmpty else {
                    throw LaunchError.wineEnvironmentError(L10n.text("启动兼容组件缺失或安装失败: %@", String(describing: missingLaunchAssets.joined(separator: ", "))))
                }
                if launchProfile.requiresVendorExtensions, wantsVendorExtensions, !staging.vendorExtensionsReady {
                    throw LaunchError.graphicsComponents(L10n.text("所选图形后端缺少崩铁所需的 NV 扩展组件"))
                }
                let dualSenseReasonCode: String
                if !launchProfile.supportsNativeDualSenseHaptics {
                    dualSenseReasonCode = "nativeDualSenseDisabledByGameProfile"
                } else if graphicsStaging.nativeDualSenseApplied {
                    dualSenseReasonCode = "nativeDualSenseBridgeApplied"
                } else {
                    dualSenseReasonCode = "nativeDualSenseBridgeUnavailable"
                }
                await logWriter.record(.init(
                    level: staging.missingAssetNames.isEmpty ? .info : .warning,
                    module: "LaunchOrchestrator",
                    eventName: "launch.compatibility",
                    operationID: operationID,
                    gameID: game.id,
                    phase: "staged",
                    result: staging.missingAssetNames.isEmpty ? "completed" : "unavailable",
                    errorCategory: staging.missingAssetNames.isEmpty ? "none" : "resourceNotFound",
                    messageCode: "launch.compatibility_staged",
                    fields: [
                        "stagedFileCount": String(staging.stagedFileCount),
                        "missingAssetCount": String(staging.missingAssetNames.count),
                        // 资产来源（bundledRuntimeAssets = 随包资源；干净安装据此确认）
                        "sourceID": staging.assetSource,
                        "graphicsBackend": graphicsSettings.renderer.rawValue,
                        "runtimeVariant": graphicsSettings.runtimeVariant.rawValue,
                        "wineTag": runtime.tagName,
                        "directX12Requested": String(graphicsSettings.useDirectX12),
                        "directX12ArgumentApplied": String(launchProfile.directX12Argument(
                            renderer: graphicsSettings.renderer, requested: graphicsSettings.useDirectX12
                        ) != nil),
                        "graphicsComponent": graphicsComponent.id,
                        "graphicsVersion": graphicsComponent.displayName,
                        "wineAudioDriverApplied": String(graphicsStaging.wineAudioDriverApplied),
                        "wineWindowDriverApplied": String(graphicsStaging.wineWindowDriverApplied),
                        "wineWindowLoaderApplied": String(graphicsStaging.wineWindowLoaderApplied),
                        "wineExitModuleApplied": String(graphicsStaging.wineExitModuleApplied),
                        "wineExitCleanupBuiltIn": String(graphicsStaging.wineExitCleanupBuiltIn),
                        "wineInputModuleApplied": String(graphicsStaging.wineInputModuleApplied),
                        "winePasswordFallbackApplied": String(graphicsStaging.winePasswordFallbackApplied),
                        "nativeDualSenseApplied": String(graphicsStaging.nativeDualSenseApplied),
                        "dualSenseDeviceLookupApplied": String(graphicsStaging.dualSenseDeviceLookupApplied),
                        "reasonCode": dualSenseReasonCode,
                        "durationMs": elapsedMilliseconds()
                    ]
                ))

                if wantsVendorExtensions {
                    await logWriter.record(.init(
                        level: staging.vendorExtensionsReady ? .info : .warning,
                        module: "LaunchOrchestrator",
                        eventName: "launch.nvext",
                        operationID: operationID,
                        gameID: game.id,
                        phase: "prepared",
                        result: staging.vendorExtensionsReady ? "completed" : "unavailable",
                        messageCode: staging.vendorExtensionsReady ? "launch.nvext_prepared" : "launch.nvext_unavailable",
                        fields: ["reasonCode": staging.vendorExtensionsReady ? "assetsReady" : "unsupportedHostOrMissingAssets"]
                    ))
                }

                let invocation = LaunchCompatibilityEnvironment.launchInvocation(
                    gameType: game.type,
                    executablePath: executablePath,
                    prefixURL: URL(fileURLWithPath: prefix, isDirectory: true),
                    renderer: graphicsSettings.renderer,
                    useDirectX12: graphicsSettings.useDirectX12
                )
                let options = await performanceOptionManager.getOptionsForLaunch(gameId: game.id)
                let arguments = [invocation.program] + invocation.arguments + options.flatMap { $0.launchArguments ?? [] }
                var environment = [
                    "WINEPREFIX": prefix,
                    "WINEDLLOVERRIDES": "winemenubuilder.exe=d"
                ]
                if let nativeDualSenseSession {
                    environment["MIPLAY_DUALSENSE_DIR"] = nativeDualSenseSession.directory.path
                }
                let server = runtime.rootURL.appendingPathComponent("bin/wineserver")
                if FileManager.default.isExecutableFile(atPath: server.path) {
                    environment["MIPLAY_WAIT_WINESERVER"] = server.path
                    if runtime.gameID == game.id {
                        environment["MIPLAY_GAME_EXECUTABLE"] = executablePath
                    }
                }
                for (key, value) in LaunchCompatibilityEnvironment.additionalEnvironment(for: game.type) {
                    environment[key] = value
                }
                // 性能选项的固定环境变量与 `{value}` 模板（如 DXMT 的
                // `d3d11.metalSpatialUpscaleFactor`）统一在此展开。
                for (key, value) in PerformanceOption.launchEnvironment(for: options) {
                    if key == "DXMT_CONFIG", let compatibilityConfig = environment[key] {
                        environment[key] = compatibilityConfig + value
                    } else {
                        environment[key] = value
                    }
                }
                // 应用级游戏运行设置（通用设置页）：Metal HUD 等环境变量在此注入；
                // Retina / 左 Command 通过准备 prefix 时写注册表生效。
                for (key, value) in environmentSettings.environmentVariables {
                    environment[key] = value
                }
                var vendorSettings = environmentSettings
                if launchProfile.requiresVendorExtensions { vendorSettings.dlssCompatibility = true }
                for (key, value) in vendorSettings.vendorExtensionEnvironment(assetsReady: staging.vendorExtensionsReady) {
                    environment[key] = value
                }
                environment = ManagedWineLocale.environment(adding: environment)

                // Xcode 注入的 `MTL_*` / `METAL_*`（Metal API 校验、帧捕获等）
                // 会从准备的环境中剔除；NSWorkspace 还会叠加继承环境，由
                // GameLauncher 执行 Wine 前再次清理。此处仅记录准备工作，
                // 不把字典过滤误报成实际游戏已经离开 Metal 调试层。
                let developmentOnlyVariables = ProcessManager.developmentOnlyMetalVariables(
                    in: ProcessInfo.processInfo.environment
                )
                if !developmentOnlyVariables.isEmpty {
                    await logWriter.record(.init(
                        level: .info,
                        module: "LaunchOrchestrator",
                        eventName: "launch.environment",
                        operationID: operationID,
                        gameID: game.id,
                        phase: "prepared",
                        result: "completed",
                        messageCode: "launch.environment_sanitization_prepared",
                        fields: [
                            "reasonCode": "metalDebugVariablesExcludedFromPreparedEnvironment",
                            "itemCount": String(developmentOnlyVariables.count)
                        ]
                    ))
                }

                await logWriter.info("执行 Wine binary 启动游戏进程", module: "LaunchOrchestrator")
                let gameOutputLog: ApplicationLauncher.GameOutputLog? = if let context = GameLogContext.current {
                    ApplicationLauncher.GameOutputLog(context: context, logs: await fileSystemRepository.logDirectory())
                } else {
                    nil
                }
                let lsfgSettings = configuration.allowsLSFG(runtimeTag: runtime.identity, backend: graphicsBackend)
                    ? try await wineVersionManager.lsfgSettings(for: game.id) : LSFGSettings()
                try Task.checkCancellation()
                guard !isCancellationRequested() else { throw CancellationError() }
                let preparation = Task { [processManager] in
                    try await LSFGLaunchEnvironment.prepare(
                        settings: lsfgSettings, wine: URL(fileURLWithPath: wineBinary),
                        support: supportDirectory, session: operationID, processManager: processManager
                    )
                }
                lsfgPreparationTask = preparation
                let lsfgPlan: LSFGLaunchEnvironment.Plan?
                do {
                    lsfgPlan = try await withTaskCancellationHandler {
                        try await preparation.value
                    } onCancel: {
                        preparation.cancel()
                    }
                } catch {
                    lsfgPreparationTask = nil
                    if isCancellationRequested() { throw CancellationError() }
                    throw error
                }
                lsfgPreparationTask = nil
                guard !isCancellationRequested() else { throw LaunchError.cancelled }
                environment = GraphicsLaunchEnvironment.applying(
                    component: graphicsComponent, vendorExtensions: staging.vendorExtensionsReady,
                    useDLSSAdapterDescription: game.type == .zenlessZoneZero && graphicsSettings.useDirectX12,
                    runtime: wineProfile?.graphicsEnvironment == .componentDirectories
                        ? .componentDirectories(runtime.rootURL) : .crossOver,
                    to: LSFGLaunchEnvironment.removingInjection(from: environment)
                )
                let supportAssets = supportDirectory.appendingPathComponent("RuntimeAssets", isDirectory: true)
                let registration = GameAppRegistration.prepare(
                    gameType: game.type, executablePath: executablePath,
                    runtimeRootURL: runtime.rootURL, assetRootURL: supportAssets, profile: wineProfile,
                    driverApplied: graphicsStaging.wineWindowDriverApplied,
                    loaderApplied: graphicsStaging.wineWindowLoaderApplied
                )
                environment.merge(registration.environment) { _, value in value }
                let appBundle = registration.helper
                await logWriter.record(.init(
                    level: .info, module: "LaunchOrchestrator", eventName: "launch.game_app_registration",
                    operationID: operationID, gameID: game.id, wineTag: runtime.tagName, phase: "prepared",
                    result: registration.windowBundlePrepared ? "completed" : "unavailable",
                    messageCode: "launch.game_app_registration_prepared",
                    fields: ["wineWindowBundlePrepared": String(registration.windowBundlePrepared),
                             "wineWindowLoaderApplied": String(graphicsStaging.wineWindowLoaderApplied)]
                ))
                if graphicsStaging.wineWindowDriverApplied, wineProfile?.providesMemoryDiagnostics == true {
                    do {
                        let memory = try GameMemoryDiagnostics.prepare(
                            supportDirectory: supportDirectory, gameType: game.type,
                            sessionID: operationID, graphics: graphicsSettings
                        )
                        environment.merge(memory.environment) { _, value in value }
                        await logWriter.record(.init(
                            level: .info, module: "LaunchOrchestrator", eventName: "launch.memory_diagnostics",
                            operationID: operationID, gameID: game.id, phase: "prepared", result: "completed",
                            messageCode: "launch.memory_diagnostics_automatic_prepared",
                            fields: ["reasonCode": "guardedAutomaticRelief", "graphicsBackend": graphicsSettings.renderer.rawValue,
                                     "automaticReliefRequested": String(memory.automaticRelief)]
                        ))
                    } catch {
                        // Diagnostics never make an otherwise valid game launch fail.
                        await logWriter.record(.init(
                            level: .warning, module: "LaunchOrchestrator", eventName: "launch.memory_diagnostics",
                            operationID: operationID, gameID: game.id, phase: "prepared", result: "unavailable",
                            messageCode: "launch.memory_diagnostics_unavailable",
                            fields: ["reasonCode": "privateDiagnosticsDirectoryUnavailable"]
                        ))
                    }
                } else {
                    await logWriter.record(.init(
                        level: .info, module: "LaunchOrchestrator", eventName: "launch.memory_diagnostics",
                        operationID: operationID, gameID: game.id, phase: "prepared", result: "unavailable",
                        messageCode: "launch.memory_diagnostics_unavailable",
                        fields: ["reasonCode": wineProfile?.providesMemoryDiagnostics == true
                                 ? "wineWindowDriverUnavailable" : "noCompatibleMemoryDiagnostics"]
                    ))
                }
                if let lsfgPlan {
                    await logWriter.record(.init(
                        level: .info, module: "LaunchOrchestrator", eventName: "launch.lsfg",
                        operationID: operationID, gameID: game.id, phase: "preflight",
                        result: "prepared", messageCode: "launch.lsfg_prepared",
                        fields: ["component": lsfgPlan.component.identity,
                                 "multiplier": String(lsfgSettings.multiplier),
                                 "logPath": lsfgPlan.log.path,
                                 "status": "requested; actual presentation is recorded by LSFGM_METAL_STATS"]
                    ))
                }
                try Task.checkCancellation()
                guard !isCancellationRequested() else { throw CancellationError() }
                var applicationLaunch: (bundle: GameAppRegistration.LaunchAppBundle, pid: pid_t)?
                if var appBundle, await isManagedRuntimeLayout(runtime) {
                    let routedLog = gameOutputLog?.prepareForLaunch() == true
                    if routedLog, let gameOutputLog { appBundle.logURL = gameOutputLog.url }
                    // 与直接子进程路径共用同一个环境边界（剔除开发调试用的
                    // Metal 变量），再补上 GameLauncher 需要的三个路径。
                    var environmentOverrides = lsfgPlan?.applying(to: environment, entry: .universalLauncher) ?? environment
                    environmentOverrides["MIPLAY_LAUNCH_LOG"] = appBundle.logURL.path
                    environmentOverrides["MIPLAY_LAUNCH_STATUS"] = appBundle.statusURL.path
                    environmentOverrides["MIPLAY_LAUNCH_CWD"] = resolvedURL.path
                    let launchEnvironment = ProcessManager.childEnvironment(overrides: environmentOverrides)
                    do {
                        let applicationPid = try await applicationLauncher.launch(
                            bundleURL: appBundle.bundleURL,
                            arguments: [wineBinary] + arguments,
                            environment: launchEnvironment,
                            logURL: appBundle.logURL,
                            statusURL: appBundle.statusURL,
                            logIsPrepared: routedLog
                        )
                        applicationLaunch = (appBundle, applicationPid)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        guard !isCancellationRequested() else { throw CancellationError() }
                        // 具名应用启动不可用（仅影响进程命名）：回退到直接子进程路径。
                        await logWriter.warning(
                            "具名应用启动不可用，回退直接子进程启动: \(error.localizedDescription)",
                            module: "LaunchOrchestrator"
                        )
                    }
                }

                if let applicationLaunch {
                    // The LaunchServices agent supervises the game. Wine owns
                    // the window and its Dock entry.
                    let sessionID = UUID()
                    activeApplication = ActiveApplication(
                        sessionID: sessionID,
                        pid: applicationLaunch.pid,
                        logURL: applicationLaunch.bundle.logURL,
                        statusURL: applicationLaunch.bundle.statusURL
                    )
                    await logWriter.record(.init(
                        level: .info,
                        module: "LaunchOrchestrator",
                        eventName: "launch.process",
                        operationID: operationID,
                        gameID: game.id,
                        phase: "processCreated",
                        result: "started",
                        messageCode: "launch.process_created",
                        fields: ["launchMode": "applicationBundle", "durationMs": elapsedMilliseconds()]
                    ))
                    processID = sessionID
                    setCurrentProcess(sessionID)
                    activeSecurityScopes[sessionID] = scopedAccess
                    // LaunchServices 已确认应用在运行；若它在确认后立刻结束，
                    // 由退出事实路径（monitorProcess）提交，不在这里重复判定。
                } else {
                    // The direct ProcessManager fallback retains the same child
                    // lifetime boundary as the named LaunchServices bundle.
                    let helper = Bundle.main.resourceURL?.appendingPathComponent("GameLauncher")
                    let useHelper = environment["MIPLAY_WAIT_WINESERVER"] != nil && helper.map { FileManager.default.isExecutableFile(atPath: $0.path) } == true
                    var directEnvironment = lsfgPlan?.applying(
                        to: environment, entry: useHelper ? .universalLauncher : .directWine
                    ) ?? environment
                    let directLog = gameOutputLog?.prepareForLaunch() == true ? gameOutputLog : nil
                    if useHelper {
                        let status = ApplicationLauncher.DirectHelperStatus()
                        directHelperStatus = status
                        // An empty override also prevents reading or writing an inherited status path.
                        directEnvironment["MIPLAY_LAUNCH_STATUS"] = status.statusURL?.path ?? ""
                        if let directLog { directEnvironment["MIPLAY_LAUNCH_LOG"] = directLog.url.path }
                    }
                    let launchedProcessID = try await processManager.launch(
                        executablePath: useHelper ? helper!.path : wineBinary,
                        arguments: useHelper ? [wineBinary] + arguments : arguments,
                        environment: directEnvironment,
                        workingDirectory: resolvedURL.path,
                        captureOutput: true
                    )
                    await logWriter.record(.init(
                        level: .info,
                        module: "LaunchOrchestrator",
                        eventName: "launch.process",
                        operationID: operationID,
                        gameID: game.id,
                        phase: "processCreated",
                        result: "started",
                        messageCode: "launch.process_created"
                    ))
                    processID = launchedProcessID
                    setCurrentProcess(launchedProcessID)
                    activeDirectOutputLog = directLog
                    activeSecurityScopes[launchedProcessID] = scopedAccess
                    do {
                        try await processManager.waitUntilRunning(processID: launchedProcessID, timeout: 10)
                    } catch {
                        let captured: String
                        do {
                            captured = try await processManager.terminateAndWait(
                                processID: launchedProcessID,
                                force: true,
                                timeout: 5
                            ).output
                            sessionProcessExited = true
                            activeSecurityScopes.removeValue(forKey: launchedProcessID)?.stop()
                        } catch {
                            // Keep the scope retained while termination is unconfirmed.
                            throw LaunchError.recoveryRequired(error.localizedDescription)
                        }
                        if let processError = error as? ProcessManager.ProcessError,
                           case .exitWithError(let code, let signal, let output) = processError {
                            let capturedOutput = captured.isEmpty ? output : captured
                            let completeOutput = directLog?.finishDirectOutput(capturedOutput) ?? capturedOutput
                            if let exit = directHelperStatus?.exitResult(output: completeOutput) {
                                throw LaunchError.processExited(exitCode: exit.statusCode,
                                    signal: exit.terminatedBySignal ? exit.statusCode : nil, output: completeOutput)
                            }
                            throw LaunchError.processExited(exitCode: code, signal: signal, output: completeOutput)
                        }
                        _ = directLog?.finishDirectOutput(captured)
                        throw error
                    }
                }
            } catch {
                if let processID, activeSecurityScopes[processID] == nil { scopedAccess.stop() }
                if processID == nil {
                    do {
                        try await releasePrefixLease()
                    } catch {
                        throw LaunchError.recoveryRequired(
                            L10n.text("启动准备失败，且共享 prefix lease 释放未确认: %@", String(describing: error.localizedDescription))
                        )
                    }
                }
                throw error
            }

            guard let processID else {
                throw LaunchError.processLaunchFailed(L10n.text("启动进程标识缺失"))
            }

            if cancellationRequested {
                try await cleanup(processID: processID)
                return .failure(.cancelled)
            }

            do {
                try await gameRegistry.recordLaunchConfirmed(id: game.id, date: Date())
            } catch {
                let failure = LaunchError.persistenceFailed(error.localizedDescription)
                do { try await cleanup(processID: processID, failure: failure) }
                catch let cleanupError { return .failure(.recoveryRequired(cleanupError.localizedDescription)) }
                return .failure(failure)
            }

            await logWriter.info("已确认游戏进程正在运行: \(game.type.displayName)", module: "LaunchOrchestrator")
            await logWriter.record(.init(
                level: .info,
                module: "LaunchOrchestrator",
                eventName: "launch.process",
                operationID: operationID,
                gameID: game.id,
                phase: "healthConfirmed",
                result: "completed",
                messageCode: "launch.running_confirmed",
                fields: ["launchMode": "applicationBundle", "durationMs": elapsedMilliseconds()]
            ))
            processMonitorTask = (processID, Task { [weak self, directHelperStatus] in
                await self?.monitorProcess(processID: processID, game: game, directHelperStatus: directHelperStatus)
            })
            return .success(processId: processID)
        } catch is CancellationError {
            return await cancelAfterFailure()
        } catch let error as LaunchError {
            return await failLaunch(gameID: game.id, error: error)
        } catch let error as ProcessManager.ProcessError {
            switch error {
            case .timeout(let detail): return await failLaunch(gameID: game.id, error: .processTimeout(detail))
            case .exitWithError(let code, let signal, let output):
                return await failLaunch(
                    gameID: game.id,
                    error: .processExited(exitCode: code, signal: signal, output: output)
                )
            case .permissionDenied(let detail): return await failLaunch(gameID: game.id, error: .permissionDenied(detail))
            default: return await failLaunch(gameID: game.id, error: .processLaunchFailed(error.localizedDescription))
            }
        } catch let error as GameFileSystemRepository.FileError {
            switch error {
            case .bookmarkMissing, .bookmarkResolutionFailed, .securityScopeDenied:
                return await failLaunch(gameID: game.id, error: .directoryAuthorization(error.localizedDescription))
            default:
                return await failLaunch(gameID: game.id, error: .processLaunchFailed(error.localizedDescription))
            }
        } catch let error as WineRuntimeProvider.WineError {
            if case .cancelled = error { return await cancelAfterFailure() }
            return await failLaunch(gameID: game.id, error: .wineEnvironmentError(error.localizedDescription))
        } catch let error as GraphicsComponentStore.Failure {
            return await failLaunch(gameID: game.id, error: .graphicsComponents(error.localizedDescription))
        } catch let error as GraphicsRuntimeDeployment.Failure {
            return await failLaunch(gameID: game.id, error: .graphicsComponents(error.localizedDescription))
        } catch {
            return await failLaunch(gameID: game.id, error: .processLaunchFailed(error.localizedDescription))
        }
    }

    public func cancelLaunch() async {
        cancellationRequested = true
        winePreparationTask?.cancel()
        lsfgPreparationTask?.cancel()
        guard let processID = currentLaunchProcessID else { return }
        do {
            try await cleanup(processID: processID)
            await logWriter.record(.init(
                level: .warning,
                module: "LaunchOrchestrator",
                eventName: "launch.cancel",
                gameID: currentGameID,
                phase: "cleanup",
                result: "cancelled",
                errorCategory: "userCancelled",
                messageCode: "launch.cancelled",
                fields: ["cleanupVerified": "true"]
            ))
        } catch {
            await logWriter.error("启动取消清理未确认: \(error.localizedDescription)", module: "LaunchOrchestrator")
            await logWriter.record(.init(
                level: .error,
                module: "LaunchOrchestrator",
                eventName: "launch.cancel",
                phase: "cleanup",
                result: "recoveryRequired",
                errorCategory: "cancellationUnconfirmed",
                messageCode: "launch.cancel_cleanup_failed",
                fields: ["cleanupVerified": "false"]
            ))
        }
    }

    func hasActiveSession() -> Bool {
        currentGameID != nil || currentLaunchProcessID != nil || activePrefixLease != nil
            || !activeStagedGameFiles.isEmpty || processRecoveryInProgress
    }

    private func isCancellationRequested() -> Bool { cancellationRequested }

    private func recoverGraphics(runtime: ManagedWineRuntime, prefixURL: URL) throws {
        try GraphicsRuntimeDeployment.recoverPending(runtimeRootURL: runtime.rootURL, prefixURL: prefixURL)
    }

    private func setCurrentProcess(_ processID: UUID) { currentLaunchProcessID = processID }

    /// 会话收尾：清空进程/游戏守卫与"进程已退出"事实。四处正常收尾路径共用，
    /// 保证三者始终一起重置。
    private func endLaunchSession() {
        Task { [wineVersionManager] in await wineVersionManager.pruneInactiveRuntimes() }
        currentLaunchProcessID = nil
        currentGameID = nil
        activeDirectOutputLog = nil
        installationLease = nil
        sessionProcessExited = false
        activeLaunchOperationID = nil
        launchRegistration = nil
        enteredLaunching = false
        preparationRecoveryRecordID = nil
    }

    /// Only launch approved managed layouts through the registered application.
    private func isManagedRuntimeLayout(_ runtime: ManagedWineRuntime) async -> Bool {
        // load(runtime:) has already verified this generation's managed paths
        // and manifest. Its game identity must match this lifecycle actor.
        if let owner = runtime.gameID { return owner == gameID }
        guard let distribution = WineRuntimeDescriptor.approved(tag: runtime.identity), distribution.variant.isSelectable else {
            return false
        }
        let support = await fileSystemRepository.appSupportDirectory()
        let expectedRoot = distribution.sourceRoot(support: support)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        return runtime.rootURL.resolvingSymlinksInPath().standardizedFileURL == expectedRoot
    }

    // MARK: - Lifecycle helpers

    private func cleanup(processID: UUID, failure: LaunchError? = nil) async throws {
        guard currentLaunchProcessID == processID else { return }
        let monitor = processMonitorTask.flatMap { $0.sessionID == processID ? $0.task : nil }
        do {
            if let application = activeApplication, application.sessionID == processID {
                try await applicationLauncher.terminate(pid: application.pid, force: true, timeout: .seconds(8))
                if monitor == nil { activeApplication = nil }
            } else {
                let result = try await processManager.terminateAndWait(processID: processID, force: true, timeout: 8)
                if monitor == nil { _ = activeDirectOutputLog?.finishDirectOutput(result.output) }
            }
        } catch ProcessManager.ProcessError.processNotRunning {
            // The termination handler already finalized the process; this is clean.
        } catch {
            throw LaunchError.recoveryRequired(error.localizedDescription)
        }
        // Once monitoring has started it owns the exit commit and prefix release.
        // Actor reentrancy otherwise lets cancellation and monitorProcess release
        // the same lease while either awaits wineserver shutdown.
        if let monitor {
            await monitor.value
            guard currentLaunchProcessID != processID else {
                throw LaunchError.recoveryRequired(L10n.text("进程已结束，但退出状态或共享 prefix 清理尚未提交"))
            }
            if processMonitorTask?.sessionID == processID { processMonitorTask = nil }
            return
        }
        sessionProcessExited = true
        do {
            try await restoreAbortedLaunch(failure: failure)
        } catch {
            await recordPreparationRecoveryIfNeeded(detail: error.localizedDescription, failure: failure)
            throw LaunchError.recoveryRequired(error.localizedDescription)
        }
    }

    private func restoreStagedGameFiles() async throws {
        guard !activeStagedGameFiles.isEmpty else { return }
        guard currentLaunchProcessID == nil || sessionProcessExited else {
            throw LaunchError.recoveryRequired(L10n.text("请退出游戏后再修复文件"))
        }
        guard let location = stagedGameLocation, let lease = installationLease else {
            throw LaunchError.permissionDenied(L10n.text("游戏目录授权尚未确认"))
        }
        guard let game = await gameRegistry.getGame(by: gameID) else {
            throw LaunchError.recoveryRequired(L10n.text("游戏不存在"))
        }
        let files = activeStagedGameFiles
        let unresolved = try await Task.detached { [fileSystemRepository] in
            try await fileSystemRepository.withSecurityScopedAccess(location) { root, resolved in
                guard resolved.scope == .readWrite, lease.access == .install, lease.matches(root) else {
                    throw LaunchError.permissionDenied(L10n.text("游戏目录授权尚未确认"))
                }
                _ = try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(
                    gameType: game.type, gameDirectory: root
                )
                if game.type == .honkaiStarRail {
                    return LaunchCompatibilityEnvironment.pendingGameFileRestorations(
                        gameType: game.type, gameDirectory: root
                    )
                }
                // Unverified legacy .bak files belong to the regular integrity
                // and repair flow. A current MiPlay staging operation must
                // always leave its official file back in place.
                return try files.filter { file in
                    guard file.backupURL.pathExtension != "bak" else { return false }
                    if try LaunchFileStamp.read(at: file.originalURL) == nil { return true }
                    return try LaunchFileStamp.read(at: file.backupURL) != nil
                }
            }
        }.value
        activeStagedGameFiles = unresolved
        guard unresolved.isEmpty else {
            throw LaunchError.recoveryRequired(L10n.text("游戏文件校验失败：%@", unresolved[0].originalURL.path))
        }
        stagedGameLocation = nil
    }

    private func releasePrefixLease() async throws {
        if !activeStagedGameFiles.isEmpty, Task.isCancelled {
            // Finishing the owned Wine session is required before restoring
            // the staged files. A cancelled launch must not cancel the shutdown waiter.
            try await Task.detached { [self] in
                try await releasePrefixLease()
            }.value
            return
        }
        guard let lease = activePrefixLease else {
            releaseNativeDualSenseSession()
            activeManagedRuntime = nil
            activePrefixQuiescenceVerified = false
            return
        }
        do {
            if let runtime = activeManagedRuntime, activePrefixQuiescenceVerified {
                try await wineRuntimeProvider.shutdownGamePrefix(
                    runtime: runtime,
                    lease: lease
                )
                try recoverGraphics(runtime: runtime, prefixURL: lease.prefix.url)
            }
            try await wineRuntimeProvider.releaseGamePrefixLease(lease)
            releaseNativeDualSenseSession()
            activePrefixLease = nil
            activeManagedRuntime = nil
            activePrefixQuiescenceVerified = false
        } catch {
            throw LaunchError.recoveryRequired(L10n.text("当前游戏 prefix lease 释放失败: %@", String(describing: error.localizedDescription)))
        }
    }

    private func releaseNativeDualSenseSession() {
        nativeDualSenseSession?.release()
        nativeDualSenseSession = nil
    }

    private func cancelAfterFailure() async -> LaunchResult {
        do {
            if let processID = currentLaunchProcessID { try await cleanup(processID: processID) }
            else { try await restoreAbortedLaunch() }
            return .failure(.cancelled)
        } catch {
            await recordPreparationRecoveryIfNeeded(detail: error.localizedDescription)
            return .failure(.recoveryRequired(error.localizedDescription))
        }
    }

    private func restoreAbortedLaunch(failure: LaunchError? = nil) async throws {
        try await releasePrefixLease()

        try await restoreStagedGameFiles()
        if let launchRegistration {
            try await gameRegistry.finishAbortedLaunch(
                startingFrom: launchRegistration, enteredLaunching: enteredLaunching,
                detail: failure?.localizedDescription, recoveryKind: failure?.recoveryKind
            )
        }
        if let currentLaunchProcessID { activeSecurityScopes.removeValue(forKey: currentLaunchProcessID)?.stop() }
        endLaunchSession()
    }

    private func recordPreparationRecoveryIfNeeded(detail: String, failure: LaunchError? = nil) async {
        guard currentLaunchProcessID == nil || sessionProcessExited,
              enteredLaunching || activePrefixLease != nil || !activeStagedGameFiles.isEmpty,
              let operationID = activeLaunchOperationID else { return }
        // Registry also retains an in-memory recovery fact when the durable
        // write fails. Keep its stable ID so that fact remains retryable.
        preparationRecoveryRecordID = "launch-preparation-\(operationID.uuidString)"
        do {
            let record = try await gameRegistry.recordLaunchPreparationRecovery(
                gameID: gameID, operationID: operationID, detail: detail, environmentScope: "perGame",
                startingFrom: enteredLaunching ? launchRegistration : nil,
                gameProcessStarted: currentLaunchProcessID != nil,
                failureDetail: failure?.localizedDescription, recoveryKind: failure?.recoveryKind
            )
            preparationRecoveryRecordID = record.id
        } catch {
            await logWriter.error("启动准备恢复事实无法保存: \(error.localizedDescription)", module: "LaunchOrchestrator")
        }
    }

    private func failLaunch(gameID: String, error: LaunchError) async -> LaunchResult {
        // An unconfirmed cleanup must keep the launching state as a guard
        // against a second side effect. The process/scope facts remain owned
        // by this orchestrator until a later recovery operation can confirm
        // termination.
        if case .recoveryRequired = error {
            await recordPreparationRecoveryIfNeeded(detail: error.localizedDescription)
            await logWriter.error("启动恢复未确认: \(error.localizedDescription)", module: "LaunchOrchestrator")
            return .failure(error)
        }

        do {
            try await restoreAbortedLaunch(failure: error)
        } catch let cleanupError {
            await recordPreparationRecoveryIfNeeded(detail: cleanupError.localizedDescription, failure: error)
            await logWriter.error(
                "启动失败后的清理或状态回滚未确认: \(cleanupError.localizedDescription)",
                module: "LaunchOrchestrator"
            )
            return .failure(.recoveryRequired(cleanupError.localizedDescription))
        }
        await logWriter.error("启动失败: \(error.localizedDescription)", module: "LaunchOrchestrator")
        await logWriter.record(.init(
            level: .error,
            module: "LaunchOrchestrator",
            eventName: "launch.terminal",
            gameID: gameID,
            phase: "terminal",
            result: "failed",
            errorCategory: "processStartFailed",
            messageCode: "launch.failed"
        ))
        return .failure(error)
    }

    private func monitorProcess(processID: UUID, game: Game, directHelperStatus: ApplicationLauncher.DirectHelperStatus?) async {
        do {
            let statusCode: Int32
            let terminatedBySignal: Bool
            let output: String
            if let application = activeApplication, application.sessionID == processID {
                let exit = await applicationLauncher.waitForExit(
                    pid: application.pid,
                    logURL: application.logURL,
                    statusURL: application.statusURL
                )
                statusCode = exit.statusCode
                terminatedBySignal = exit.terminatedBySignal
                output = exit.output
                activeApplication = nil
            } else {
                let result = try await processManager.waitForTermination(processID: processID)
                // A helper's own termination status can contain a shell-style
                // 128 + signal or belong to the helper itself. Prefer the
                // protocol evidence, leaving the game status unknown if absent.
                let exit = directHelperStatus?.exitResult(output: result.output)
                statusCode = exit?.statusCode ?? result.statusCode
                terminatedBySignal = exit?.terminatedBySignal ?? result.terminatedBySignal
                output = activeDirectOutputLog?.finishDirectOutput(result.output) ?? result.output
            }
            // 退出等待已经返回：本会话的进程退出事实成立。后续的 wineserver 清理
            // 或状态提交失败都属于"进程已退出、清理未完成"，恢复入口据此允许重试。
            sessionProcessExited = true
            let original = launchRegistration
            let reportFailure = !isCancellationRequested()
            let exit = reportFailure
                ? GameExitDiagnostic.runningExit(statusCode: statusCode, terminatedBySignal: terminatedBySignal)
                : .stopped
            do {
                try await gameRegistry.commitProcessExit(
                    gameID: game.id,
                    processID: processID,
                    statusCode: statusCode,
                    terminatedBySignal: terminatedBySignal,
                    output: output,
                    reportFailure: reportFailure,
                    startingFrom: original
                )
                // Standard sessions release their bookmark as soon as the
                // exit is committed. Game file restoration retains it through cleanup.
                if activeStagedGameFiles.isEmpty {
                    activeSecurityScopes.removeValue(forKey: processID)?.stop()
                }
                try await releasePrefixLease()

                try await restoreStagedGameFiles()
                activeSecurityScopes.removeValue(forKey: processID)?.stop()
                if currentLaunchProcessID == processID {
                    endLaunchSession()
                }
                let report: (level: LogWriter.LogLevel, result: String, category: String, message: String) = switch exit {
                case .normal: (.info, "completed", "none", "launch.exit_committed")
                case .stopped: (.info, "completed", "none", "launch.exit_stopped")
                case .statusUnavailable: (.warning, "unavailable", "unknown", "launch.exit_status_unavailable")
                case .failed: (.warning, "failed", "processExitedAbnormally", "launch.exit_abnormal")
                }
                await logWriter.record(.init(
                    level: report.level,
                    module: "LaunchOrchestrator",
                    eventName: "launch.exit",
                    operationID: processID,
                    gameID: game.id,
                    phase: "exitCommitted",
                    result: report.result,
                    errorCategory: report.category,
                    messageCode: report.message,
                    fields: [terminatedBySignal ? "signal" : "exitCode": String(statusCode)]
                ))
            } catch {
                let detail = L10n.text("进程已退出，但游戏状态提交失败: %@", String(describing: error.localizedDescription))
                do {
                    _ = try await gameRegistry.recordProcessExitRecovery(
                        gameID: game.id,
                        processID: processID,
                        statusCode: statusCode,
                        terminatedBySignal: terminatedBySignal,
                        detail: detail,
                        environmentScope: "perGame",
                        startingFrom: original,
                        failureDetail: exit == .failed
                            ? GameExitDiagnostic.summary(statusCode: statusCode, terminatedBySignal: terminatedBySignal, output: output)
                            : nil
                    )
                } catch {
                    await logWriter.error("进程退出恢复事实无法保存: \(error.localizedDescription)", module: "LaunchOrchestrator")
                }
                // Keep the lifecycle guard and scoped bookmark until an
                // explicit recovery command commits the target state.
                await logWriter.error(detail, module: "LaunchOrchestrator")
                await logWriter.record(.init(
                    level: .error,
                    module: "LaunchOrchestrator",
                    eventName: "launch.exit",
                    operationID: processID,
                    gameID: game.id,
                    phase: "exitCommit",
                    result: "recoveryRequired",
                    errorCategory: "writeFailed",
                    messageCode: "launch.exit_commit_failed",
                    fields: ["exitCode": String(statusCode)]
                ))
                return
            }
        } catch {
            await logWriter.error("游戏退出事实无法确认: \(error.localizedDescription)", module: "LaunchOrchestrator")
        }
    }

    /// Restores the stopped prefix's graphics, then commits its exit fact.
    /// A restarted launcher observes old Wine without terminating that session.
    func retryProcessExitRecovery(recordID: String, legacyShared: Bool) async throws {
        // 恢复入口的前置条件（2026-10-10 修复）：
        // - 没有启动会话在途：允许（应用重启后的自动恢复走这条路）；
        // - 有会话在途、但该会话的进程退出事实已确认：允许——这正是
        //   "进程已退出、共享 prefix 清理失败"的现场，必须在本次会话内可重试；
        // - 有会话在途且进程状态未知（游戏可能仍在运行）：拒绝，避免误杀。
        guard !processRecoveryInProgress,
              currentGameID == nil || (currentLaunchProcessID != nil && sessionProcessExited)
                  || (currentLaunchProcessID == nil && preparationRecoveryRecordID == recordID),
              LaunchOrchestrator.canRetryProcessExitRecovery(
            hasActiveSession: currentLaunchProcessID != nil,
            sessionProcessExited: sessionProcessExited
        ) else {
            throw LaunchError.recoveryRequired(L10n.text("启动进行中，暂缓执行状态恢复"))
        }
        processRecoveryInProgress = true
        defer { processRecoveryInProgress = false }
        let pending = await gameRegistry.pendingRecoveryRecords()
        guard let record = pending.first(where: {
            $0.id == recordID && $0.gameID == gameID
                && ($0.kind == "processExit" || $0.kind == "restartReconciliation")
                && LaunchOrchestrator.isLegacySharedRecovery($0) == legacyShared
        }) else {
            throw LaunchError.recoveryRequired(L10n.text("退出恢复事实不存在或尚不可读取"))
        }
        try await prepareGameFileRecovery()
        // 顺序：先释放共享 prefix（幂等，已释放时内部直接返回），再提交退出事实。
        // 反过来的话，"提交成功但清理失败"会消费掉待恢复记录，使下一次重试无从入口。
        if activePrefixLease != nil {
            if !activePrefixQuiescenceVerified,
               let lease = activePrefixLease, let runtime = activeManagedRuntime {
                // A preparation failed while observing a prior session. Wait
                // again and release the observation lease without sending -k.
                try await wineRuntimeProvider.confirmGamePrefixStopped(runtime: runtime, lease: lease)
                try recoverGraphics(runtime: runtime, prefixURL: lease.prefix.url)
                try await wineRuntimeProvider.releaseGamePrefixLease(lease)
                releaseNativeDualSenseSession()
                activePrefixLease = nil
                activeManagedRuntime = nil
            } else {
                try await releasePrefixLease()
            }
        } else if legacyShared {
            guard let runtime = await wineVersionManager.validatedRuntime() else {
                throw LaunchError.recoveryRequired(L10n.text("无法验证现有 Wine 环境，保留游戏会话恢复记录"))
            }
            let lease = try await wineVersionManager.acquireSharedPrefixLease()
            do {
                try await wineRuntimeProvider.confirmSharedPrefixStopped(runtime: runtime, lease: lease)
                try recoverGraphics(runtime: runtime, prefixURL: lease.prefix.url)
                try await wineRuntimeProvider.releaseSharedPrefixLease(lease)
            } catch {
                // This lease is observation-only. Calling the orchestrator's
                // normal release helper here would kill an unowned old game.
                try? await wineRuntimeProvider.releaseSharedPrefixLease(lease)
                throw LaunchError.recoveryRequired(L10n.text("现有游戏会话尚未恢复：%@", String(describing: error.localizedDescription)))
            }
        } else {
            let snapshots = try await wineRuntimeProvider.gameEnvironmentSnapshots(gameID: gameID)
            if snapshots.isEmpty, record.phase != "preparationCleanup" || record.payload["gameProcessStarted"] != "false" {
                throw LaunchError.recoveryRequired(L10n.text("当前游戏 Wine 环境缺失，无法确认旧会话已结束，请保留恢复记录"))
            }
            // The selected UI variant cannot hide a previous experimental
            // session. Inspect both namespaces before restoring game files.
            for snapshot in snapshots {
                guard let variant = WineRuntimeDescriptor.approved(tag: snapshot.runtime.identity)?.variant,
                      let environment = try await wineRuntimeProvider.acquireExistingGameEnvironment(gameID: gameID, variant: variant) else {
                    throw LaunchError.recoveryRequired(L10n.text("无法验证现有 Wine 环境，保留游戏会话恢复记录"))
                }
                do {
                    try await wineRuntimeProvider.confirmGamePrefixStopped(runtime: environment.runtime, lease: environment.lease)
                    try recoverGraphics(runtime: environment.runtime, prefixURL: environment.lease.prefix.url)
                    try await wineRuntimeProvider.releaseGamePrefixLease(environment.lease)
                } catch {
                    try? await wineRuntimeProvider.releaseGamePrefixLease(environment.lease)
                    throw LaunchError.recoveryRequired(L10n.text("当前游戏会话尚未恢复：%@", String(describing: error.localizedDescription)))
                }
            }
        }

        try await restoreStagedGameFiles()
        try await gameRegistry.retryProcessExitRecovery(recordID: recordID)
        if let processID = currentLaunchProcessID {
            activeSecurityScopes.removeValue(forKey: processID)?.stop()
        }
        activeApplication = nil
        endLaunchSession()
    }

    /// A restarted launcher reconstructs restoration from the installation.
    private func prepareGameFileRecovery() async throws {
        guard let game = await gameRegistry.getGame(by: gameID) else { return }
        guard let location = game.location else { return }
        let access = try fileSystemRepository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        let pendingFiles = LaunchCompatibilityEnvironment.pendingGameFileRestorations(
            gameType: game.type, gameDirectory: access.url
        )
        guard !pendingFiles.isEmpty else { return }
        guard access.resolvedLocation.scope == .readWrite,
              let lease = try installationLease ?? GameInstallationLease.acquireIfAvailable(at: access.url, access: .install),
              lease.access == .install, lease.matches(access.url) else {
            throw LaunchError.recoveryRequired(L10n.text("安装目录正在使用，退出使用该目录的游戏后重试"))
        }
        installationLease = lease
        if activeStagedGameFiles.isEmpty {
            activeStagedGameFiles = pendingFiles
            stagedGameLocation = access.resolvedLocation
        }
    }

}
