//
//  LibraryViewModel.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import SwiftUI

// Source: Architecture Design → ViewModel Layer → LibraryViewModel
// Review Issue: P1-007 — TaskScheduler 集成到启动/安装流程

/// 主界面视图模型。管理游戏列表、选中游戏、主按钮状态。
@MainActor
@Observable
public final class LibraryViewModel {
    let toastCenter = ToastCenter()

    // MARK: - Published State
    /// 所有游戏列表
    private(set) var games: [Game] = []
    /// Stable presentation order, independent of library and background order.
    private(set) var gameRailOrder: [GameType] = GameType.allCases
    /// 当前选中游戏的 ID（nil 表示库为空，由 UI 层处理占位选中）
    private(set) var selectedGameId: String?
    /// 是否正在加载
    internal var isLoading = true
    /// 错误信息
    private(set) var errorMessage: String?
    /// Each game owns its launch progress; switching selection never transfers
    /// a running launch or cancellation target to another game's panel.
    private var launchProgressByGame: [String: LaunchProgress] = [:]
    private var launchTaskIDsByGame: [String: ScheduledTaskID] = [:]
    private var launchAttempts: [String: ScheduledTask] = [:]
    private var integrityTasks: [String: ScheduledTask] = [:]
    private var directoryReauthorizations: Set<String> = []
    public var launchProgress: LaunchProgress? {
        selectedGameId.flatMap { launchProgressByGame[$0] }
    }
    /// 游戏库是否已初始化
    private(set) var isInitialized = false
    @ObservationIgnored private var startupInitialization: Task<Void, Never>?
    @ObservationIgnored private var needsFirstHomeIcons = false
    @ObservationIgnored private var firstRunMediaGameID: String?
    @ObservationIgnored private var firstRunMediaTaskID: ScheduledTaskID?
    @ObservationIgnored private var receivedFirstRunMediaTick = false
    private(set) var firstRunMediaState: FirstRunMediaState = .waiting
    private(set) var startupLogLines: [StartupLogLine] = []
    @ObservationIgnored private var startupTaskSteps: [UUID: StartupLogStep] = [:]
    @ObservationIgnored private var startupBackgroundPath: String?
    enum StartupLogStep: String {
        case launcher, settings, library, backgroundCache, wine, background, version, predownload
    }
    /// 启动准备阶段（恢复本地状态，准备 Wine，再进入主界面）。
    private(set) var startupPhase: StartupPhase = .preparingWine
    /// 开屏上的准备说明。
    private(set) var startupDetail: String?
    /// 启动准备进度（0…1；nil 表示不确定进度）。
    private(set) var startupProgress: Double?
    private(set) var startupOperationState: OperationProgressPresentation.State = .working
    private(set) var startupWineTransfer: TaskDownloadProgress?
    private(set) var startupWinePhase: String?
    private(set) var isRetryingStartup = false
    private var startupWineTaskID: ScheduledTaskID?
    /// 启动准备失败原因，非 nil 时开屏提供重试。
    private var startupFailureMessage: (() -> String)?
    var startupFailure: String? { startupFailureMessage?() }
    public var activeTaskId: ScheduledTaskID? {
        selectedGameId.flatMap { launchTaskIDsByGame[$0] }
    }
    private(set) var recoveryRecords: [RecoveryRecord] = []
    private(set) var recoveryRequired: String?
    private var pendingRecoveryByGame: [String: [RecoveryRecord]] = [:]
    private var recoveryRetriesInProgress: Set<String> = []
    private(set) var gameDownloadTasks: [String: ScheduledTask] = [:]
    // The task stream and progress stream arrive independently. Keep byte counts
    // tied to their originating task and phase when a new snapshot is displayed.
    private(set) var gameDownloadProgress: [String: TaskProgress] = [:]
    private var predownloadOffers: [String: PredownloadOffer] = [:]
    private var completedPredownloads: [ScheduledTaskID: ScheduledTask] = [:]
    private struct PredownloadSource: Hashable {
        let gameID: String
        let region: GameClientRegion
        let version: String
        let bookmark: Data

        init?(_ game: Game) {
            let region = game.clientRegion == .unknown
                ? GameDownloadPresentation.contentRegion(for: game) ?? .unknown
                : game.clientRegion
            guard game.state != .notInstalled,
                  game.type.contentCapabilities(for: region == .unknown ? .cn : region).sophonPredownload,
                  let version = game.version ?? game.lastMetadata?.localEvidence.gameVersion, !version.isEmpty,
                  let bookmark = game.location?.bookmarkData, !bookmark.isEmpty else { return nil }
            self.gameID = game.id
            self.region = region
            self.version = version
            self.bookmark = bookmark
        }
    }

    private struct PredownloadOffer {
        let source: PredownloadSource
        let version: String?
    }

    private struct PredownloadAnnouncement: Hashable {
        let region: GameClientRegion
        let version: String
    }

    var gamePredownloadVersions: [String: String] {
        var versions: [String: String] = [:]
        for game in games {
            versions[game.id] = availablePredownloadVersion(for: game)
        }
        return versions
    }

    var unstartedPredownloadVersions: [String: String] {
        gamePredownloadVersions.filter { canStartPredownload(for: $0.key) }
    }

    private var gameDownloadSubmissions: Set<String> = []
    private var downloadPauseRequests: Set<ScheduledTaskID> = []
    @ObservationIgnored private var announcedPredownloads: Set<ScheduledTaskID> = []
    @ObservationIgnored private var announcedPredownloadOffers: [String: Set<PredownloadAnnouncement>] = [:]
    @ObservationIgnored private var predownloadChecks: Set<PredownloadSource> = []

    /// 主界面官方游戏方图缓存路径（`GameIcons/<GameType>.icns`）。
    /// 侧栏（`GameSelectionRailView`）与打包的游戏 `.app` 共用同一份缓存。
    private(set) var gameIconURLs: [GameType: URL] = [:]

    // MARK: - Computed Properties

    /// 当前选中游戏
    public var selectedGame: Game? {
        guard let id = selectedGameId else { return nil }
        return games.first { $0.id == id }
    }

    /// 主按钮状态
    public var primaryButtonState: PrimaryButtonState {
        primaryButtonState(placeholder: nil)
    }

    func primaryButtonState(placeholder: GameType?) -> PrimaryButtonState {
        if isPreparingStartup {
            return .disabled(L10n.text("正在准备…"))
        }
        let game = selectedGame
        guard let gameID = game?.id ?? placeholder?.rawValue else { return .disabled(L10n.text("请选择游戏")) }
        if directoryReauthorizations.contains(gameID) { return .disabled(L10n.text("正在处理…")) }
        if launchProgress != nil {
            switch launchAttempts[gameID]?.phaseDescription {
            case "正在校验或修复文件", "正在修复游戏文件": return .inProgress(L10n.text("恢复中"))
            default: return .inProgress(L10n.text("启动中…"))
            }
        }
        if GameDownloadPresentation.isActive(integrityTasks[gameID]) {
            return .disabled(L10n.text("正在校验或修复文件"))
        }

        let task = gameDownloadTasks[gameID]
        let hasContentTask = GameDownloadPresentation.isActive(task)
        if task?.isClientConversion == true {
            if hasContentTask { return .disabled(L10n.text("正在转换游戏客户端")) }
            if game?.state == .gameUpdating { return .disabled(L10n.text("请在游戏设置中继续客户端转换")) }
        }
        if let task, task.type == .gameInstall, hasContentTask {
            return .disabled(task.state == .pending ? L10n.text("等待执行") : L10n.text(task.phaseDescription))
        }
        if (game == nil || game?.state == .notInstalled), gameDownloadSubmissions.contains(gameID) {
            return .disabled(L10n.text("正在准备…"))
        }
        if let record = selectedRecoveryRecord {
            if recoveryRetriesInProgress.contains(record.id) {
                return .inProgress(L10n.text("恢复中"))
            }
            if record.kind == "bookmarkRefresh", game?.state == .gameUpdating {
                return hasContentTask || gameDownloadSubmissions.contains(gameID)
                    ? .disabled(L10n.text("更新中…"))
                    : .enabled(label: L10n.text("继续更新"), action: .recoverGame)
            }
            if record.kind == "bookmarkRefresh" {
                return .enabled(label: L10n.text("重新授权目录…"), action: .reauthorizeDirectory)
            }
            if record.kind == "processExit" || record.kind == "restartReconciliation" {
                return .enabled(label: L10n.text("重试恢复"), action: .retryRecovery)
            }
            return .disabled(L10n.text("需要恢复"))
        }
        if let game, [.notInstalled, .installed, .updateAvailable, .launchFailed].contains(game.state) {
            switch game.lastLaunchRecoveryKind {
            case .directoryAuthorization: return .enabled(label: L10n.text("重新授权目录…"), action: .reauthorizeDirectory)
            case .pendingUpdate: return .enabled(label: L10n.text("定位游戏"), action: .reauthorizeDirectory)
            default: break
            }
        }
        switch game?.state {
        case .notInstalled, nil:
            if let task, task.type == .gameInstall, task.state == .cancelled || task.state == .failed {
                if canResumeGameDownload(for: gameID) {
                    return .enabled(label: GameDownloadPresentation.resumeButtonLabel(for: task), action: .resumeDownload)
                }
                return .enabled(label: L10n.text("选择安装目录"), action: .chooseInstallationDirectory)
            }
            return .enabled(label: L10n.text("定位游戏"), action: .locate)
        case .installed, .updateAvailable, .launchFailed:
            if let game, !LaunchCompatibilityEnvironment.profile(for: game.type).canLaunch {
                return .disabled(L10n.text("启动支持准备中"))
            }
            return .enabled(label: L10n.text("启动游戏"), action: .launch)
        case .gameUpdating:
            if hasContentTask || gameDownloadSubmissions.contains(gameID) {
                return .disabled(L10n.text("更新中…"))
            }
            return .enabled(label: L10n.text("继续更新"), action: .recoverGame)
        case .launching:
            return .inProgress(L10n.text("启动中…"))
        case .running:
            return .disabled(L10n.text("正在运行"))
        }
    }

    internal var backgroundMedia: [GameType: BackgroundMedia] {
        guard let service = backgroundMediaService else { return [:] }
        var media: [GameType: BackgroundMedia] = [:]
        for type in GameType.allCases {
            let gameID = type.rawValue
            if case .ready(let path, let isVideo) = service.presentedMediaStates[gameID] {
                media[type] = BackgroundMedia(
                    imagePath: isVideo ? service.getBackgroundStillImagePath(for: gameID) ?? path : path,
                    videoPath: isVideo && service.getBackgroundMode(for: gameID) == .dynamic ? path : nil,
                    themePath: service.getThemeImagePath(for: gameID)
                )
            }
        }
        return media
    }

    // MARK: - Dependencies

    private let gameRegistry: GameRegistry
    private let launchOrchestrator: LaunchOrchestrator
    private let backgroundMediaService: BackgroundMediaService?
    private let persistenceStore: PersistenceStore
    private let taskScheduler: TaskScheduler
    private let logWriter: LogWriter
    /// Wine 基础安装与迁移种子的决策者。启动准备的 Wine 阶段由它驱动；
    /// nil（测试或未接线）时跳过 Wine 准备。
    private let wineVersionManager: WineVersionManager?
    /// 官方游戏图标获取（best-effort）。nil（测试或未接线）时跳过图标补齐，
    /// 仍会读取本地已有缓存。
    private let gameIconProvider: GameIconProvider?
    private let predownloadLookup: (@Sendable (GameType, GameClientRegion, String?) async throws -> String?)?
    private var taskObservation: Task<Void, Never>?
    private var progressObservation: Task<Void, Never>?
    private var registryObservation: Task<Void, Never>?
    private var lastTaskEventSequence: UInt64 = 0
    private var lastRegistryEventSequence: UInt64 = 0
    private var selectionGeneration: UInt64 = 0
    private var selectionMediaTask: Task<Void, Never>?
    private var selectionPersistenceTask: Task<Void, Never>?
    private var gameRailOrderRevision = UUID()
    private var backgroundMediaTaskIDs: [String: ScheduledTaskID] = [:]
    private var versionCheckTaskIDs: [String: ScheduledTaskID] = [:]
    /// Use a monotonic clock so repeated activation events or wall-clock
    /// changes do not generate a burst of official API requests.
    internal static let foregroundUpdateRefreshInterval: Duration = .seconds(300)
    private(set) var lastAutomaticVersionRefresh: ContinuousClock.Instant?
    @ObservationIgnored private var lastAutomaticPredownloadRefresh: ContinuousClock.Instant?
    private var versionCheckSubmissions: Set<String> = []
    private var postInstallDiscoveryTaskIDs: Set<ScheduledTaskID> = []
    /// 已自动尝试过恢复的记录（每个记录每会话只自动重试一次，失败则保留手动入口）。
    private var autoRecoveryAttemptedRecordIDs: Set<String> = []

    public init(
        gameRegistry: GameRegistry,
        launchOrchestrator: LaunchOrchestrator,
        backgroundMediaService: BackgroundMediaService? = nil,
        persistenceStore: PersistenceStore,
        taskScheduler: TaskScheduler,
        logWriter: LogWriter,
        wineVersionManager: WineVersionManager? = nil,
        gameIconProvider: GameIconProvider? = nil,
        predownloadLookup: (@Sendable (GameType, String?) async throws -> String?)? = nil,
        regionalPredownloadLookup: (@Sendable (GameType, GameClientRegion, String?) async throws -> String?)? = nil
    ) {
        self.gameRegistry = gameRegistry
        self.launchOrchestrator = launchOrchestrator
        self.backgroundMediaService = backgroundMediaService
        self.persistenceStore = persistenceStore
        self.taskScheduler = taskScheduler
        self.logWriter = logWriter
        self.wineVersionManager = wineVersionManager
        self.gameIconProvider = gameIconProvider
        if let regionalPredownloadLookup {
            self.predownloadLookup = regionalPredownloadLookup
        } else if let predownloadLookup {
            self.predownloadLookup = { game, _, sourceVersion in try await predownloadLookup(game, sourceVersion) }
        } else {
            self.predownloadLookup = nil
        }
    }

    // MARK: - Startup preparation

    /// 主操作的就绪状态由 Wine 决定。
    public enum StartupPhase: Sendable, Equatable {
        case preparingWine
        case ready
    }

    // MARK: - Initialization

    /// 初始化视图模型并恢复本地背景。远程素材刷新无需等待。
    public func initialize(forFirstLaunch: Bool = false) async {
        guard !isInitialized else { return }
        if let startupInitialization {
            await startupInitialization.value
            return
        }
        // Closing one window must not cancel the preparation shared by the app.
        let initialization = Task { await initializeLibrary(forFirstLaunch: forFirstLaunch) }
        startupInitialization = initialization
        await initialization.value
        startupInitialization = nil
    }

    private func initializeLibrary(forFirstLaunch: Bool) async {
        isLoading = true
        startupPhase = .preparingWine
        startupDetail = "Restoring the game library and tasks"
        startupProgress = nil
        startupOperationState = .working

        // A recovery error must not be replaced with a default user setting.
        reportStartup(.settings, .running, "Reading startup settings")
        do {
            try await loadLibraryPreferences()
            reportStartup(.settings, .succeeded, "Startup settings loaded")
        } catch is CancellationError {
            isLoading = false
            return
        } catch {
            reportStartup(.settings, .failed, "Could not read startup settings")
            selectedGameId = nil
            errorMessage = error.localizedDescription
        }
        let startupGame = selectedGameId.flatMap(GameType.init(rawValue:)) ?? .genshinImpact
        let startupGameID = startupGame.rawValue
        if !forFirstLaunch, let mediaService = backgroundMediaService {
            reportStartup(.backgroundCache, .running, "Checking the local background cache")
            await mediaService.loadSettings()
            await mediaService.restoreCachedMedia(preferredGameID: selectedGameId)
            startupBackgroundPath = presentedBackgroundPath(for: startupGameID)
            reportStartup(.backgroundCache, .succeeded,
                          startupBackgroundPath == nil ? "No cached background found" : "Cached background restored")
        }

        reportStartup(.library, .running, "Restoring the game library")
        await gameRegistry.initialize(detectLegacyClientRegions: true)
        await taskScheduler.initialize()
        await startRegistryObservation()
        await startTaskObservation()
        await refreshGames()
        await restoreGameDownloadProjections()
        let libraryState = await gameRegistry.currentSnapshot().state
        if libraryState == .loaded {
            reportStartup(.library, .succeeded, "Game library restored")
        } else {
            reportStartup(.library, .failed, "Could not restore the game library")
        }
        startupDetail = "Checking the Wine environment"
        // Wine readiness is independent of version checks and media task
        // submission. Do not put their persistence/network work in its way.
        async let wineReady = prepareWineEnvironment()
        let refreshTime = ContinuousClock.now
        lastAutomaticVersionRefresh = refreshTime
        lastAutomaticPredownloadRefresh = refreshTime
        await scheduleAutomaticVersionChecks(startupGameID: startupGameID)
        for game in games where game.location?.bookmarkData != nil && game.state != .notInstalled {
            Task { await refreshPredownloadAvailability(for: game.type, reportAtStartup: game.id == startupGameID) }
        }
        if forFirstLaunch {
            needsFirstHomeIcons = true
            let gameID = selectedGame?.type.rawValue ?? startupGameID
            firstRunMediaGameID = gameID
            if backgroundMediaService == nil {
                firstRunMediaState = .ready
            } else {
                firstRunMediaState = .working(.init(title: L10n.text("正在加载背景素材")))
                Task { await prepareFirstRunMedia(for: gameID, retry: false) }
            }
        } else {
            startGameIconRefresh()
            if let mediaService = backgroundMediaService {
                let message = mediaService.getBackgroundMode(for: startupGameID) == .custom
                    ? "Loading the custom background" : "Checking for background updates"
                reportStartup(.background, .background, message)
                Task { [weak self] in await self?.scheduleBackgroundMediaRefresh(startupGameID: startupGameID) }
            }
        }
        guard await wineReady else {
            reportStartup(.wine, .failed, "Wine environment setup failed")
            // Wine 失败时在开屏提供重试，素材任务继续填充缓存供重试复用。
            isLoading = false
            isInitialized = true
            return
        }

        if wineVersionManager != nil {
            reportStartup(.wine, .succeeded, "Wine environment ready")
        }
        startupPhase = .ready
        startupDetail = nil
        startupProgress = nil
        isLoading = false
        isInitialized = true

        // 确保选中在有效游戏上
        if let sid = selectedGameId, !games.contains(where: { $0.id == sid }), GameType(rawValue: sid) == nil {
            selectedGameId = games.first?.id
        }
    }

    /// 重试 Wine 环境准备。
    public func retryStartupPreparation() async {
        guard startupFailureDetail != nil else { return }
        isRetryingStartup = true
        defer { isRetryingStartup = false }
        startupFailureMessage = nil
        startupPhase = .preparingWine
        startupDetail = "Retrying Wine setup"
        startupWinePhase = nil
        startupProgress = nil
        startupOperationState = .working

        guard await prepareWineEnvironment() else {
            reportStartup(.wine, .failed, "Wine environment setup failed")
            return
        }

        reportStartup(.wine, .succeeded, "Wine environment ready")
        startupFailureMessage = nil
        startupPhase = .ready
        startupDetail = nil
        startupProgress = nil
    }

    // MARK: - 启动准备阶段

    /// 阶段 1：确保基础 Wine 与迁移种子就绪；游戏独立环境首次启动时创建。
    /// 已就绪时立即返回；否则提交（或复用）Wine 环境准备任务并等待其进入终态，
    /// 期间把任务的阶段与进度投影到开屏。
    /// - Returns: 环境是否可用（false 时开屏提供重试）。
    private func prepareWineEnvironment() async -> Bool {
        guard let wineVersionManager else { return true }
        reportStartup(.wine, .running, isRetryingStartup ? "Retrying Wine setup" : "Checking the Wine environment")
        await wineVersionManager.initialize()
        // Rebuild a seed/runtime left by the previous default before setup reuses it.
        await wineVersionManager.migrateLegacyStorageIfNeeded()

        Task { await wineVersionManager.maintainWineStorage() }
        let selectedWine = await wineVersionManager.wineRuntimeVariant()
        if case .ready = await wineVersionManager.checkStartupReadiness() {
            return true
        }

        // The setup task first recovers any existing local installation. Keep
        // repairs under the scheduler and do not silently repeat a failed one.
        startupWineTransfer = nil
        startupDetail = "Preparing the Wine runtime"
        do {
            let taskID = try await wineSetupTaskID(for: selectedWine.runtimeTag)
            startupWineTaskID = taskID
            defer { startupWineTaskID = nil }
            await waitForTask(taskID) { task in
                self.projectStartupWineProgress(task)
            }
        } catch {
            await logWriter.warning(
                "Wine 环境准备任务无法提交: \(error.localizedDescription)",
                module: "LibraryViewModel"
            )
            startupFailureMessage = { L10n.text("Wine 环境准备任务无法提交：%@", error.localizedDescription) }
            return false
        }

        // 任务终态 + 结果复核：任务报告完成但运行时仍不可用同样算失败。
        guard case .ready = await wineVersionManager.checkStartupReadiness() else {
            let message = startupFailureMessage ?? { L10n.text("Wine 基础环境未就绪") }
            startupFailureMessage = message
            await logWriter.error("Wine 环境准备失败: \(message())", module: "LibraryViewModel")
            return false
        }
        return true
    }

    /// 复用进行中的 wine 环境准备任务（例如上次会话中断后由调度器恢复），
    /// 否则提交一个新任务。
    private func wineSetupTaskID(for tag: String) async throws -> ScheduledTaskID {
        let snapshots = await taskScheduler.allTaskSnapshots()
        if let existing = snapshots.first(where: {
            $0.type == .wineRuntimeSetup && ($0.state == .pending || $0.state == .running)
                && ($0.context["runtimeIdentity"] ?? WineVersionManager.fixedRuntimeTag) == tag
        }) {
            return existing.id
        }
        return try await taskScheduler.enqueueReceipt(type: .wineRuntimeSetup, gameId: nil, context: ["runtimeIdentity": tag]).taskID
    }

    private func projectStartupWineProgress(_ task: ScheduledTask) {
        startupWinePhase = task.state == .running || task.state == .pending ? task.phaseDescription : nil
        startupOperationState = OperationProgressPresentation.state(for: task)
        if task.state != .running || task.phaseDescription != "正在下载 Wine" { startupWineTransfer = nil }
        switch task.state {
        case .pending, .running:
            startupProgress = task.progress
            switch task.phaseDescription {
            case "正在确认已有 MiPlay Wine": startupDetail = "Checking the existing MiPlay Wine runtime"
            case "正在读取固定 Wine 版本信息", "正在获取 Wine 版本信息": startupDetail = "Checking the Wine version"
            case "正在下载 Wine": startupDetail = "Downloading Wine"
            case "正在校验下载归档": startupDetail = "Verifying the Wine archive"
            case "正在解压 Wine": startupDetail = "Extracting Wine"
            case "正在提交 Wine 安装": startupDetail = "Installing Wine"
            case "Wine 文件已安装，正在确认记录": startupDetail = "Checking the Wine installation"
            default: startupDetail = "Preparing the Wine runtime"
            }
        case .completed:
            startupProgress = nil
            startupOperationState = .working
            startupDetail = "Checking the Wine environment"
        case .failed:
            startupProgress = nil
            let detail = task.error ?? task.recovery ?? "Wine 环境准备失败"
            startupFailureMessage = { L10n.text(detail) }
        case .cancelled:
            startupProgress = nil
            startupFailureMessage = { L10n.text("Wine 环境准备已取消") }
        }
    }

    func loadFirstHomeIconsIfNeeded() {
        guard needsFirstHomeIcons else { return }
        needsFirstHomeIcons = false
        startGameIconRefresh()
    }

    func retryFirstRunMedia() async {
        guard case .failed = firstRunMediaState, let gameID = firstRunMediaGameID else { return }
        firstRunMediaState = .working(.init(title: L10n.text("正在加载背景素材")))
        // The scheduler operation outlives the window that requested it.
        await Task { await prepareFirstRunMedia(for: gameID, retry: true) }.value
    }

    private func prepareFirstRunMedia(for gameID: String, retry: Bool) async {
        guard let media = backgroundMediaService else { return }
        await media.loadSettings()
        await media.restoreCachedMedia(for: gameID)
        if hasUsableBackground(for: gameID) {
            firstRunMediaState = .ready
            return
        }
        let history = await taskScheduler.allTaskSnapshots().filter { $0.type == .backgroundMediaLoad && $0.gameId == gameID }
        do {
            let id: ScheduledTaskID
            if let active = history.last(where: { $0.state == .running || $0.state == .pending }) {
                id = active.id
            } else if !retry, let previous = history.last(where: { $0.context[ScheduledTask.firstRunMediaKey] == "true" }),
                      previous.state == .failed || previous.state == .cancelled {
                firstRunMediaState = .failed(previous.error ?? L10n.text("背景素材加载失败"))
                return
            } else {
                do {
                    id = try await taskScheduler.enqueueReceipt(type: .backgroundMediaLoad, gameId: gameID,
                                                              context: [ScheduledTask.firstRunMediaKey: "true"]).taskID
                } catch let error as TaskScheduler.SchedulerError {
                    guard case .conflict(_, let existingID, _) = error else { throw error }
                    let existing = try await taskScheduler.taskSnapshot(id: existingID)
                    guard existing.type == .backgroundMediaLoad, existing.gameId == gameID else { throw error }
                    id = existingID
                }
            }
            firstRunMediaTaskID = id
            receivedFirstRunMediaTick = false
            let current = try await taskScheduler.taskSnapshot(id: id)
            if !receivedFirstRunMediaTick || (current.state != .pending && current.state != .running) {
                projectFirstRunMedia(current)
            }
        } catch {
            firstRunMediaTaskID = nil
            firstRunMediaState = .failed(error.localizedDescription)
        }
    }

    private func hasUsableBackground(for gameID: String) -> Bool {
        guard let path = presentedBackgroundPath(for: gameID) else { return false }
        let file = URL(fileURLWithPath: path)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && values.isReadable == true && (values.fileSize ?? 0) > 0
    }

    private func projectFirstRunMedia(_ task: ScheduledTask, tick: TaskProgress? = nil) {
        guard firstRunMediaTaskID == task.id, let gameID = task.gameId else { return }
        switch task.state {
        case .pending, .running:
            firstRunMediaState = .working(.init(task: task, tick: tick))
        case .completed:
            firstRunMediaTaskID = nil
            firstRunMediaState = task.outcome == "mediaReady" && hasUsableBackground(for: gameID)
                ? .ready : .failed(L10n.text("背景素材未产生可确认结果"))
        case .failed, .cancelled:
            firstRunMediaTaskID = nil
            firstRunMediaState = .failed(task.error ?? L10n.text("背景素材加载失败"))
        }
    }

    private func startGameIconRefresh() {
        refreshGameIconURLs()
        Task { await refreshGameIcons() }
    }

    /// 提交后台素材任务，与 Wine 准备并行。
    private func scheduleBackgroundMediaRefresh(startupGameID: String) async {
        guard backgroundMediaService != nil else { return }
        // 恢复任务可能早于当前 ViewModel 创建，先从调度器事实补齐引用。
        for task in await taskScheduler.allTaskSnapshots()
        where task.type == .backgroundMediaLoad && (task.state == .pending || task.state == .running) {
            if let gameID = task.gameId { backgroundMediaTaskIDs[gameID] = task.id }
        }
        for gameType in GameType.allCases {
            await enqueueBackgroundMediaLoad(for: gameType.rawValue, reportAtStartup: gameType.rawValue == startupGameID)
        }
    }

    func reportStartup(_ step: StartupLogStep, _ status: StartupLogLine.Status, _ message: String) {
        startupLogLines.append(StartupLogLine(id: startupLogLines.count, step: step.rawValue, message: message, status: status))
    }

    private func presentedBackgroundPath(for gameID: String) -> String? {
        guard case .ready(let path, _) = backgroundMediaService?.presentedMediaStates[gameID] else { return nil }
        return path
    }

    private func observeStartupTask(_ task: ScheduledTask, step: StartupLogStep) async {
        startupTaskSteps[task.intentID] = step
        if let current = try? await taskScheduler.taskSnapshot(id: task.id) {
            projectStartupTaskResult(current, persistence: .committed)
        }
    }

    private func projectStartupTaskResult(_ task: ScheduledTask, persistence: TaskEvent.PersistenceMarker) {
        guard persistence != .memoryOnly,
              (task.state != .pending && task.state != .running) || persistence == .recoveryRequired,
              let step = startupTaskSteps.removeValue(forKey: task.intentID) else { return }
        let completed = task.state == .completed && persistence == .committed
        switch step {
        case .background:
            let currentPath = task.gameId.flatMap { presentedBackgroundPath(for: $0) }
            if completed, task.outcome == "mediaReady" {
                let changed = startupBackgroundPath != nil && currentPath != nil && startupBackgroundPath != currentPath
                reportStartup(.background, .succeeded, changed ? "New background loaded" : "Background ready")
            } else if currentPath != nil {
                reportStartup(.background, .failed, "Background check failed. Keeping the current background")
            } else {
                reportStartup(.background, .failed, "Could not load the background")
            }
        case .version:
            if completed {
                reportStartup(.version, .succeeded, task.outcome == "updateAvailable" ? "Game update available" : "Game is up to date")
            } else {
                reportStartup(.version, .failed, "Could not check for game updates")
            }
        default:
            break
        }
    }

    /// 轮询单个任务直到进入终态（每 400ms 一次快照），过程中投影进度。
    private func waitForTask(_ taskID: ScheduledTaskID, project: (ScheduledTask) -> Void) async {
        while !Task.isCancelled {
            guard let task = try? await taskScheduler.taskSnapshot(id: taskID) else { return }
            project(task)
            switch task.state {
            case .pending, .running:
                try? await Task.sleep(for: .milliseconds(400))
            case .completed, .failed, .cancelled:
                return
            }
        }
    }


    /// Runs the startup version check for already located games. The
    /// scheduler owns deduplication and persistence; this projection only
    /// retains task IDs so repeated state events cannot submit duplicates.
    private func scheduleAutomaticVersionChecks(startupGameID: String? = nil) async {
        for game in games where game.location?.bookmarkData != nil && game.state != .notInstalled && game.state != .gameUpdating {
            await scheduleAutomaticVersionCheck(for: game.id, reportAtStartup: game.id == startupGameID)
        }
    }

    /// Location, installation, and foreground events can race. Reserve the
    /// game ID before awaiting the scheduler, then inspect its authoritative
    /// snapshots so a running or queued check is never submitted twice.
    internal func scheduleAutomaticVersionCheck(for gameID: String, reportAtStartup: Bool = false) async {
        guard let game = games.first(where: { $0.id == gameID }), game.location?.bookmarkData != nil,
              game.type.contentCapabilities(for: game.clientRegion).sophonUpdate,
              game.state != .notInstalled, game.state != .gameUpdating,
              versionCheckSubmissions.insert(gameID).inserted else { return }
        defer { versionCheckSubmissions.remove(gameID) }
        let snapshots = await taskScheduler.allTaskSnapshots()
        if reportAtStartup { reportStartup(.version, .background, "Checking for game updates") }
        if let existing = snapshots.first(where: {
            $0.type == .versionCheck && $0.gameId == gameID && ($0.state == .pending || $0.state == .running)
        }) {
            if reportAtStartup, existing.context["fileVerification"] != "true" {
                await observeStartupTask(existing, step: .version)
            }
            return
        }
        let intentID = UUID()
        if reportAtStartup { startupTaskSteps[intentID] = .version }
        do {
            let receipt = try await taskScheduler.enqueueReceipt(type: .versionCheck, gameId: gameID, intentID: intentID)
            versionCheckTaskIDs[gameID] = receipt.taskID
        } catch TaskScheduler.SchedulerError.conflict {
            startupTaskSteps.removeValue(forKey: intentID)
            return
        } catch {
            if startupTaskSteps.removeValue(forKey: intentID) != nil {
                reportStartup(.version, .failed, "Could not check for game updates")
            }
            await logWriter.warning(
                "自动版本检查未提交（\(game.type.displayName)）: \(error.localizedDescription)",
                module: "LibraryViewModel"
            )
        }
    }

    /// Refresh on return to the foreground (or a wake while foregrounded).
    /// Existing active/pending checks are reused, and predownload metadata is
    /// refreshed independently without interrupting any download task.
    public func refreshUpdatesOnActivation(now: ContinuousClock.Instant = ContinuousClock.now) async {
        guard isInitialized else { return }
        if lastAutomaticVersionRefresh.map({ $0.duration(to: now) >= Self.foregroundUpdateRefreshInterval }) ?? true {
            lastAutomaticVersionRefresh = now
            await scheduleAutomaticVersionChecks()
        }
        await refreshAutomaticPredownloads(now: now)
    }

    func pollPredownloadAvailability() async {
        guard isInitialized, predownloadLookup != nil else { return }
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let next = (lastAutomaticPredownloadRefresh ?? clock.now).advanced(by: Self.foregroundUpdateRefreshInterval)
            do { try await clock.sleep(until: next) }
            catch { return }
            await refreshAutomaticPredownloads(now: clock.now)
        }
    }

    func refreshAutomaticPredownloads(now: ContinuousClock.Instant) async {
        guard isInitialized, !Task.isCancelled, predownloadLookup != nil,
              lastAutomaticPredownloadRefresh.map({ $0.duration(to: now) >= Self.foregroundUpdateRefreshInterval }) ?? true
        else { return }
        lastAutomaticPredownloadRefresh = now
        await withTaskGroup(of: Void.self) { group in
            for game in games where game.state != .gameUpdating && PredownloadSource(game) != nil {
                group.addTask { await self.refreshPredownloadAvailability(for: game.type) }
            }
        }
    }

    /// 刷新游戏列表
    public func refreshGames() async {
        let refreshedGames = await gameRegistry.getAllGames()
        let previousGames = games
        games = refreshedGames
        if let id = selectedGameId, !games.contains(where: { $0.id == id }) {
            // The rail identifies an uninstalled title by its catalog ID. An
            // older library can hold the same title under a custom record ID.
            if let type = GameType(rawValue: id) {
                selectedGameId = games.first(where: { $0.type == type })?.id ?? type.rawValue
            } else {
                selectedGameId = games.first?.id
            }
        }
        if lastAutomaticPredownloadRefresh != nil {
            for game in refreshedGames {
                refreshPredownloadForChangedSource(game, previous: previousGames.first { $0.id == game.id })
            }
        }
        await refreshRecoveryRecords()
    }

    // MARK: - Game Selection

    /// Loading may overlap a new drag; only apply the stored order if no newer
    /// edit was made while awaiting the previous window's pending writes.
    func loadLibraryPreferences() async throws {
        let revision = gameRailOrderRevision
        await waitForGameRailOrderSave()
        try Task.checkCancellation()
        let appData = try await persistenceStore.readAppData()
        try Task.checkCancellation()
        selectedGameId = appData.lastSelectedGame ?? GameType.genshinImpact.rawValue
        if gameRailOrderRevision == revision {
            gameRailOrder = GameRailOrder.normalized(appData.gameRailOrder)
        }
    }

    func setGameRailOrder(_ types: [GameType]) {
        let order = GameRailOrder.normalized(types.map(\.rawValue))
        guard gameRailOrder != order else { return }
        gameRailOrder = order
        let revision = UUID()
        gameRailOrderRevision = revision
        let rawValues = order.map(\.rawValue)
        let store = persistenceStore
        GameRailOrderPersistence.enqueue(store: store) { [weak self] in
            do {
                try await store.updateAppData { $0.gameRailOrder = rawValues }
            } catch {
                guard let self, self.gameRailOrderRevision == revision else { return }
                // Roll back to the last committed value, not an earlier
                // optimistic drag which might also have failed to save.
                let saved = try? await store.readAppData()
                guard self.gameRailOrderRevision == revision else { return }
                if let saved {
                    self.gameRailOrder = GameRailOrder.normalized(saved.gameRailOrder)
                }
                self.errorMessage = L10n.text("无法保存游戏图标顺序：%@", error.localizedDescription)
            }
        }
    }

    func waitForGameRailOrderSave() async {
        await GameRailOrderPersistence.flush(store: persistenceStore)
    }

    /// 选择游戏（切换背景素材展示，已预加载的素材直接从缓存读取，持久化选中状态）
    public func selectGame(id: String) {
        selectionGeneration &+= 1
        let generation = selectionGeneration
        selectionMediaTask?.cancel()
        selectionPersistenceTask?.cancel()
        selectedGameId = id
        if let type = GameType(rawValue: id), games.contains(where: { $0.id == id && $0.location?.bookmarkData != nil }) {
            Task { await refreshPredownloadAvailability(for: type) }
        }
        // Recovery facts are game-scoped: the previous game's records must not
        // keep the new selection's primary action enabled. Refresh before any
        // action can be submitted for the newly selected game.
        Task { [weak self] in
            await self?.refreshRecoveryRecords()
        }
        let persistenceStore = self.persistenceStore
        selectionPersistenceTask = Task { [weak self, persistenceStore] in
            do {
                try await persistenceStore.updateAppData { appData in
                    appData.lastSelectedGame = id
                }
                guard let self, self.selectionGeneration == generation else { return }
            } catch {
                guard let self, self.selectionGeneration == generation else { return }
                self.errorMessage = error.localizedDescription
            }
        }
        selectionMediaTask = Task { [weak self] in await self?.preloadMedia(for: id) }
    }

    /// 悬停预加载背景素材（仅在 notLoaded 状态触发）
    public func preloadMedia(for gameId: String) async {
        guard isInitialized, !Task.isCancelled, let mediaService = backgroundMediaService else { return }
        if case .notLoaded = mediaService.getMediaState(for: gameId) {
            await enqueueBackgroundMediaLoad(for: gameId)
        }
    }


    // MARK: - Actions

    private func enqueueBackgroundMediaLoad(for gameId: String, reportAtStartup: Bool = false) async {
        if let taskID = backgroundMediaTaskIDs[gameId],
           let task = try? await taskScheduler.taskSnapshot(id: taskID),
           task.state == .pending || task.state == .running {
            if reportAtStartup { await observeStartupTask(task, step: .background) }
            return
        }
        if case .loading = backgroundMediaService?.getMediaState(for: gameId) {
            return
        }
        let intentID = UUID()
        if reportAtStartup { startupTaskSteps[intentID] = .background }
        do {
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .backgroundMediaLoad,
                gameId: gameId,
                intentID: intentID
            )
            backgroundMediaTaskIDs[gameId] = receipt.taskID
        } catch {
            // A concurrent caller may have submitted the same media load
            // between the state check and enqueue. The existing task is the
            // authoritative operation and does not need a second UI error.
            if case TaskScheduler.SchedulerError.conflict = error {
                startupTaskSteps.removeValue(forKey: intentID)
                return
            }
            if startupTaskSteps.removeValue(forKey: intentID) != nil {
                reportStartup(.background, .failed, "Could not load the background")
            }
            await logWriter.warning("背景刷新任务无法提交: \(error.localizedDescription)", module: "LibraryViewModel")
        }
    }

    /// 处理主按钮操作
    public func performPrimaryAction(requestUpdateDirectory: ((Game) async -> URL?)? = nil) async {
        guard let action = primaryButtonState.action, let game = selectedGame else { return }

        switch action {
        case .locate, .reauthorizeDirectory, .chooseInstallationDirectory:
            // 目录选择器由视图打开。
            break
        case .launch:
            // Review Issue: P1-007 — 启动请求通过 TaskScheduler 提交
            await launchGame(game: game)
        case .update:
            await updateGame(game: game)
        case .resumeDownload:
            await resumeGameDownload(for: game.id)
        case .recoverGame:
            await recoverGameFiles(for: game.id, requestUpdateDirectory: requestUpdateDirectory)
        case .predownload:
            await startPredownload(for: game.id)
        case .retryRecovery:
            if let record = selectedRecoveryRecord {
                await retryProcessExitRecovery(recordID: record.id)
            }
        }
    }

    public func recoverGameFiles(for gameID: String, requestUpdateDirectory: ((Game) async -> URL?)? = nil) async {
        guard let game = await gameRegistry.getGame(by: gameID), game.state == .gameUpdating,
              !gameDownloadSubmissions.contains(gameID), !GameDownloadPresentation.isActive(gameDownloadTasks[gameID]) else { return }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            try Task.checkCancellation()
            let needsRenewal = await gameRegistry.pendingRecoveryRecords(gameID: gameID).contains { $0.kind == "bookmarkRefresh" }
            if let requestUpdateDirectory, needsRenewal || !hasUpdateDirectoryAccess(game) {
                guard GameDownloadPresentation.canReauthorizeDirectory(for: game, task: gameDownloadTasks[gameID]) else {
                    errorMessage = L10n.text("找不到原游戏目录，无法继续更新。")
                    return
                }
                guard let selectedURL = await requestUpdateDirectory(game) else { return }
                try Task.checkCancellation()
                try await gameRegistry.reauthorizePendingGame(id: gameID, selectedURL: selectedURL)
            }
            try Task.checkCancellation()
            let receipt = try await taskScheduler.enqueueReceipt(type: .gameUpdate, gameId: gameID, context: ["recoveryOnly": "true"])
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func hasUpdateDirectoryAccess(_ game: Game) -> Bool {
        let repository = gameRegistry.fileSystemRepository
        guard let location = game.location, location.scope == .readWrite,
              let access = try? repository.acquireSecurityScopedAccess(location) else { return false }
        defer { access.stop() }
        return repository.isDirectory(access.url.path)
    }

    /// Discover future releases without touching the installed game or blocking launch.
    public func refreshPredownloadAvailability(for type: GameType) async {
        await refreshPredownloadAvailability(for: type, reportAtStartup: false)
    }

    private func refreshPredownloadAvailability(for type: GameType, reportAtStartup: Bool) async {
        guard !Task.isCancelled, let predownloadLookup,
              let game = games.first(where: { $0.id == type.rawValue }), let source = PredownloadSource(game),
              predownloadChecks.insert(source).inserted else { return }
        defer { predownloadChecks.remove(source) }
        if reportAtStartup {
            reportStartup(.predownload, .background, "Checking for pre-downloads")
        }
        do {
            let version = try await predownloadLookup(type, source.region, source.version)
            guard !Task.isCancelled, games.first(where: { $0.id == source.gameID }).flatMap(PredownloadSource.init) == source
            else { return }
            predownloadOffers[source.gameID] = PredownloadOffer(source: source, version: version)
            if reportAtStartup {
                if let target = availablePredownloadVersion(for: game) {
                    reportStartup(.predownload, .succeeded, "Pre-download \(target) available")
                } else {
                    reportStartup(.predownload, .succeeded, "No pre-download for the installed version")
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if reportAtStartup, games.first(where: { $0.id == source.gameID }).flatMap(PredownloadSource.init) == source {
                reportStartup(.predownload, .failed, "Could not check for pre-downloads")
            }
            await logWriter.warning("预下载信息检查失败: \(error.localizedDescription)", module: "LibraryViewModel")
        }
    }

    private func refreshPredownloadForChangedSource(_ game: Game, previous: Game?) {
        guard predownloadLookup != nil, let source = PredownloadSource(game),
              source != previous.flatMap(PredownloadSource.init) else { return }
        Task { [weak self] in await self?.refreshPredownloadAvailability(for: game.type) }
    }

    public func availablePredownloadVersion(for gameID: String) -> String? {
        games.first(where: { $0.id == gameID }).flatMap { availablePredownloadVersion(for: $0) }
    }

    private func availablePredownloadVersion(for game: Game) -> String? {
        guard let source = PredownloadSource(game),
              let offer = predownloadOffers[game.id], offer.source == source,
              let target = offer.version,
              (try? SophonMetadataClient.compareVersions(target, source.version)) == .orderedDescending else { return nil }
        return target
    }

    func announcePredownloadOffers() {
        let versions = unstartedPredownloadVersions
        for type in gameRailOrder {
            let gameID = type.rawValue
            guard let version = versions[gameID],
                  let region = predownloadOffers[gameID]?.source.region,
                  announcedPredownloadOffers[gameID, default: []].insert(.init(region: region, version: version)).inserted else { continue }
            toastCenter.show(L10n.text("可预下载 %@", version), detail: type.displayName)
        }
    }

    public func canStartPredownload(for gameID: String) -> Bool {
        guard let game = games.first(where: { $0.id == gameID }),
              let target = availablePredownloadVersion(for: game),
              !hasCompletedPredownload(target, for: game),
              !directoryReauthorizations.contains(gameID),
              !gameDownloadSubmissions.contains(gameID),
              pendingRecoveryByGame[gameID] == nil,
              !recoveryRecords.contains(where: { $0.gameID == gameID && $0.resolvedAt == nil }),
              GameDownloadPresentation.canPredownload(game, task: gameDownloadTasks[gameID]) else { return false }
        return !canResumeGameDownload(gameDownloadTasks[gameID], for: game)
    }

    private func hasCompletedPredownload(_ version: String, for game: Game) -> Bool {
        completedPredownloads.values.contains { task in
            task.gameId == game.id && task.context["predownloadVersion"] == version
                && GameDownloadPresentation.resultConfirmed(for: task, game: game)
        }
    }

    private func rememberPredownloadCompletion(_ task: ScheduledTask) {
        if task.type == .gamePredownload, task.state == .completed, task.outcome == "gamePredownloaded" {
            completedPredownloads[task.id] = task
        }
    }

    public func startPredownload(for gameID: String, confirmedMainland: Bool = false,
                                 confirmedLocationBookmark: Data? = nil) async {
        guard canStartPredownload(for: gameID), let version = availablePredownloadVersion(for: gameID),
              let source = predownloadOffers[gameID]?.source,
              let game = await gameRegistry.getGame(by: gameID),
              PredownloadSource(game) == source,
              canStartPredownload(for: gameID), availablePredownloadVersion(for: game) == version,
              GameDownloadPresentation.canPredownload(game, task: gameDownloadTasks[gameID]) else { return }
        guard GameDownloadPresentation.mainlandEligibility(for: game) != .requiresConfirmation || confirmedMainland else {
            errorMessage = L10n.text("此游戏目录的区服尚未确认，请先确认它属于国服官方客户端。")
            return
        }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            guard let bookmark = game.location?.bookmarkData, let path = game.location?.lastKnownPath, !path.isEmpty else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("预下载需要已授权的游戏目录，请重新定位。"))
            }
            var context = ["predownloadVersion": version, "predownloadLocationBookmark": bookmark.base64EncodedString(),
                           "predownloadLocationPath": path, ScheduledTask.sophonRegionContextKey: source.region.rawValue]
            if confirmedMainland {
                context.merge(try GameDownloadPresentation.mainlandConfirmationContext(for: game, bookmark: confirmedLocationBookmark)) { _, fresh in fresh }
            }
            let receipt = try await taskScheduler.enqueueReceipt(type: .gamePredownload, gameId: gameID, context: context)
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch { errorMessage = error.localizedDescription }
    }

    public func canResumeGameDownload(for gameID: String) -> Bool {
        guard let game = games.first(where: { $0.id == gameID }), !gameDownloadSubmissions.contains(gameID),
              !directoryReauthorizations.contains(gameID) else { return false }
        return canResumeGameDownload(gameDownloadTasks[gameID], for: game)
    }

    private func canResumeGameDownload(_ task: ScheduledTask?, for game: Game) -> Bool {
        guard task?.isClientConversion != true else { return false }
        guard GameDownloadPresentation.canResume(task, for: game, using: gameRegistry.fileSystemRepository) else { return false }
        guard let task, task.type == .gamePredownload else { return true }
        guard let target = task.context["predownloadVersion"], !hasCompletedPredownload(target, for: game) else { return false }
        guard let source = PredownloadSource(game) else { return true }
        guard (try? SophonMetadataClient.compareVersions(target, source.version)) == .orderedDescending else { return false }
        // A failed lookup leaves the last confirmed offer available. A successful
        // response can supersede the task or confirm that the offer is gone.
        guard let offer = predownloadOffers[game.id], offer.source == source else { return true }
        return offer.version == target
    }

    /// A new client always starts from an explicitly selected, writable directory.
    public func canInstallGame(for gameID: String, region: GameClientRegion = .cn) -> Bool {
        guard region != .unknown, let type = GameType(rawValue: gameID), type.contentCapabilities(for: region).sophonInstall,
              !directoryReauthorizations.contains(gameID) else { return false }
        let game = games.first(where: { $0.id == gameID })
        guard game?.savedClientLocations[region] == nil else { return false }
        if let game, game.state != .notInstalled {
            return canRelocateGame(game) && game.clientRegion != region
        }
        return Self.canStartInstall(
            game: game,
            task: gameDownloadTasks[gameID],
            isSubmitting: gameDownloadSubmissions.contains(gameID),
            hasRecovery: recoveryRecords.contains { $0.gameID == gameID && $0.resolvedAt == nil }
        )
    }

    internal static func canStartInstall(game: Game?, task: ScheduledTask?, isSubmitting: Bool, hasRecovery: Bool) -> Bool {
        (game == nil || (game?.state == .notInstalled && game?.type.definition.contentCapabilities.sophonInstall == true))
            && !isSubmitting && !hasRecovery && !GameDownloadPresentation.isActive(task)
    }

    public func installGame(type: GameType, selectedURL: URL, region: GameClientRegion = .cn) async {
        let gameID = type.rawValue
        guard canInstallGame(for: gameID, region: region) else { return }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        guard let selectedAccess = SecurityScopedURLAccess(url: selectedURL) else {
            errorMessage = L10n.text("无法取得所选安装目录的访问权限，请重新选择目录。")
            return
        }
        defer { selectedAccess.stop() }
        do {
            let repository = gameRegistry.fileSystemRepository
            let location = try repository.makeGameLocation(gameID: gameID, for: selectedURL, scope: .readWrite)
            guard let bookmark = location.bookmarkData else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("安装目录书签未创建"))
            }
            let game = try await ensureGameRegistered(type: type)
            let idleAlternative = [.installed, .updateAvailable, .launchFailed].contains(game.state) && game.clientRegion != region
            guard game.savedClientLocations[region] == nil, game.state == .notInstalled || idleAlternative else {
                throw GameRegistry.RegistrationError.recoveryRequired(L10n.text("游戏状态已变化，请重新选择操作。"))
            }
            await refreshGames()
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .gameInstall, gameId: gameID,
                context: ["installBookmark": bookmark.base64EncodedString(), "installPath": selectedURL.path,
                          ScheduledTask.sophonRegionContextKey: region.rawValue]
            )
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func resumeGameDownload(for gameID: String, confirmedMainland: Bool = false, confirmedLocationBookmark: Data? = nil) async {
        guard canResumeGameDownload(for: gameID),
              let previous = gameDownloadTasks[gameID], let game = await gameRegistry.getGame(by: gameID),
              !gameDownloadSubmissions.contains(gameID), gameDownloadTasks[gameID]?.id == previous.id,
              canResumeGameDownload(previous, for: game) else {
            errorMessage = L10n.text("当前没有可继续的游戏下载任务。")
            return
        }
        if (previous.type == .gameUpdate || previous.type == .gamePredownload),
           GameDownloadPresentation.mainlandEligibility(for: game) == .requiresConfirmation, !confirmedMainland {
            errorMessage = L10n.text("此游戏目录的区服尚未确认，继续更新前请再次确认国服身份。")
            return
        }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            let context: [String: String]
            if previous.type == .gameInstall {
                let repository = gameRegistry.fileSystemRepository
                context = try GameDownloadPresentation.refreshedInstallContext(from: previous, game: game, repository: repository)
            } else {
                context = try GameDownloadPresentation.resumedUpdateContext(from: previous, game: game, confirmedMainland: confirmedMainland,
                                                                            confirmationBookmark: confirmedLocationBookmark, repository: gameRegistry.fileSystemRepository)
            }
            let receipt = try await taskScheduler.enqueueReceipt(type: previous.type, gameId: gameID, context: context)
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func canStartGameUpdate(for gameID: String) -> Bool {
        guard let game = games.first(where: { $0.id == gameID }),
              !gameDownloadSubmissions.contains(gameID),
              !directoryReauthorizations.contains(gameID),
              !recoveryRecords.contains(where: { $0.gameID == gameID && $0.resolvedAt == nil }) else { return false }
        return GameDownloadPresentation.hasAvailableUpdate(game)
            && GameDownloadPresentation.canSubmitUpdate(for: game, task: gameDownloadTasks[gameID])
    }

    /// 从主窗口提交真实的游戏内容更新；书签与区服由调度器再次验证。
    public func updateGame(game selectedGame: Game, confirmedMainland: Bool = false, confirmedLocationBookmark: Data? = nil) async {
        guard let game = await gameRegistry.getGame(by: selectedGame.id) else {
            errorMessage = L10n.text("游戏不存在，请重新选择游戏。")
            return
        }
        guard canStartGameUpdate(for: game.id), GameDownloadPresentation.hasAvailableUpdate(game),
              GameDownloadPresentation.canSubmitUpdate(for: game, task: gameDownloadTasks[game.id]) else {
            errorMessage = L10n.text("仅支持已确认版本和区服的官方客户端更新。")
            return
        }
        guard GameDownloadPresentation.mainlandEligibility(for: game) != .requiresConfirmation || confirmedMainland else {
            errorMessage = L10n.text("此游戏目录的区服尚未确认，请先确认它属于国服官方客户端。")
            return
        }
        guard !gameDownloadSubmissions.contains(game.id), !GameDownloadPresentation.isActive(gameDownloadTasks[game.id]) else { return }
        gameDownloadSubmissions.insert(game.id)
        defer { gameDownloadSubmissions.remove(game.id) }
        do {
            let context = try GameDownloadPresentation.updateDownloadContext(for: selectedGame, confirmedMainland: confirmedMainland,
                                                                            confirmationBookmark: confirmedLocationBookmark)
            guard let location = game.location,
                  GameFileSystemRepository.matchesUpdateDownloadTarget(context, location: location, using: gameRegistry.fileSystemRepository) else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
            }
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .gameUpdate, gameId: game.id,
                context: context
            )
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            errorMessage = error.localizedDescription
            await refreshGames()
        }
    }

    func isDownloadPauseRequested(for taskID: ScheduledTaskID) -> Bool {
        downloadPauseRequests.contains(taskID)
    }

    public func cancelGameDownload(for gameID: String) async {
        guard let task = gameDownloadTasks[gameID], GameDownloadPresentation.canPause(task),
              downloadPauseRequests.insert(task.id).inserted else { return }
        do {
            try await taskScheduler.cancel(taskId: task.id)
            if let snapshot = try? await taskScheduler.taskSnapshot(id: task.id), !GameDownloadPresentation.isActive(snapshot) {
                await projectGameDownload(snapshot)
            }
        } catch {
            downloadPauseRequests.remove(task.id)
            errorMessage = error.localizedDescription
        }
    }

    private func restoreGameDownloadProjections() async {
        let tasks = await taskScheduler.allTaskSnapshots().sorted { $0.createdAt < $1.createdAt }
        for task in tasks where task.type == .gameInstall || task.type == .gameUpdate || task.type == .gamePredownload {
            rememberPredownloadCompletion(task)
            guard let gameID = task.gameId,
                  GameDownloadPresentation.shouldProject(task, replacing: gameDownloadTasks[gameID]) else { continue }
            recordGameDownload(task, for: gameID)
        }
    }

    private func recordGameDownload(_ task: ScheduledTask, for gameID: String) {
        // The phase and byte count must reach the card in the same update.
        if GameDownloadPresentation.isActive(task) {
            gameDownloadProgress[gameID] = task.progressEvent
        } else if gameDownloadProgress[gameID]?.taskId != task.id {
            gameDownloadProgress.removeValue(forKey: gameID)
        }
        gameDownloadTasks[gameID] = task
    }

    internal func projectGameDownload(_ task: ScheduledTask) async {
        guard let gameID = task.gameId else { return }
        rememberPredownloadCompletion(task)
        let isActive = GameDownloadPresentation.isActive(task)
        let previous = gameDownloadTasks[gameID]
        guard GameDownloadPresentation.shouldProject(task, replacing: previous) else {
            if !isActive { downloadPauseRequests.remove(task.id) }
            return
        }
        // Cancelling a queued task can produce a terminal snapshot at the
        // same revision as an already-buffered pending event.
        if isActive, previous?.id == task.id, !GameDownloadPresentation.isActive(previous) { return }
        recordGameDownload(task, for: gameID)
        guard !isActive else { return }
        await refreshGames()
        let game = games.first(where: { $0.id == gameID })
        // A terminal result can arrive on the event stream or the immediate
        // snapshot read. Consume the request only when publishing feedback.
        let requestedPause = downloadPauseRequests.remove(task.id) != nil
        if task.isClientConversion {
            if task.state == .completed, task.outcome == "clientConverted", postInstallDiscoveryTaskIDs.insert(task.id).inserted {
                Task { [weak self] in
                    await self?.scheduleAutomaticVersionCheck(for: gameID)
                    await self?.refreshGameIcons()
                }
            }
            return
        }
        if task.state == .completed {
            if !GameDownloadPresentation.resultConfirmed(for: task, game: game) {
                errorMessage = L10n.text("游戏下载任务已结束，但安装版本与目录尚未确认。")
            } else if task.type == .gamePredownload, let version = task.context["predownloadVersion"], !version.isEmpty,
                      announcedPredownloads.insert(task.id).inserted {
                toastCenter.show(L10n.text("预下载完成（%@）", version), detail: game?.type.displayName, kind: .success)
            } else if task.type == .gameInstall || task.type == .gameUpdate {
                // Terminal snapshots can arrive on both event streams. Run
                // discovery once per completed operation, after registration.
                if postInstallDiscoveryTaskIDs.insert(task.id).inserted {
                    toastCenter.show(L10n.text(task.phaseDescription), detail: game?.type.displayName, kind: .success)
                    Task { [weak self] in
                        guard let self else { return }
                        await self.scheduleAutomaticVersionCheck(for: gameID)
                        if let game = self.games.first(where: { $0.id == gameID }),
                           game.location?.bookmarkData != nil, game.state != .notInstalled {
                            await self.refreshPredownloadAvailability(for: game.type)
                        }
                        if task.type == .gameInstall { await self.refreshGameIcons() }
                    }
                }
            }
        } else if task.state == .cancelled, requestedPause {
            switch task.outcome {
            case "cancelledBeforeStart", "downloadInterrupted", "recoveryInterrupted":
                toastCenter.show(L10n.text(task.phaseDescription), detail: game?.type.displayName)
            default:
                break
            }
        } else if task.state == .failed {
            if previous?.id != task.id || previous?.state != .failed {
                let reason = task.error.map { L10n.text($0) }
                let detail = [game?.type.displayName, reason].compactMap { $0 }.joined(separator: "\n")
                toastCenter.show(L10n.text("游戏下载未完成"), detail: detail, kind: .warning)
            }
            if task.type == .gamePredownload, let game {
                Task { [weak self] in await self?.refreshPredownloadAvailability(for: game.type) }
            }
        }
    }

    /// 启动游戏 — P1-007: 通过 TaskScheduler.enqueue(.gameLaunch) 提交
    public func launchGame(game: Game) async {
        let task = gameDownloadTasks[game.id]
        guard launchProgressByGame[game.id] == nil, !directoryReauthorizations.contains(game.id),
              !gameDownloadSubmissions.contains(game.id),
              !GameDownloadPresentation.isActive(task) || (task?.type != .gameInstall && task?.isClientConversion != true) else { return }
        launchProgressByGame[game.id] = LaunchProgress(phase: "已提交，等待执行", progress: nil, state: .queued)

        do {
            let taskID = try await taskScheduler.enqueue(type: .gameLaunch, gameId: game.id)
            launchTaskIDsByGame[game.id] = taskID
            // A fast failure can arrive while enqueue is suspended. Reconcile
            // from its committed task instead of leaving a queued placeholder.
            if let snapshot = try? await taskScheduler.taskSnapshot(id: taskID) {
                await project(snapshot)
            }
        } catch {
            launchProgressByGame[game.id] = nil
            await refreshGames()
            await logWriter.warning("启动任务无法提交: \(error.localizedDescription)", module: "LibraryViewModel")
            toastCenter.show(L10n.text("启动未完成"), detail: "\(game.type.displayName)\n\(error.localizedDescription)", kind: .warning)
        }
    }

    /// 定位游戏：选择游戏安装目录后更新或添加游戏
    public func locateGame(type: GameType, path: String) async {
        if let game = games.first(where: { $0.type == type }) {
            do {
                try await gameRegistry.updateGamePath(id: game.id, newPath: path)
                await refreshGames()
                selectGame(id: game.id)
                // 定位后立刻补图标，不必等下次启动。
                Task { await refreshGameIcons() }
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            await addGame(type: type, path: path)
        }
    }

    func canRelocateGame(_ game: Game) -> Bool {
        guard let current = games.first(where: { $0.id == game.id }),
              current.location != nil, current.location == game.location, current.clientRegion == game.clientRegion,
              [.installed, .updateAvailable, .launchFailed].contains(current.state) else { return false }
        let id = game.id
        return !directoryReauthorizations.contains(id)
            && !gameDownloadSubmissions.contains(id)
            && !GameDownloadPresentation.isActive(gameDownloadTasks[id])
            && !GameDownloadPresentation.isActive(integrityTasks[id])
            && launchProgressByGame[id] == nil
            && !GameDownloadPresentation.isActive(launchAttempts[id])
            && !(pendingRecoveryByGame[id] ?? []).contains(where: Self.blocksRelocation)
            && !recoveryRecords.contains(where: { $0.gameID == id && Self.blocksRelocation($0) })
    }

    private static func blocksRelocation(_ record: RecoveryRecord) -> Bool {
        record.resolvedAt == nil && record.kind != "metadata"
    }

    /// Receives the URL selected by NSOpenPanel so Domain can create a scoped bookmark.
    public func locateGame(type: GameType, selectedURL: URL) async {
        do {
            let game = try await ensureGameRegistered(type: type)
            let relocating = game.location != nil && game.state != .notInstalled
            guard (!relocating || canRelocateGame(game)), !gameDownloadSubmissions.contains(game.id),
                  !GameDownloadPresentation.isActive(gameDownloadTasks[game.id]),
                  directoryReauthorizations.insert(game.id).inserted else { return }
            defer { directoryReauthorizations.remove(game.id) }
            if relocating {
                let pending = await gameRegistry.pendingRecoveryRecords(gameID: game.id)
                let active = await taskScheduler.allTaskSnapshots().contains { task in
                    guard task.gameId == game.id, GameDownloadPresentation.isActive(task) else { return false }
                    switch task.type {
                    case .gameLaunch, .gameInstall, .gameUpdate, .gamePredownload, .gameRepair, .integrityVerification: return true
                    default: return false
                    }
                }
                guard !pending.contains(where: Self.blocksRelocation), !active,
                      let current = await gameRegistry.getGame(by: game.id),
                      current.state == game.state, current.location == game.location else {
                    errorMessage = L10n.text("当前游戏目录的区服或状态已变化，请重新检查。")
                    return
                }
            }
            _ = try await gameRegistry.locateGame(type: type, selectedURL: selectedURL)
            await refreshGames()
            if let game = games.first(where: { $0.type == type }) { selectGame(id: game.id) }
            Task { await scheduleAutomaticVersionCheck(for: type.rawValue) }
            // 定位后立刻补图标（区服由安装目录的 config.ini 判定），不必等下次启动。
            Task { await refreshGameIcons() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Older libraries and a user-removed game may omit one of the fixed
    /// entries. Recreate only the selected placeholder, after verifying that
    /// the library loaded successfully, without changing other games.
    internal func ensureGameRegistered(type: GameType) async throws -> Game {
        if let game = await gameRegistry.getGame(by: type) { return game }
        let snapshot = await gameRegistry.currentSnapshot()
        guard case .loaded = snapshot.state else {
            throw GameRegistry.RegistrationError.recoveryRequired(L10n.text("游戏库尚未就绪，无法添加游戏。"))
        }
        do {
            return try await gameRegistry.addGame(type: type, installPath: nil)
        } catch GameRegistry.RegistrationError.gameAlreadyExists(_) {
            guard let game = await gameRegistry.getGame(by: type) else {
                throw GameRegistry.RegistrationError.gameNotFound(type.rawValue)
            }
            return game
        }
    }

    /// 添加游戏
    public func addGame(type: GameType, path: String?) async {
        do {
            let game = try await gameRegistry.addGame(type: type, installPath: path)
            await refreshGames()
            Task { await refreshGameIcons() }

            // 如果提供了路径但游戏状态为未安装，说明路径验证未通过
            if let path = path, !path.isEmpty, game.state == .notInstalled {
                let validationResult = await gameRegistry.validateGamePath(gameType: type, path: path)
                if case .executableNotFound(let execPath) = validationResult {
                    errorMessage = L10n.text("未找到游戏文件：在所选目录中未找到 %@。请确认选择了正确的游戏安装目录。", URL(fileURLWithPath: execPath).lastPathComponent)
                } else if case .pathNotAccessible = validationResult {
                    errorMessage = L10n.text("无法访问所选目录，请检查路径是否有效")
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 官方游戏图标

    /// 列出可读取的本地图标缓存。
    nonisolated static func cachedGameIconURLs(assetRootURL: URL) -> [GameType: URL] {
        var urls: [GameType: URL] = [:]
        for type in GameType.allCases {
            let url = GameIconAssets.cacheURL(
                for: type,
                assetRootURL: assetRootURL
            )
            if GameIconAssets.isUsable(url) {
                urls[type] = url
            }
        }
        return urls
    }

    /// 刷新侧栏图标（只读本地缓存；图标缓存出现后调用即可生效）。
    /// `assetRootURL` 仅用于测试注入，默认取应用数据目录下的运行时资源根。
    public func refreshGameIconURLs(assetRootURL: URL? = nil) {
        gameIconURLs = Self.cachedGameIconURLs(
            assetRootURL: assetRootURL ?? LaunchCompatibilityEnvironment.defaultAssetRootURL()
        )
    }

    /// 补齐官方图标缓存后刷新侧栏。
    /// 三款游戏都准备（未定位时按国服取图，与 `GameIconProvider` 的兜底一致），
    /// 已定位的游戏用其安装路径判定区服。best-effort：失败只留日志，不影响启动。
    public func refreshGameIcons() async {
        for type in GameType.allCases {
            let installPath = games.first { $0.type == type }?.installPath
            await gameIconProvider?.provisionIcon(for: type, installPath: installPath)
        }
        refreshGameIconURLs()
    }

    /// 移除游戏
    public func removeGame(id: String) async {
        do {
            try await gameRegistry.removeGame(id: id)
            await refreshGames()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 清除错误信息
    public func clearError() {
        errorMessage = nil
    }

    public func retryProcessExitRecovery(recordID: String) async {
        guard recoveryRetriesInProgress.insert(recordID).inserted else { return }
        defer { recoveryRetriesInProgress.remove(recordID) }
        do {
            try await launchOrchestrator.retryProcessExitRecovery(recordID: recordID)
            recoveryRequired = nil
            await refreshGames()
        } catch {
            recoveryRequired = error.localizedDescription
            errorMessage = recoveryRequired
        }
    }

    private func startTaskObservation() async {
        taskObservation?.cancel()
        progressObservation?.cancel()
        lastTaskEventSequence = 0
        let eventStream = await taskScheduler.makeEventStream()
        let progressStream = await taskScheduler.makeProgressStream()
        taskObservation = Task { [weak self] in
            for await event in eventStream {
                guard !Task.isCancelled else { return }
                await self?.consume(event)
            }
        }
        progressObservation = Task { [weak self] in
            for await progress in progressStream {
                guard !Task.isCancelled else { return }
                await self?.consume(progress)
            }
        }
    }

    private func startRegistryObservation() async {
        registryObservation?.cancel()
        lastRegistryEventSequence = 0
        let eventStream = await gameRegistry.makeEventStream()
        registryObservation = Task { [weak self] in
            for await event in eventStream {
                guard !Task.isCancelled else { return }
                await self?.consume(event)
            }
        }
    }

    /// Projects committed Game facts, including the asynchronous process-exit
    /// transition that happens after the launch task has completed.
    private func consume(_ event: GameRegistry.RegistryEvent) async {
        guard event.sequence > lastRegistryEventSequence else { return }
        lastRegistryEventSequence = event.sequence
        if let index = games.firstIndex(where: { $0.id == event.game.id }) {
            let previous = games[index]
            games[index] = event.game
            if lastAutomaticPredownloadRefresh != nil {
                refreshPredownloadForChangedSource(event.game, previous: previous)
            }
        } else if isInitialized {
            games.append(event.game)
            refreshPredownloadForChangedSource(event.game, previous: nil)
        }
        if let failure = event.processExitFailure {
            toastCenter.show(L10n.text("游戏意外退出"), detail: "\(event.game.type.displayName)\n\(failure)", kind: .warning)
        }
        if event.game.id == selectedGameId {
            await refreshRecoveryRecords()
        }
    }

    /// Progress is consumed from the scheduler's progress stream. The task
    /// snapshot supplies the type and game projection because progress events
    /// intentionally carry no UI-specific ownership fields.
    private func consume(_ progress: TaskProgress) async {
        guard let task = try? await taskScheduler.taskSnapshot(id: progress.taskId) else { return }
        if task.type == .wineRuntimeSetup {
            // 进度事件直达开屏（无需等待 400ms 轮询）。
            guard task.id == startupWineTaskID, startupFailureMessage == nil else { return }
            projectStartupWineProgress(task)
            if task.state == .running, task.phaseDescription == "正在下载 Wine",
               progress.phase == L10n.text(task.phaseDescription) {
                startupWineTransfer = progress.download
            }
            return
        }
        if task.type == .backgroundMediaLoad {
            if task.id == firstRunMediaTaskID, task.state == .pending || task.state == .running,
               progress.phase == L10n.text(task.phaseDescription), progress.progress == task.progress {
                receivedFirstRunMediaTick = true
                projectFirstRunMedia(task, tick: progress)
            }
            return
        }
        if task.type == .integrityVerification || task.type == .gameRepair { projectRecoveryIntegrity(task) }
        if task.type == .gameLaunch { await project(task) }
    }

    private func consume(_ event: TaskEvent) async {
        projectStartupTaskResult(event.snapshot, persistence: event.persistence)
        if event.snapshot.type == .gameInstall || event.snapshot.type == .gameUpdate || event.snapshot.type == .gamePredownload {
            await projectGameDownload(event.snapshot)
            return
        }
        if event.snapshot.type == .versionCheck {
            if let gameID = event.snapshot.gameId {
                versionCheckTaskIDs[gameID] = event.snapshot.state == .pending || event.snapshot.state == .running
                    ? event.snapshot.id
                    : nil
            }
            return
        }
        if event.snapshot.type == .backgroundMediaLoad {
            guard let gameID = event.snapshot.gameId else { return }
            if event.snapshot.state != .pending && event.snapshot.state != .running && event.persistence != .memoryOnly {
                projectFirstRunMedia(event.snapshot)
            }
            backgroundMediaTaskIDs[gameID] = event.snapshot.state == .pending || event.snapshot.state == .running
                ? event.snapshot.id
                : nil
            return
        }
        if event.snapshot.type == .integrityVerification || event.snapshot.type == .gameRepair {
            projectRecoveryIntegrity(event.snapshot)
            return
        }
        guard event.snapshot.type == .gameLaunch else { return }
        if lastTaskEventSequence != 0, event.sequence > lastTaskEventSequence + 1 {
            // A dropped event is repaired from the scheduler-owned snapshot.
            if let snapshot = try? await taskScheduler.taskSnapshot(id: event.snapshot.id) {
                await project(snapshot)
            }
        }
        lastTaskEventSequence = max(lastTaskEventSequence, event.sequence)
        await project(event.snapshot)
    }

    internal func project(_ snapshot: ScheduledTask) async {
        guard snapshot.type == .gameLaunch, let gameID = snapshot.gameId else { return }
        let previous = launchAttempts[gameID]
        guard GameDownloadPresentation.shouldProject(snapshot, replacing: previous) else { return }
        if let previous, previous.id == snapshot.id, !GameDownloadPresentation.isActive(previous),
           GameDownloadPresentation.isActive(snapshot) || (previous.state == snapshot.state && previous.revision == snapshot.revision) {
            return
        }
        launchAttempts[gameID] = snapshot
        launchTaskIDsByGame[gameID] = snapshot.id
        launchProgressByGame[gameID] = LaunchProgress(task: snapshot)
        switch snapshot.state {
        case .failed:
            launchProgressByGame[gameID] = nil
            await refreshGames()
            let kind = snapshot.outcome.flatMap(LaunchRecoveryKind.init(rawValue:))
            let title: String
            switch kind {
            case .gameFiles: title = L10n.text("无法自动修复游戏文件")
            case .directoryAuthorization: title = L10n.text("游戏目录权限未确认")
            case .pendingUpdate: title = L10n.text("当前更新尚未完成")
            case .diskSpace: title = L10n.text("磁盘空间不足")
            case .cleanup: title = L10n.text("启动清理未确认")
            case .wineEnvironment: title = L10n.text("Wine 环境未就绪")
            case .graphicsComponents: title = L10n.text("图形组件未就绪")
            case .networkPreparation: title = L10n.text("启动时网络准备未完成")
            default: title = L10n.text("启动未完成")
            }
            let name = games.first { $0.id == gameID }?.type.displayName
            let reason = snapshot.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = [name, reason].compactMap { $0 }.filter { !$0.isEmpty && $0 != title }
            toastCenter.show(title, detail: detail.joined(separator: "\n"), kind: .warning)
        case .completed:
            guard snapshot.outcome != nil else {
                if selectedGameId == gameID { errorMessage = L10n.text("任务已结束，但结果无法确认") }
                launchProgressByGame[gameID] = nil
                return
            }
            launchProgressByGame[gameID] = nil
            await refreshGames()
            if snapshot.outcome == "filesVerified" || snapshot.outcome == "filesRepaired" {
                let title = snapshot.outcome == "filesRepaired" ? "游戏文件已修复" : "完整性校验通过"
                toastCenter.show(L10n.text(title), detail: games.first { $0.id == gameID }?.type.displayName, kind: .success)
            }
        case .cancelled:
            guard snapshot.outcome == "cleanupVerified" else {
                if selectedGameId == gameID { errorMessage = snapshot.error ?? L10n.text("取消清理未确认") }
                launchProgressByGame[gameID] = nil
                return
            }
            launchProgressByGame[gameID] = nil
            await refreshGames()
        case .pending, .running:
            break
        }
    }

    private func projectRecoveryIntegrity(_ task: ScheduledTask) {
        guard let gameID = task.gameId else { return }
        let previous = integrityTasks[gameID]
        guard GameDownloadPresentation.shouldProject(task, replacing: previous) else { return }
        if previous?.id == task.id, !GameDownloadPresentation.isActive(previous),
           GameDownloadPresentation.isActive(task) { return }
        integrityTasks[gameID] = task
    }

    func reauthorizeGameDirectory(_ game: Game, selectedURL: URL) async {
        guard selectedGame?.id == game.id, selectedGame?.location == game.location,
              primaryButtonState.action == .reauthorizeDirectory,
              directoryReauthorizations.insert(game.id).inserted else { return }
        defer { directoryReauthorizations.remove(game.id) }
        do {
            _ = try await gameRegistry.locateGame(type: game.type, selectedURL: selectedURL)
            await refreshGames()
            Task { await scheduleAutomaticVersionCheck(for: game.id) }
            Task { await refreshGameIcons() }
        } catch {
            toastCenter.show(L10n.text("游戏目录权限未确认"), detail: "\(game.type.displayName)\n\(error.localizedDescription)", kind: .warning)
        }
    }

    private func refreshRecoveryRecords() async {
        let selection = selectedGameId
        let generation = selectionGeneration
        let records = await gameRegistry.pendingRecoveryRecords(gameID: selection)
        guard selection == selectedGameId, generation == selectionGeneration else { return }
        recoveryRecords = records
        recoveryRequired = recoveryRecords.first?.detail
        await autoRecoverPendingRecords()
    }

    /// 未完成的进程退出恢复事实由这里自动提交，无需用户点击。
    /// 只处理进程退出类事实（processExit / restartReconciliation）；
    /// 每个记录每会话自动尝试一次，失败则保留记录与手动重试入口。
    private func autoRecoverPendingRecords() async {
        let unresolved = await gameRegistry.pendingRecoveryRecords(gameID: nil)
        var byGame: [String: [RecoveryRecord]] = [:]
        for record in unresolved {
            if let id = record.gameID { byGame[id, default: []].append(record) }
        }
        pendingRecoveryByGame = byGame
        let pending = unresolved.filter {
            $0.kind == "processExit" || $0.kind == "restartReconciliation"
        }
        guard !pending.isEmpty else { return }
        var resolvedAny = false
        for record in pending {
            guard !autoRecoveryAttemptedRecordIDs.contains(record.id) else { continue }
            // Defer only this game's recovery while its launch owns the prefix.
            // Another game's launch must not block an independent recovery.
            if let gameID = record.gameID, launchProgressByGame[gameID] != nil { continue }
            guard recoveryRetriesInProgress.insert(record.id).inserted else { continue }
            defer { recoveryRetriesInProgress.remove(record.id) }
            autoRecoveryAttemptedRecordIDs.insert(record.id)
            do {
                try await launchOrchestrator.retryProcessExitRecovery(recordID: record.id)
                await logWriter.info(
                    "已自动提交未完成的退出状态恢复: \(record.id)",
                    module: "LibraryViewModel"
                )
                resolvedAny = true
            } catch {
                await logWriter.warning(
                    "自动状态恢复未完成，保留手动重试入口: \(error.localizedDescription)",
                    module: "LibraryViewModel"
                )
            }
        }
        if resolvedAny {
            await refreshGames()
        }
    }
}
