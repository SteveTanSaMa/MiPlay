//
//  GameLaunchSession.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import Foundation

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

    /// 一次通过 LaunchServices 启动的具名游戏应用（Dock/强制退出以游戏自身名字注册）。
    private struct ActiveApplication: Sendable {
        let sessionID: UUID
        let pid: pid_t
        let logURL: URL
        let statusURL: URL
    }

    private var currentLaunchProcessID: UUID?
    private var currentGameID: String?
    /// 本次启动会话的进程退出事实是否已确认（`monitorProcess` 的退出等待返回后置位）。
    /// 用于区分"游戏可能仍在运行"与"进程已退出、只剩共享 prefix 清理"两种情况，
    /// 决定恢复入口能否在本次会话内重试（见 `canRetryProcessExitRecovery`）。
    private var sessionProcessExited = false
    private var cancellationRequested = false
    private var activeSecurityScopes: [UUID: SecurityScopedAccess] = [:]
    private var activePrefixLease: SharedWinePrefixLease?
    private var activeManagedRuntime: ManagedWineRuntime?
    /// A lease released by a crashed launcher does not prove its Wine child
    /// stopped. Until this observation succeeds, cleanup must never send -k.
    private var activePrefixQuiescenceVerified = false
    private var processRecoveryInProgress = false
    private var activeStagedGameFiles: [LaunchCompatibilityEnvironment.StagedGameFile] = []
    private var activeApplication: ActiveApplication?
    private var processMonitorTask: (sessionID: UUID, task: Task<Void, Never>)?
    private var lsfgPreparationTask: Task<LSFGLaunchEnvironment.Plan?, Error>?
    private var activeLaunchOperationID: UUID?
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

    public func launch(game: Game) async -> LaunchResult {
        guard game.id == gameID else { return .failure(.processLaunchFailed("游戏会话标识不一致")) }
        guard !processRecoveryInProgress else {
            return .failure(.recoveryRequired("现有游戏会话正在恢复，请稍后再启动"))
        }
        guard activePrefixLease == nil || currentLaunchProcessID != nil else {
            return .failure(.recoveryRequired("当前游戏的启动准备尚未清理，请先恢复会话"))
        }
        guard currentLaunchProcessID == nil, currentGameID == nil else {
            return .failure(.gameAlreadyRunning(game.type.displayName))
        }
        currentGameID = game.id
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
            if currentLaunchProcessID == nil, activePrefixLease == nil, preparationRecoveryRecordID == nil {
                currentGameID = nil
            }
        }

        // A previous MiPlay process can exit while its Wine child survives.
        // Its kernel lease is then released, but the shared renderer must not
        // be recovered or replaced for another game until that session is clear.
        let pendingRecoveries = await gameRegistry.pendingRecoveryRecords()
        if let recovery = pendingRecoveries.first(where: { LaunchOrchestrator.recoveryBlocksLaunch($0, gameID: game.id) }) {
            return .failure(.recoveryRequired("请先恢复现有游戏会话，再启动游戏：\(recovery.detail)"))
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
            messageCode: "launch.started"
        ))

        let validation = await preLaunchValidator.validate(game: game)
        guard validation.isPassed else {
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
        if cancellationRequested { return .failure(.cancelled) }

        guard let location = game.location, location.bookmarkData != nil else {
            return await failLaunch(
                gameID: game.id,
                error: .permissionDenied("没有有效 security-scoped bookmark")
            )
        }

        do {
            try await gameRegistry.transitionGame(id: game.id, to: .launching, environmentScope: "perGame")
        } catch {
            return .failure(.persistenceFailed(error.localizedDescription))
        }

        do {
            let scopedAccess = try fileSystemRepository.acquireSecurityScopedAccess(location)
            var processID: UUID?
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
                try Task.checkCancellation()
                guard !isCancellationRequested() else { throw LaunchError.cancelled }

                await logWriter.info("准备 Wine 环境: \(game.type.displayName)", module: "LaunchOrchestrator")
                guard let sourceRuntime = await wineVersionManager.validatedRuntime(for: game.id) else {
                    throw LaunchError.wineEnvironmentError("没有已验证的 Wine runtime")
                }
                let managedEnvironment = try await wineRuntimeProvider.acquireGameEnvironment(gameID: game.id, runtime: sourceRuntime)
                let runtime = managedEnvironment.runtime
                activeManagedRuntime = runtime
                let prefixLease = managedEnvironment.lease
                activePrefixLease = prefixLease
                activePrefixQuiescenceVerified = false
                try await wineRuntimeProvider.confirmGamePrefixStopped(runtime: runtime, lease: prefixLease)
                activePrefixQuiescenceVerified = true
                try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime.rootURL, prefixURL: prefixLease.prefix.url)
                let supportDirectory = await fileSystemRepository.appSupportDirectory()
                let graphicsBackend = try await wineVersionManager.graphicsBackend(for: game.id)
                let graphicsStore = GraphicsComponentStore(supportDirectory: supportDirectory)
                let graphicsComponent: GraphicsComponentStore.Component
                if graphicsBackend == .dxmt {
                    graphicsComponent = try await graphicsStore.prepareDXMT(
                        bundledDirectory: LaunchCompatibilityEnvironment.resolvedAssetSourceRootURL().appendingPathComponent("dxmt")
                    )
                } else {
                    guard let imported = try await graphicsStore.selected(backend: .gptk) else {
                        throw LaunchError.wineEnvironmentError("请先在通用设置的“GPTK”分组中导入组件")
                    }
                    graphicsComponent = imported
                }
                try Task.checkCancellation()
                let wineBinary = try await wineRuntimeProvider.load(runtime: runtime).path
                let prefix = try await wineRuntimeProvider.prepareGamePrefix(
                    runtime: runtime,
                    lease: prefixLease
                ).path
                // Registry preparation can leave Wine helpers running after
                // wineboot returns. Drain this owned prefix before replacing
                // renderer files that those helpers may still load or update.
                try await wineRuntimeProvider.shutdownGamePrefix(runtime: runtime, lease: prefixLease)

                guard let executablePath = game.type.firstExistingExecutable(at: resolvedURL.path) else {
                    throw LaunchError.processLaunchFailed("未找到游戏可执行文件")
                }

                // Source: Docs/05-implementation/implementation-notes.md
                // -> Launch Compatibility Environment -> staged before spawn.
                let environmentSettings = await wineVersionManager.gameEnvironmentSettings()
                let launchProfile = LaunchCompatibilityEnvironment.profile(for: game.type)
                let wantsVendorExtensions = environmentSettings.dlssCompatibility || launchProfile.requiresVendorExtensions
                let wineAudioDriver = LaunchCompatibilityEnvironment.bundledAssetRootURL()?
                    .appendingPathComponent("wine-audio/\(runtime.identity)/winecoreaudio.so")
                let graphicsStaging = try GraphicsRuntimeDeployment.stage(
                    component: graphicsComponent, runtimeRootURL: runtime.rootURL,
                    prefixURL: URL(fileURLWithPath: prefix, isDirectory: true),
                    enableVendorExtensions: wantsVendorExtensions, wineAudioDriverURL: wineAudioDriver
                )
                var staging = LaunchCompatibilityEnvironment.stage(
                    gameType: game.type,
                    gameDirectory: URL(fileURLWithPath: resolvedURL.path, isDirectory: true),
                    prefixURL: URL(fileURLWithPath: prefix, isDirectory: true),
                    runtimeRootURL: runtime.rootURL,
                    enableVendorExtensions: false,
                    stageRenderer: false
                )
                staging.stagedFileCount += graphicsStaging.stagedFileCount
                staging.vendorExtensionsReady = graphicsStaging.vendorExtensionsReady
                activeStagedGameFiles = staging.stagedGameFiles
                let missingLaunchAssets = LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: game.type, staging: staging)
                guard missingLaunchAssets.isEmpty else {
                    throw LaunchError.wineEnvironmentError("启动兼容组件缺失或安装失败: \(missingLaunchAssets.joined(separator: ", "))")
                }
                if launchProfile.requiresVendorExtensions, wantsVendorExtensions, !staging.vendorExtensionsReady {
                    throw LaunchError.wineEnvironmentError("所选图形后端缺少崩铁所需的 NV 扩展组件")
                }
                if launchProfile.cleansWebviewRegistry {
                    try await GameLaunchPreparation.fixWebview(gameType: game.type, wineBinary: wineBinary, prefix: prefix, processManager: processManager)
                }
                if launchProfile.usesStarRailVendorRegistry, staging.vendorExtensionsReady {
                    try await GameLaunchPreparation.prepareStarRailVendorRegistry(wineBinary: wineBinary, prefix: prefix, processManager: processManager)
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
                        "graphicsBackend": graphicsBackend.rawValue,
                        "graphicsComponent": graphicsComponent.id,
                        "graphicsVersion": graphicsComponent.displayName,
                        "wineAudioDriverApplied": String(graphicsStaging.wineAudioDriverApplied),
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
                    prefixURL: URL(fileURLWithPath: prefix, isDirectory: true)
                )
                let options = await performanceOptionManager.getOptionsForLaunch(gameId: game.id)
                let arguments = [invocation.program] + invocation.arguments + options.flatMap { $0.launchArguments ?? [] }
                var environment = [
                    "WINEPREFIX": prefix,
                    "WINEDLLOVERRIDES": "winemenubuilder.exe=d"
                ]
                let server = runtime.rootURL.appendingPathComponent("bin/wineserver")
                if FileManager.default.isExecutableFile(atPath: server.path) {
                    environment["MIPLAY_WAIT_WINESERVER"] = server.path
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
                // Keep the saved LSFG preference; only DXMT currently has a
                // validated frame-generation launch contract.
                let lsfgSettings = graphicsBackend == .dxmt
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
                    to: LSFGLaunchEnvironment.removingInjection(from: environment)
                )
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
                let appBundle = LaunchCompatibilityEnvironment.prepareAppBundle(
                    gameType: game.type,
                    assetRootURL: supportDirectory.appendingPathComponent("RuntimeAssets", isDirectory: true)
                )
                // This short compatibility window must begin after shader
                // compilation/preflight, immediately before spawning the game.
                if launchProfile.usesStarRailNetworkWindow {
                    try await GameLaunchPreparation.beginStarRailNetworkWindow(processManager: processManager)
                    try Task.checkCancellation()
                }
                var applicationLaunch: (bundle: LaunchCompatibilityEnvironment.LaunchAppBundle, pid: pid_t)?
                if let appBundle, await isManagedRuntimeLayout(runtime) {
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
                            statusURL: appBundle.statusURL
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
                    // 具名 bundle + LaunchServices：游戏在 Dock / 强制退出中以
                    // 自身名字注册，而不是归入 MiPlay 名下。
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
                    let directEnvironment = lsfgPlan?.applying(
                        to: environment, entry: useHelper ? .universalLauncher : .directWine
                    ) ?? environment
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
                    activeSecurityScopes[launchedProcessID] = scopedAccess
                    do {
                        try await processManager.waitUntilRunning(processID: launchedProcessID, timeout: 10)
                    } catch {
                        do {
                            _ = try await processManager.terminateAndWait(
                                processID: launchedProcessID,
                                force: true,
                                timeout: 5
                            )
                            activeSecurityScopes.removeValue(forKey: launchedProcessID)?.stop()
                        } catch {
                            // Keep the scope retained while termination is unconfirmed.
                            throw LaunchError.recoveryRequired(error.localizedDescription)
                        }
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
                            "启动准备失败，且共享 prefix lease 释放未确认: \(error.localizedDescription)"
                        )
                    }
                }
                throw error
            }

            guard let processID else {
                throw LaunchError.processLaunchFailed("启动进程标识缺失")
            }

            if cancellationRequested {
                try await cleanup(processID: processID, gameID: game.id)
                return .failure(.cancelled)
            }

            do {
                try await gameRegistry.recordLaunchConfirmed(id: game.id, date: Date())
            } catch {
                do { try await cleanup(processID: processID, gameID: game.id) }
                catch let cleanupError { return .failure(.recoveryRequired(cleanupError.localizedDescription)) }
                return .failure(.persistenceFailed(error.localizedDescription))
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
            processMonitorTask = (processID, Task { [weak self] in
                await self?.monitorProcess(processID: processID, game: game)
            })
            return .success(processId: processID)
        } catch is CancellationError {
            return await cancelAfterFailure(gameID: game.id)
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
            return await failLaunch(gameID: game.id, error: .permissionDenied(error.localizedDescription))
        } catch {
            return await failLaunch(gameID: game.id, error: .processLaunchFailed(error.localizedDescription))
        }
    }

    public func cancelLaunch() async {
        cancellationRequested = true
        lsfgPreparationTask?.cancel()
        guard let processID = currentLaunchProcessID else { return }
        do {
            try await cleanup(processID: processID, gameID: currentGameID)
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
        currentGameID != nil || currentLaunchProcessID != nil || activePrefixLease != nil || processRecoveryInProgress
    }

    private func isCancellationRequested() -> Bool { cancellationRequested }

    private func setCurrentProcess(_ processID: UUID) { currentLaunchProcessID = processID }

    /// 会话收尾：清空进程/游戏守卫与"进程已退出"事实。四处正常收尾路径共用，
    /// 保证三者始终一起重置。
    private func endLaunchSession() {
        currentLaunchProcessID = nil
        currentGameID = nil
        sessionProcessExited = false
        activeLaunchOperationID = nil
        preparationRecoveryRecordID = nil
    }

    /// 只对 MiPlay 托管目录下的固定 runtime 启用 LaunchServices 启动；
    /// 其他布局保持直接子进程路径。
    private func isManagedRuntimeLayout(_ runtime: ManagedWineRuntime) async -> Bool {
        // load(runtime:) has already verified this generation's managed paths
        // and manifest. Its game identity must match this lifecycle actor.
        if let owner = runtime.gameID { return owner == gameID }
        let versionsDirectory = await wineVersionManager.wineVersionsDirectory()
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let expectedRoot = versionsDirectory
            .appendingPathComponent(WineVersionManager.fixedRuntimeTag, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        return runtime.rootURL.resolvingSymlinksInPath().standardizedFileURL == expectedRoot
    }

    // MARK: - Lifecycle helpers

    private func cleanup(processID: UUID, gameID: String?) async throws {
        let monitor = processMonitorTask.flatMap { $0.sessionID == processID ? $0.task : nil }
        do {
            if let application = activeApplication, application.sessionID == processID {
                try await applicationLauncher.terminate(pid: application.pid, force: true, timeout: .seconds(8))
                if monitor == nil { activeApplication = nil }
            } else {
                _ = try await processManager.terminateAndWait(processID: processID, force: true, timeout: 8)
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
                throw LaunchError.recoveryRequired("进程已结束，但退出状态或共享 prefix 清理尚未提交")
            }
            if processMonitorTask?.sessionID == processID { processMonitorTask = nil }
            return
        }
        if let gameID {
            guard let currentGame = await gameRegistry.getGame(by: gameID) else {
                throw LaunchError.persistenceFailed("游戏不存在，无法提交清理状态")
            }
            if currentGame.state == .launching || currentGame.state == .running {
                do { try await gameRegistry.transitionGame(id: gameID, to: .installed) }
                catch { throw LaunchError.persistenceFailed(error.localizedDescription) }
            }
        }
        // The process exit and business-state commit are complete. Only now
        // release the scope, shared prefix lease and launch guard.
        activeSecurityScopes.removeValue(forKey: processID)?.stop()
        try await releasePrefixLease()
        restoreStagedGameFiles()
        endLaunchSession()
    }

    private func restoreStagedGameFiles() {
        LaunchCompatibilityEnvironment.restore(activeStagedGameFiles)
        activeStagedGameFiles = []
    }

    private func releasePrefixLease() async throws {
        guard let lease = activePrefixLease else {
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
                try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime.rootURL, prefixURL: lease.prefix.url)
            }
            try await wineRuntimeProvider.releaseGamePrefixLease(lease)
            activePrefixLease = nil
            activeManagedRuntime = nil
            activePrefixQuiescenceVerified = false
        } catch {
            throw LaunchError.recoveryRequired("当前游戏 prefix lease 释放失败: \(error.localizedDescription)")
        }
    }

    private func cancelAfterFailure(gameID: String) async -> LaunchResult {
        if currentLaunchProcessID == nil || sessionProcessExited {
            restoreStagedGameFiles()
        }
        do {
            if let processID = currentLaunchProcessID { try await cleanup(processID: processID, gameID: gameID) }
            else { try await releasePrefixLease() }
            currentGameID = nil
            return .failure(.cancelled)
        } catch {
            await recordPreparationRecoveryIfNeeded(detail: error.localizedDescription)
            return .failure(.recoveryRequired(error.localizedDescription))
        }
    }

    private func recordPreparationRecoveryIfNeeded(detail: String) async {
        guard currentLaunchProcessID == nil, activePrefixLease != nil,
              let operationID = activeLaunchOperationID else { return }
        // Registry also retains an in-memory recovery fact when the durable
        // write fails. Keep its stable ID so that fact remains retryable.
        preparationRecoveryRecordID = "launch-preparation-\(operationID.uuidString)"
        do {
            let record = try await gameRegistry.recordLaunchPreparationRecovery(
                gameID: gameID, operationID: operationID, detail: detail, environmentScope: "perGame"
            )
            preparationRecoveryRecordID = record.id
        } catch {
            await logWriter.error("启动准备恢复事实无法保存: \(error.localizedDescription)", module: "LaunchOrchestrator")
        }
    }

    private func failLaunch(gameID: String, error: LaunchError) async -> LaunchResult {
        if currentLaunchProcessID == nil || sessionProcessExited {
            restoreStagedGameFiles()
        }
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
            try await releasePrefixLease()
        } catch {
            await recordPreparationRecoveryIfNeeded(detail: error.localizedDescription)
            await logWriter.error(
                "启动失败后的共享 prefix lease 释放未确认: \(error.localizedDescription)",
                module: "LaunchOrchestrator"
            )
            return .failure(.recoveryRequired(error.localizedDescription))
        }
        endLaunchSession()
        do {
            if let state = (await gameRegistry.getGame(by: gameID))?.state,
               state == .launching || state == .installed {
                try await gameRegistry.transitionGame(id: gameID, to: .launchFailed)
            }
        } catch {
            await logWriter.error("启动失败事实无法保存: \(error.localizedDescription)", module: "LaunchOrchestrator")
            return .failure(.recoveryRequired(error.localizedDescription))
        }
        do {
            try await gameRegistry.recordLaunchFailure(
                id: gameID,
                detail: error.localizedDescription
            )
        } catch {
            await logWriter.error(
                "启动诊断无法持久化: \(error.localizedDescription)",
                module: "LaunchOrchestrator"
            )
            return .failure(.recoveryRequired(
                "启动失败已确认，但诊断写入未确认: \(error.localizedDescription)"
            ))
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

    private func monitorProcess(processID: UUID, game: Game) async {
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
                statusCode = result.statusCode
                terminatedBySignal = result.terminatedBySignal
                output = result.output
            }
            // 退出等待已经返回：本会话的进程退出事实成立。后续的 wineserver 清理
            // 或状态提交失败都属于"进程已退出、清理未完成"，恢复入口据此允许重试。
            sessionProcessExited = true
            // The game process is gone; restore the files staged aside for
            // this launch regardless of how the exit fact is committed.
            restoreStagedGameFiles()
            do {
                try await gameRegistry.commitProcessExit(
                    gameID: game.id,
                    processID: processID,
                    statusCode: statusCode,
                    terminatedBySignal: terminatedBySignal,
                    output: output
                )
                // The business exit fact is committed. Release the scope and
                // lifecycle guard before any diagnostic await so observers
                // never see Installed with an outstanding bookmark lease.
                activeSecurityScopes.removeValue(forKey: processID)?.stop()
                try await releasePrefixLease()
                if currentLaunchProcessID == processID {
                    endLaunchSession()
                }
                await logWriter.record(.init(
                    level: statusCode == 0 && !terminatedBySignal ? .info : .warning,
                    module: "LaunchOrchestrator",
                    eventName: "launch.exit",
                    operationID: processID,
                    gameID: game.id,
                    phase: "exitCommitted",
                    result: statusCode == 0 && !terminatedBySignal ? "completed" : "failed",
                    errorCategory: statusCode == 0 && !terminatedBySignal ? "none" : "processExitedAbnormally",
                    messageCode: statusCode == 0 && !terminatedBySignal ? "launch.exit_committed" : "launch.exit_abnormal",
                    fields: ["exitCode": String(statusCode), "signal": terminatedBySignal ? "1" : "0"]
                ))
            } catch {
                let detail = "进程已退出，但游戏状态提交失败: \(error.localizedDescription)"
                do {
                    _ = try await gameRegistry.recordProcessExitRecovery(
                        gameID: game.id,
                        processID: processID,
                        statusCode: statusCode,
                        terminatedBySignal: terminatedBySignal,
                        detail: detail,
                        environmentScope: "perGame"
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
            if statusCode == 0, !terminatedBySignal {
                await logWriter.info("游戏进程正常退出: \(game.type.displayName)", module: "LaunchOrchestrator")
            } else {
                await logWriter.error("游戏进程异常退出: \(game.type.displayName)", module: "LaunchOrchestrator")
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
            throw LaunchError.recoveryRequired("启动进行中，暂缓执行状态恢复")
        }
        processRecoveryInProgress = true
        defer { processRecoveryInProgress = false }
        let pending = await gameRegistry.pendingRecoveryRecords()
        guard let record = pending.first(where: {
            $0.id == recordID && $0.gameID == gameID
                && ($0.kind == "processExit" || $0.kind == "restartReconciliation")
                && LaunchOrchestrator.isLegacySharedRecovery($0) == legacyShared
        }) else {
            throw LaunchError.recoveryRequired("退出恢复事实不存在或尚不可读取")
        }
        // 顺序：先释放共享 prefix（幂等，已释放时内部直接返回），再提交退出事实。
        // 反过来的话，"提交成功但清理失败"会消费掉待恢复记录，使下一次重试无从入口。
        if activePrefixLease != nil {
            if !activePrefixQuiescenceVerified,
               let lease = activePrefixLease, let runtime = activeManagedRuntime {
                // A preparation failed while observing a prior session. Wait
                // again and release the observation lease without sending -k.
                try await wineRuntimeProvider.confirmGamePrefixStopped(runtime: runtime, lease: lease)
                try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime.rootURL, prefixURL: lease.prefix.url)
                try await wineRuntimeProvider.releaseGamePrefixLease(lease)
                activePrefixLease = nil
                activeManagedRuntime = nil
            } else {
                try await releasePrefixLease()
            }
        } else if legacyShared {
            guard let runtime = await wineVersionManager.validatedRuntime() else {
                throw LaunchError.recoveryRequired("无法验证现有 Wine 环境，保留游戏会话恢复记录")
            }
            let lease = try await wineVersionManager.acquireSharedPrefixLease()
            do {
                try await wineRuntimeProvider.confirmSharedPrefixStopped(runtime: runtime, lease: lease)
                try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime.rootURL, prefixURL: lease.prefix.url)
                try await wineRuntimeProvider.releaseSharedPrefixLease(lease)
            } catch {
                // This lease is observation-only. Calling the orchestrator's
                // normal release helper here would kill an unowned old game.
                try? await wineRuntimeProvider.releaseSharedPrefixLease(lease)
                throw LaunchError.recoveryRequired("现有游戏会话尚未恢复：\(error.localizedDescription)")
            }
        } else if let environment = try await wineRuntimeProvider.acquireExistingGameEnvironment(gameID: gameID) {
            // Recovery must inspect the generation left by this game. Never
            // clone or migrate it to the latest source runtime while its old
            // Wine process could still be alive.
            do {
                try await wineRuntimeProvider.confirmGamePrefixStopped(runtime: environment.runtime, lease: environment.lease)
                try GraphicsRuntimeDeployment.recover(runtimeRootURL: environment.runtime.rootURL, prefixURL: environment.lease.prefix.url)
                try await wineRuntimeProvider.releaseGamePrefixLease(environment.lease)
            } catch {
                // This is observation-only. No -k is sent to a surviving child
                // that the current application instance does not own.
                try? await wineRuntimeProvider.releaseGamePrefixLease(environment.lease)
                throw LaunchError.recoveryRequired("当前游戏会话尚未恢复：\(error.localizedDescription)")
            }
        } else if record.phase != "preparationCleanup" || record.payload["gameProcessStarted"] != "false" {
            // A deleted environment does not prove a previously launched
            // process stopped. Only an explicit no-process preparation fact
            // permits resolving a recovery without an environment to inspect.
            throw LaunchError.recoveryRequired("当前游戏 Wine 环境缺失，无法确认旧会话已结束，请保留恢复记录")
        }
        try await gameRegistry.retryProcessExitRecovery(recordID: recordID)
        if let processID = currentLaunchProcessID {
            activeSecurityScopes.removeValue(forKey: processID)?.stop()
        }
        activeApplication = nil
        endLaunchSession()
    }

}
