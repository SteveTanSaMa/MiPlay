//
//  SettingsViewModel.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import AppKit
import SwiftUI

// Source: Architecture Design → ViewModel Layer → SettingsViewModel
// Source: UI Design → View Responsibility → SettingsView

/// 设置视图模型。管理全局应用配置。
@MainActor
@Observable
public final class SettingsViewModel {
    // MARK: - Published State
    /// 当前语言
    var currentLanguage: String { L10n.selectedLanguage }
    /// 可用语言列表
    let availableLanguages = L10n.languages
    /// Wine 就绪状态
    private(set) var wineStatus: WineStatusText = .unknown
    private(set) var wineRuntimeVariant: WineRuntimeVariant = .stable
    /// Global Wine version list: install state, not a per-game selection.
    private(set) var wineVersionRows: [WineVersionInfo] = []
    var firstRunWineSelection: WineRuntimeVariant?
    private var wineRuntimeSaveTask: Task<Void, Never>?
    private var wineRuntimeMaintenanceTask: Task<Void, Never>?
    private var wineRuntimeSaveRevision = UUID()
    /// Wine 路径
    private(set) var winePath: String = ""
    /// 系统版本
    private(set) var systemVersion: String = ""
    /// I-5: system-provided machine marketing name, e.g. "MacBook Pro".
    private(set) var machineName: String = ""
    /// 芯片类型
    private(set) var chipName: String = ""
    /// Hardware identifier retained for diagnostics; the settings UI does not display it.
    private(set) var modelIdentifier: String = ""
    /// I-5: readable physical memory, e.g. "16 GB".
    private(set) var physicalMemoryText: String = ""
    /// 磁盘空间
    private var diskSpace: (free: UInt64, total: UInt64)?
    var diskSpaceText: String {
        guard let diskSpace else { return "" }
        let format = ByteCountFormatStyle(style: .file, locale: L10n.locale)
        return L10n.text(
            "可用 %@ / 共 %@",
            format.format(Int64(clamping: diskSpace.free)),
            format.format(Int64(clamping: diskSpace.total))
        )
    }
    /// 游戏列表（用于管理）
    private(set) var managedGames: [Game] = []
    /// Imported launch compatibility files are selected independently for each game.
    private(set) var compatibilityDLLSelections: [GameType: GameDLLReplacementStore.Selection] = [:]
    private(set) var compatibilityDLLOperations: Set<GameType> = []
    private var compatibilityDLLRevisions: [GameType: UUID] = [:]
    /// Optional one-time root helper that removes the per-launch admin prompt
    /// for HSR's offline window.
    private(set) var passwordlessNetworkHelperStatus: PasswordlessNetworkHelper.Status = .notInstalled
    private(set) var passwordlessNetworkHelperInstalling = false
    /// 错误信息
    private(set) var errorMessage: String?
    let toastCenter = ToastCenter()
    /// 关于信息
    private(set) var aboutInfo: AboutInfo = AboutInfo()
    /// 日志内容
    private(set) var logContent: String?
    private(set) var logExportTask: ScheduledTask?
    // MARK: - Wine runtime setup

    /// WineRuntimeSetup 的进度（进行中时非 nil）
    private(set) var downloadProgress: WineDownloadProgress?
    /// 当前正在准备的固定 runtime 标签。
    private(set) var activeWineDownloadTag: String?
    private(set) var wineDownloadTask: ScheduledTask?
    private var wineRecoveryDetail: String?
    var wineRecoveryRequired: String? { wineRecoveryDetail.map { L10n.text($0) } }
    /// Fixed Wine installation and migration-seed status for the setup UI.
    private(set) var fixedRuntimeTag = WineVersionManager.fixedRuntimeTag
    private(set) var sharedPrefixPath = ""
    private(set) var sharedPrefixReady = false
    private(set) var versionCheckTasks: [String: ScheduledTask] = [:]
    /// 每游戏性能选项（保留的历史性能设置）。
    private(set) var performanceOptions: [String: [PerformanceOption]] = [:]
    /// 影响游戏运行的应用级设置（Metal HUD、Retina、左 Command）。
    /// 对照 YAAGL 的全局开关；保存后在下一次启动游戏时生效。
    private var loadedGameEnvironmentSettings: GameEnvironmentSettings?
    var hasLoadedGameEnvironmentSettings: Bool { loadedGameEnvironmentSettings != nil }
    var gameEnvironmentSettings: GameEnvironmentSettings {
        loadedGameEnvironmentSettings ?? GameEnvironmentSettings()
    }
    /// Saved launch requests, kept separate from runtime frame-generation status.
    private(set) var lsfgSettingsByGame: [String: LSFGSettings] = [:]
    private(set) var lsfgComponentInstalled = false
    private(set) var lsfgShaderImported = false
    private(set) var lsfgShaderVersion: String?
    private(set) var lsfgShaderPackages: [LSFGResources.ShaderPackage] = []
    private(set) var selectedLSFGShaderID: String?
    private(set) var isManagingLSFGShaders = false
    private(set) var isImportingLSFGShader = false
    private var lsfgResourceRefreshRevision = UUID()
    private var lsfgSaveTasks: [String: Task<Void, Never>] = [:]
    /// Per-game renderer requests; changing this never rewrites LSFG preferences.
    private var graphicsSettingsByGame: [String: GraphicsLaunchSettings] = [:]
    private var launchSettingsSaveTasks: [String: Task<Void, Never>] = [:]
    private var graphicsSaveRevisions: [String: UUID] = [:]
    private(set) var graphicsComponentsByBackend: [GraphicsBackend: [GraphicsComponentStore.Component]] = [:]
    private(set) var selectedGraphicsComponents: [GraphicsBackend: GraphicsComponentStore.Component] = [:]
    private(set) var isManagingGraphicsComponents = false
    private(set) var graphicsComponentOperationBackend: GraphicsBackend?
    private(set) var isImportingGraphicsComponent = false
    private var cachedGraphicsComponentStore: GraphicsComponentStore?
    private let graphicsComponentImporter = GraphicsComponentImporter()
    private let bundledDXMTDirectory: URL?
    private let bundledGPTKDirectory: URL?
    private(set) var bundledDXMTComponent: GraphicsComponentStore.Component?
    private(set) var bundledGPTKComponent: GraphicsComponentStore.Component?
    private(set) var dxmtReleases: [DXMTRelease] = []
    private(set) var isLoadingDXMTReleases = false
    private(set) var dxmtReleaseError: String?
    private(set) var downloadingDXMTReleaseID: String?
    private(set) var dxmtDownloadProgress: DXMTDownloadProgress?
    private let dxmtReleaseService = DXMTReleaseService()
    private var dxmtDownloadTask: Task<Void, Never>?
    private var dxmtDownloadRevision: UUID?
    /// 手动"校验文件完整性"任务的快照（每游戏）
    private(set) var integrityCheckTasks: [String: ScheduledTask] = [:]
    @ObservationIgnored private var integritySubmissions: Set<String> = []
    @ObservationIgnored private var integrityFeedbackTasks: Set<ScheduledTaskID> = []
    private var preparingIntegrityRepairs: Set<String> = []
    private var integrityRepairAuthorizations: [IntegrityRepairAuthorizationRequest] = []
    var integrityRepairAuthorization: IntegrityRepairAuthorizationRequest? { integrityRepairAuthorizations.first }

    struct IntegrityRepairAuthorizationRequest: Identifiable, Sendable {
        let id = UUID()
        let gameID: String
        let directory: URL?
        fileprivate let evidence: IntegritySummary
    }
    /// 游戏内容下载任务与瞬时网络进度（每游戏）。
    private(set) var gameDownloadTasks: [String: ScheduledTask] = [:]
    private(set) var clientConversionTasks: [String: ScheduledTask] = [:]
    private var gameDownloadSubmissions: Set<String> = []

    /// 刷新 Wine 状态
    public func refreshWineState() async {
        guard !Task.isCancelled else { return }
        let readiness = await wineVersionManager.checkReadiness()
        guard !Task.isCancelled else { return }
        let prefix = await wineVersionManager.validatedSharedPrefix()
        guard !Task.isCancelled else { return }
        sharedPrefixReady = prefix != nil
        sharedPrefixPath = prefix?.path ?? ""
        switch readiness {
        case .ready(let versionPath):
            wineStatus = .ready(version: URL(fileURLWithPath: versionPath).lastPathComponent)
            winePath = URL(fileURLWithPath: versionPath).appendingPathComponent("bin/wine").path
        case .notSelected:
            wineStatus = .notSelected
            winePath = ""
        case .notDownloaded:
            wineStatus = .notDownloaded
            winePath = ""
        case .prefixNotReady(let gameID):
            wineStatus = .prefixNotReady(gameID: gameID)
            winePath = ""
        case .error(let detail):
            wineStatus = .error(detail)
            winePath = ""
        }
        wineVersionRows = await wineVersionManager.getAvailableVersions()
    }

    /// Refreshes only the version list without re-resolving readiness.
    public func refreshWineVersionList() async {
        wineVersionRows = await wineVersionManager.getAvailableVersions()
    }

    /// Deletes one installed runtime; readiness is re-resolved afterwards.
    public func deleteWineVersion(_ tagName: String) async {
        do {
            try await wineVersionManager.deleteVersion(tagName: tagName)
            await refreshWineVersionList()
            await refreshWineState()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Downloads an approved catalog entry without changing the selection.
    public func downloadWineVersion(_ tagName: String) async {
        await setupWineRuntime(tagName: tagName)
    }

    /// Enqueues the one fixed WineRuntimeSetup task. The UI never supplies a
    /// version tag, source, URL or per-game target.
    public func setupWineRuntime() async {
        await setupWineRuntime(tagName: WineVersionManager.fixedRuntimeTag)
    }

    /// Enqueues setup for one approved catalog entry. The scheduler owns the
    /// download and pair transaction; the UI only supplies the identity.
    public func setupWineRuntime(tagName: String) async {
        do {
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .wineRuntimeSetup,
                gameId: nil,
                context: ["runtimeIdentity": tagName]
            )
            let task = try await taskScheduler.taskSnapshot(id: receipt.taskID)
            wineDownloadTask = task
            activeWineDownloadTag = task.state == .pending || task.state == .running
                ? tagName
                : nil
            wineRecoveryDetail = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func cancelWineDownload() async {
        guard let taskID = wineDownloadTask?.id else { return }
        do {
            try await taskScheduler.cancel(taskId: taskID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func checkVersion(for gameID: String) async {
        guard managedGames.contains(where: { $0.id == gameID }) else {
            errorMessage = L10n.text("游戏尚未定位，无法检查版本")
            return
        }
        do {
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .versionCheck,
                gameId: gameID
            )
            versionCheckTasks[gameID] = try await taskScheduler.taskSnapshot(id: receipt.taskID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func isCheckingVersion(for gameID: String) -> Bool {
        guard let task = versionCheckTasks[gameID] else { return false }
        return task.state == .pending || task.state == .running
    }

    func versionCheckFailure(for gameID: String) -> String? {
        guard let task = versionCheckTasks[gameID], task.state == .failed else { return nil }
        return (task.error ?? task.recovery).map { L10n.text($0) } ?? L10n.text("请重试")
    }

    // MARK: - Game content downloads

    public func isDownloadingGame(for gameID: String) -> Bool {
        gameDownloadSubmissions.contains(gameID) || GameDownloadPresentation.isActive(gameDownloadTasks[gameID])
            || GameDownloadPresentation.isActive(clientConversionTasks[gameID])
    }

    func canStartClientConversion(for game: Game) -> Bool {
        [.installed, .updateAvailable, .launchFailed].contains(game.state)
            && game.location?.scope == .readWrite && game.location?.bookmarkData?.isEmpty == false
            && canSubmitClientConversion(for: game.id) && clientConversionSource(for: game) != nil
    }

    func clientConversionSource(for game: Game) -> GameClientRegion? {
        if game.type.canConvertClient(to: game.clientRegion) { return game.clientRegion }
        guard game.clientRegion == .unknown, game.type.canConvertClient(to: .cn), let location = game.location,
              let access = try? fileSystemRepository.acquireSecurityScopedAccess(location) else { return nil }
        defer { access.stop() }
        let evidence = GameClientRegion.inspect(game.type, at: access.url)
        return evidence.region == .unknown && evidence.allowsMainlandConfirmation ? .cn : nil
    }

    func canResumeClientConversion(for gameID: String) -> Bool {
        guard let task = clientConversionTasks[gameID],
              task.state == .cancelled || task.state == .failed,
              let game = managedGames.first(where: { $0.id == gameID }),
              let location = game.location, location.scope == .readWrite,
              [.installed, .updateAvailable, .launchFailed, .gameUpdating].contains(game.state),
              game.state != .gameUpdating || needsClientConversionRecovery(for: game),
              canSubmitClientConversion(for: gameID),
              let access = try? fileSystemRepository.acquireSecurityScopedAccess(location) else { return false }
        defer { access.stop() }
        return GameFileSystemRepository.matchesUpdateDownloadTarget(task.context, location: location, using: fileSystemRepository)
    }

    func canReauthorizeClientConversion(for gameID: String) -> Bool {
        guard let task = clientConversionTasks[gameID], let game = managedGames.first(where: { $0.id == gameID }),
              task.state == .cancelled || task.state == .failed,
              needsClientConversionRecovery(for: game),
              canSubmitClientConversion(for: gameID) else { return false }
        return GameDownloadPresentation.canReauthorizeDirectory(for: game, task: task)
    }

    private func canSubmitClientConversion(for gameID: String) -> Bool {
        !isDownloadingGame(for: gameID) && !isCheckingVersion(for: gameID) && !isVerifyingFiles(for: gameID)
    }

    private func needsClientConversionRecovery(for game: Game) -> Bool {
        guard game.state == .gameUpdating, let conversion = clientConversionTasks[game.id],
              GameDownloadPresentation.hasUnfinishedClientConversion(conversion) else { return false }
        guard let download = gameDownloadTasks[game.id], download.type == .gameUpdate else { return true }
        return conversion.createdAt >= download.createdAt
    }

    func startClientConversion(for game: Game, to region: GameClientRegion, confirmedMainland: Bool) async {
        guard let source = clientConversionSource(for: game), source != region, game.type.canConvertClient(to: region),
              confirmedMainland == (game.clientRegion == .unknown), canStartClientConversion(for: game),
              gameDownloadSubmissions.insert(game.id).inserted else { return }
        defer { gameDownloadSubmissions.remove(game.id) }
        do {
            let receipt = try await taskScheduler.enqueueClientConversion(game: game, to: region, confirmedMainland: confirmedMainland)
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch { errorMessage = error.localizedDescription }
    }

    func resumeClientConversion(for gameID: String, selectedDirectory: URL? = nil) async {
        let canResume = selectedDirectory == nil ? canResumeClientConversion(for: gameID) : canReauthorizeClientConversion(for: gameID)
        guard canResume, let task = clientConversionTasks[gameID],
              gameDownloadSubmissions.insert(gameID).inserted else { return }
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            var context = task.context
            if let selectedDirectory {
                try await gameRegistry.reauthorizePendingGame(id: gameID, selectedURL: selectedDirectory)
                guard let bookmark = await gameRegistry.getGame(by: gameID)?.location?.bookmarkData else {
                    throw GameRegistry.RegistrationError.permissionRequired(L10n.text("游戏目录没有写入授权"))
                }
                let token = bookmark.base64EncodedString()
                context["updateLocationBookmark"] = token
                if context["confirmedMainland"] == "true" { context["confirmedLocationBookmark"] = token }
                managedGames = await gameRegistry.getAllGames()
            }
            let receipt = try await taskScheduler.enqueueReceipt(type: .gameUpdate, gameId: gameID, context: context)
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch { errorMessage = error.localizedDescription }
    }

    func pauseClientConversion(for gameID: String) async {
        guard let task = clientConversionTasks[gameID], GameDownloadPresentation.canPause(task) else { return }
        do {
            try await taskScheduler.cancel(taskId: task.id)
        } catch { errorMessage = error.localizedDescription }
    }

    public func canUpdateGame(for gameID: String) -> Bool {
        guard let game = managedGames.first(where: { $0.id == gameID }),
              !needsClientConversionRecovery(for: game),
              !isDownloadingGame(for: gameID), !isCheckingVersion(for: gameID), !isVerifyingFiles(for: gameID) else { return false }
        return GameDownloadPresentation.canSubmitUpdate(for: game, task: gameDownloadTasks[gameID])
    }

    public func recoverGameFiles(for gameID: String) async {
        guard let game = await gameRegistry.getGame(by: gameID), game.state == .gameUpdating,
              !needsClientConversionRecovery(for: game),
              !isDownloadingGame(for: gameID), !isCheckingVersion(for: gameID), !isVerifyingFiles(for: gameID) else { return }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            let receipt = try await taskScheduler.enqueueReceipt(type: .gameUpdate, gameId: gameID, context: ["recoveryOnly": "true"])
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch { errorMessage = error.localizedDescription }
    }

    public func canResumeGameDownload(for gameID: String) -> Bool {
        guard let game = managedGames.first(where: { $0.id == gameID }),
              !needsClientConversionRecovery(for: game),
              !isDownloadingGame(for: gameID), !isCheckingVersion(for: gameID), !isVerifyingFiles(for: gameID) else { return false }
        return GameDownloadPresentation.canResume(gameDownloadTasks[gameID], for: game, using: fileSystemRepository)
    }

    /// 继续下载创建新的任务；此前取消/失败事实与原目录授权均保留在历史中。
    public func resumeGameDownload(for gameID: String, confirmedMainland: Bool = false, confirmedLocationBookmark: Data? = nil) async {
        guard canResumeGameDownload(for: gameID),
              let previous = gameDownloadTasks[gameID], let game = await gameRegistry.getGame(by: gameID),
              !isDownloadingGame(for: gameID) else {
            errorMessage = L10n.text("当前没有可继续的游戏下载任务。")
            return
        }
        if previous.type == .gameUpdate,
           GameDownloadPresentation.mainlandEligibility(for: game) == .requiresConfirmation, !confirmedMainland {
            errorMessage = L10n.text("此游戏目录的区服尚未确认，继续更新前请再次确认国服身份。")
            return
        }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            let context: [String: String]
            if previous.type == .gameInstall {
                context = try GameDownloadPresentation.refreshedInstallContext(from: previous, game: game, repository: fileSystemRepository)
            } else {
                context = try GameDownloadPresentation.resumedUpdateContext(from: previous, game: game, confirmedMainland: confirmedMainland,
                                                                            confirmationBookmark: confirmedLocationBookmark, repository: fileSystemRepository)
            }
            let receipt = try await taskScheduler.enqueueReceipt(type: previous.type, gameId: gameID, context: context)
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 仅把用户实际选择的目录书签交给调度器；裸路径不构成写入授权。
    public func installGame(type: GameType, selectedURL: URL, region: GameClientRegion = .cn) async {
        let gameID = type.rawValue
        guard !isDownloadingGame(for: gameID), region != .unknown,
              type.contentCapabilities(for: region).sophonInstall else { return }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        guard let selectedAccess = SecurityScopedURLAccess(url: selectedURL) else {
            errorMessage = L10n.text("无法取得所选安装目录的访问权限，请重新选择目录。")
            return
        }
        defer { selectedAccess.stop() }
        do {
            let location = try fileSystemRepository.makeGameLocation(gameID: gameID, for: selectedURL, scope: .readWrite)
            guard let bookmark = location.bookmarkData else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("安装目录书签未创建"))
            }
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .gameInstall,
                gameId: gameID,
                context: ["installBookmark": bookmark.base64EncodedString(), "installPath": selectedURL.path,
                          ScheduledTask.sophonRegionContextKey: region.rawValue]
            )
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updateGame(for gameID: String, confirmedMainland: Bool = false, confirmedLocationBookmark: Data? = nil) async {
        guard canUpdateGame(for: gameID), let game = await gameRegistry.getGame(by: gameID),
              !isDownloadingGame(for: gameID) else {
            errorMessage = L10n.text("请先检查更新并确认游戏目录已授权，且客户端区服可识别。")
            return
        }
        guard GameDownloadPresentation.mainlandEligibility(for: game) != .requiresConfirmation || confirmedMainland else {
            errorMessage = L10n.text("此游戏目录的区服尚未确认，请先确认它属于国服官方客户端。")
            return
        }
        gameDownloadSubmissions.insert(gameID)
        defer { gameDownloadSubmissions.remove(gameID) }
        do {
            let context = try GameDownloadPresentation.updateDownloadContext(for: game, confirmedMainland: confirmedMainland,
                                                                            confirmationBookmark: confirmedLocationBookmark)
            guard GameDownloadPresentation.canSubmitUpdate(for: game, task: gameDownloadTasks[gameID]) else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
            }
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .gameUpdate, gameId: gameID,
                context: context
            )
            await projectGameDownload(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func cancelGameDownload(for gameID: String) async {
        guard let task = gameDownloadTasks[gameID], GameDownloadPresentation.isActive(task) else { return }
        do {
            try await taskScheduler.cancel(taskId: task.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Dependencies

    private let systemDetector: SystemEnvironmentDetector
    private let wineVersionManager: WineVersionManager
    private let gameRegistry: GameRegistry
    private let fileSystemRepository: GameFileSystemRepository
    private let taskScheduler: TaskScheduler
    private let performanceOptionManager: PerformanceOptionManager
    private let backgroundMediaService: BackgroundMediaService?
    private let screenshotDirectoryOpener: @MainActor @Sendable (URL) -> Bool
    private var taskObservation: Task<Void, Never>?
    private var progressObservation: Task<Void, Never>?
    private var lastTaskEventSequence: UInt64 = 0
    private var settingsLoad: (id: UUID, task: Task<Void, Never>)?

    public init(
        systemDetector: SystemEnvironmentDetector,
        wineVersionManager: WineVersionManager,
        gameRegistry: GameRegistry,
        fileSystemRepository: GameFileSystemRepository,
        taskScheduler: TaskScheduler,
        performanceOptionManager: PerformanceOptionManager,
        backgroundMediaService: BackgroundMediaService? = nil,
        bundledDXMTDirectory: URL? = nil,
        bundledGPTKDirectory: URL? = nil,
        screenshotDirectoryOpener: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.systemDetector = systemDetector
        self.wineVersionManager = wineVersionManager
        self.gameRegistry = gameRegistry
        self.fileSystemRepository = fileSystemRepository
        self.taskScheduler = taskScheduler
        self.performanceOptionManager = performanceOptionManager
        self.backgroundMediaService = backgroundMediaService
        self.screenshotDirectoryOpener = screenshotDirectoryOpener
        self.bundledDXMTDirectory = bundledDXMTDirectory
            ?? LaunchCompatibilityEnvironment.bundledAssetRootURL()?.appendingPathComponent("dxmt", isDirectory: true)
        self.bundledGPTKDirectory = bundledGPTKDirectory
            ?? LaunchCompatibilityEnvironment.bundledAssetRootURL()?.appendingPathComponent("gptk", isDirectory: true)
    }

    /// Apply a changed background retention preference to active cache work.
    func backgroundRetentionSettingDidChange(forGameID gameID: String? = nil) {
        backgroundMediaService?.retentionSettingDidChange(forGameID: gameID)
    }

    // MARK: - Initialization

    func loadGameEnvironmentSettingsIfNeeded() async {
        guard !Task.isCancelled, loadedGameEnvironmentSettings == nil else { return }
        let settings = await wineVersionManager.gameEnvironmentSettings()
        // Either startup or the settings window can finish the first read.
        guard !Task.isCancelled, loadedGameEnvironmentSettings == nil else { return }
        loadedGameEnvironmentSettings = settings
    }

    /// 加载设置
    // Source: QA Report → F-001 — Wine 状态接入 UI
    public func loadSettings() async {
        guard !Task.isCancelled else { return }
        // A newly opened window must wait for the cancelled load to release
        // its component-operation flag before starting a fresh projection.
        let predecessor = settingsLoad?.task
        predecessor?.cancel()
        let id = UUID()
        let task = Task { [weak self] in
            await predecessor?.value
            guard !Task.isCancelled else { return }
            await self?.reloadSettings()
        }
        settingsLoad = (id, task)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if settingsLoad?.id == id { settingsLoad = nil }
    }

    private func reloadSettings() async {
        await loadGameEnvironmentSettingsIfNeeded()
        guard !Task.isCancelled else { return }

        systemVersion = systemDetector.getOSVersion()
        chipName = systemDetector.getChipName()
        modelIdentifier = systemDetector.getModelIdentifier()
        machineName = systemDetector.getMachineName()
        physicalMemoryText = systemDetector.getPhysicalMemoryText()
        let games = await gameRegistry.getAllGames()
        guard !Task.isCancelled else { return }
        managedGames = games
        await loadCompatibilityDLLSelections()
        refreshPasswordlessNetworkHelperStatus()
        guard !Task.isCancelled else { return }

        // 检测 Wine（统一通过 WineVersionManager）
        await refreshWineState()
        guard !Task.isCancelled else { return }

        // 磁盘空间
        diskSpace = try? systemDetector.getDiskSpace(at: NSHomeDirectory())

        aboutInfo = AboutInfo()

        await startTaskObservation()
        guard !Task.isCancelled else { return }
        await restoreWineTaskProjection()
        guard !Task.isCancelled else { return }
        await restoreCheckTaskProjections()
        guard !Task.isCancelled else { return }
        await restoreGameDownloadProjections()
        guard !Task.isCancelled else { return }
        await loadPerformanceOptions()
        guard !Task.isCancelled else { return }
        await loadGraphicsSettings()
        guard !Task.isCancelled else { return }
        await loadLSFGSettings()
    }

    // MARK: - Per-game launch compatibility DLLs

    private func loadCompatibilityDLLSelections() async {
        let revisions = compatibilityDLLRevisions
        let support = await fileSystemRepository.appSupportDirectory()
        guard !Task.isCancelled else { return }
        do {
            let results = try await Self.readCompatibilityDLLSelections(support: support)
            try Task.checkCancellation()
            for (type, result) in results where !compatibilityDLLOperations.contains(type)
                && compatibilityDLLRevisions[type] == revisions[type] {
                switch result {
                case .success(let selection): compatibilityDLLSelections[type] = selection
                case .failure(is CancellationError): break
                case .failure(let error): errorMessage = error.localizedDescription
                }
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @concurrent private static func readCompatibilityDLLSelections(support: URL) async throws
        -> [GameType: Result<GameDLLReplacementStore.Selection?, any Error>] {
        let store = GameDLLReplacementStore(support: support)
        var results: [GameType: Result<GameDLLReplacementStore.Selection?, any Error>] = [:]
        for type in GameType.allCases {
            try Task.checkCancellation()
            results[type] = Result { try store.selection(for: type) }
        }
        return results
    }

    func canManageCompatibilityDLL(for type: GameType) -> Bool {
        let game = managedGames.first { $0.type == type }
        let id = game?.id ?? type.rawValue
        return !compatibilityDLLOperations.contains(type)
            && !isDownloadingGame(for: id) && !isVerifyingFiles(for: id)
            && game?.state != .running && game?.state != .launching && game?.state != .gameUpdating
    }

    func refreshPasswordlessNetworkHelperStatus() {
        passwordlessNetworkHelperStatus = PasswordlessNetworkHelper.status()
    }

    func installPasswordlessNetworkHelper() async {
        guard !passwordlessNetworkHelperInstalling else { return }
        passwordlessNetworkHelperInstalling = true
        defer { passwordlessNetworkHelperInstalling = false }
        do {
            passwordlessNetworkHelperStatus = try await PasswordlessNetworkHelper.install(using: ProcessManager())
        } catch {
            errorMessage = error.localizedDescription
            refreshPasswordlessNetworkHelperStatus()
        }
    }

    func importCompatibilityDLL(from url: URL, for type: GameType) async {
        guard canManageCompatibilityDLL(for: type) else { return }
        compatibilityDLLRevisions[type] = UUID()
        compatibilityDLLOperations.insert(type)
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
            compatibilityDLLOperations.remove(type)
        }
        do {
            let support = await fileSystemRepository.appSupportDirectory()
            let store = GameDLLReplacementStore(support: support)
            compatibilityDLLSelections[type] = try await store.importLibrary(from: url, for: type)
            // Importing a compatibility DLL is the user's opt-in for the
            // community workaround; mirror the early builds and arm it now.
            let gameID = managedGames.first { $0.type == type }?.id ?? type.rawValue
            applyCompatibilityDLLReplacement(true, for: gameID)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeCompatibilityDLL(for type: GameType) async {
        guard canManageCompatibilityDLL(for: type) else { return }
        compatibilityDLLRevisions[type] = UUID()
        compatibilityDLLOperations.insert(type)
        defer { compatibilityDLLOperations.remove(type) }
        do {
            let support = await fileSystemRepository.appSupportDirectory()
            try GameDLLReplacementStore(support: support).removeSelection(for: type)
            compatibilityDLLSelections[type] = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Graphics backend requests (each game, next launch)

    func graphicsBackend(for gameID: String) -> GraphicsBackend {
        displayedGraphicsSettings(for: gameID).backend
    }

    func directX12Enabled(for gameID: String) -> Bool {
        displayedGraphicsSettings(for: gameID).useDirectX12
    }

    private func displayedGraphicsSettings(for gameID: String) -> GraphicsLaunchSettings {
        graphicsSettingsByGame[gameID] ?? GraphicsLaunchSettings()
    }

    private func displayGraphicsSettings(_ settings: GraphicsLaunchSettings, for gameID: String) {
        graphicsSettingsByGame[gameID] = settings
    }

    func loadGraphicsSettings() async {
        guard !Task.isCancelled else { return }
        await waitForGraphicsSettingsSave()
        guard !Task.isCancelled else { return }
        do {
            let data = try await gameRegistry.persistenceStore.readAppData()
            try Task.checkCancellation()
            wineRuntimeVariant = data.wineRuntimeVariant
            graphicsSettingsByGame = data.perGameSettings.mapValues { GraphicsLaunchSettings($0) }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        await loadGraphicsComponents()
    }

    private func graphicsComponentStore() async -> GraphicsComponentStore {
        if let cachedGraphicsComponentStore { return cachedGraphicsComponentStore }
        let directory = await fileSystemRepository.appSupportDirectory()
        if let cachedGraphicsComponentStore { return cachedGraphicsComponentStore }
        let store = GraphicsComponentStore(supportDirectory: directory)
        cachedGraphicsComponentStore = store
        return store
    }

    func loadGraphicsComponents() async {
        guard !Task.isCancelled, !isManagingGraphicsComponents else { return }
        isManagingGraphicsComponents = true
        defer { isManagingGraphicsComponents = false }
        let store = await graphicsComponentStore()
        do {
            try Task.checkCancellation()
            if let bundled = bundledDXMTDirectory {
                bundledDXMTComponent = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
                _ = try await store.prepareDXMT(bundledDirectory: bundled)
            }
            if bundledGPTKComponent == nil, let bundled = bundledGPTKDirectory,
               FileManager.default.fileExists(atPath: bundled.path) {
                bundledGPTKComponent = try await store.ensureBundledGPTKAvailable(bundledDirectory: bundled)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        await refreshGraphicsComponents(from: store)
    }

    private func refreshGraphicsComponents(from store: GraphicsComponentStore) async {
        for backend in GraphicsBackend.allCases {
            // Read current independently: a corrupt inactive version must not
            // hide a successful explicit rollback to the bundled renderer.
            do {
                try Task.checkCancellation()
                let selected = try await store.selected(backend: backend)
                try Task.checkCancellation()
                selectedGraphicsComponents[backend] = selected
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                selectedGraphicsComponents.removeValue(forKey: backend)
                errorMessage = error.localizedDescription
            }
            do {
                try Task.checkCancellation()
                let versions = try await store.installedVersions(backend: backend)
                try Task.checkCancellation()
                graphicsComponentsByBackend[backend] = versions
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                graphicsComponentsByBackend[backend] = selectedGraphicsComponents[backend].map { [$0] } ?? []
                errorMessage = error.localizedDescription
            }
        }
    }

    func importGraphicsComponent(from url: URL, backend: GraphicsBackend) async {
        guard !isManagingGraphicsComponents else { return }
        isImportingGraphicsComponent = true
        isManagingGraphicsComponents = true
        graphicsComponentOperationBackend = backend
        defer {
            isImportingGraphicsComponent = false
            isManagingGraphicsComponents = false
            graphicsComponentOperationBackend = nil
        }
        let store = await graphicsComponentStore()
        do {
            let imported = try await graphicsComponentImporter.importComponent(from: url, backend: backend, store: store)
            await refreshGraphicsComponents(from: store)
            toastCenter.show(L10n.text("组件已导入"), detail: imported.cleanupWarning ?? imported.component.displayName,
                             kind: imported.cleanupWarning == nil ? .success : .warning)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectGraphicsComponent(id: String, backend: GraphicsBackend) async {
        guard !isManagingGraphicsComponents else { return }
        isManagingGraphicsComponents = true
        graphicsComponentOperationBackend = backend
        defer {
            isManagingGraphicsComponents = false
            graphicsComponentOperationBackend = nil
        }
        let store = await graphicsComponentStore()
        do {
            _ = try await store.select(id: id, backend: backend)
            await refreshGraphicsComponents(from: store)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openGraphicsComponentDirectory(backend: GraphicsBackend) {
        guard let component = selectedGraphicsComponents[backend] else { return }
        NSWorkspace.shared.open(component.directoryURL)
    }

    /// Only an explicit refresh requests GitHub; opening Settings stays local.
    func refreshDXMTReleases() async {
        guard !isLoadingDXMTReleases else { return }
        isLoadingDXMTReleases = true
        dxmtReleaseError = nil
        defer { isLoadingDXMTReleases = false }
        do {
            let releases = try await dxmtReleaseService.fetchReleases()
            try Task.checkCancellation()
            dxmtReleases = releases
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            dxmtReleaseError = error.localizedDescription
        }
    }

    /// Owned by the shared model so closing Settings does not cancel a download.
    /// The existing component-operation gate also excludes imports/version changes.
    func downloadDXMTRelease(_ release: DXMTRelease) {
        guard !isManagingGraphicsComponents, dxmtDownloadTask == nil else { return }
        isManagingGraphicsComponents = true
        graphicsComponentOperationBackend = .dxmt
        downloadingDXMTReleaseID = release.id
        dxmtDownloadProgress = nil
        let revision = UUID()
        dxmtDownloadRevision = revision
        dxmtDownloadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.dxmtDownloadRevision = nil
                self.dxmtDownloadTask = nil
                self.downloadingDXMTReleaseID = nil
                self.dxmtDownloadProgress = nil
                self.isManagingGraphicsComponents = false
                self.graphicsComponentOperationBackend = nil
            }
            let store = await self.graphicsComponentStore()
            do {
                // Ensure the tested built-in renderer remains an explicit choice
                // even when the first installed component came from an import.
                if let bundled = self.bundledDXMTDirectory {
                    self.bundledDXMTComponent = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
                }
                try Task.checkCancellation()
                let installed = try await self.dxmtReleaseService.downloadAndInstall(release, store: store) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.dxmtDownloadRevision == revision,
                              self.dxmtDownloadTask?.isCancelled == false else { return }
                        self.dxmtDownloadProgress = progress
                    }
                }
                // A returned component is already committed. A late cancel must
                // not leave the picker showing the previous selection.
                self.selectedGraphicsComponents[.dxmt] = installed
                var versions = self.graphicsComponentsByBackend[.dxmt] ?? []
                if !versions.contains(where: { $0.id == installed.id }) { versions.append(installed) }
                self.graphicsComponentsByBackend[.dxmt] = versions
                await self.refreshGraphicsComponents(from: store)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelDXMTDownload() {
        dxmtDownloadTask?.cancel()
    }

    func applyGraphicsBackend(_ backend: GraphicsBackend, for gameID: String) {
        let previous = displayedGraphicsSettings(for: gameID)
        guard !previous.useDirectX12, backend != previous.backend else { return }
        var updated = previous
        updated.backend = backend
        displayGraphicsSettings(updated, for: gameID)
        saveGraphicsSettings(for: gameID, previous: previous) { settings in
            settings.graphicsBackend = settings.useDirectX12 ? .gptk : backend
        }
    }

    func applyDirectX12(_ enabled: Bool, for gameID: String) {
        let previous = displayedGraphicsSettings(for: gameID)
        guard enabled != previous.useDirectX12 else { return }
        var updated = previous
        updated.backend = .gptk
        updated.useDirectX12 = enabled
        displayGraphicsSettings(updated, for: gameID)
        saveGraphicsSettings(for: gameID, previous: previous) { settings in
            settings.useDirectX12 = enabled
            settings.graphicsBackend = .gptk
        }
    }

    func compatibilityOverrides(for gameID: String) -> GameCompatibilityOverrides {
        displayedGraphicsSettings(for: gameID).compatibilityOverrides
    }

    func applyCompatibility(_ option: GameCompatibilityOption, enabled: Bool, gameType: GameType, for gameID: String) {
        guard let recommended = LaunchCompatibilityEnvironment.profile(for: gameType).recommendation(option) else { return }
        let previous = displayedGraphicsSettings(for: gameID)
        var updated = previous
        let override = enabled == recommended ? nil : enabled
        updated.compatibilityOverrides[option] = override
        displayGraphicsSettings(updated, for: gameID)
        saveGraphicsSettings(for: gameID, previous: previous) { settings in
            settings.compatibilityOverrides[option] = override
        }
    }

    func applyRecommendedCompatibility(for gameID: String) {
        let previous = displayedGraphicsSettings(for: gameID)
        var updated = previous
        updated.compatibilityOverrides = previous.compatibilityOverrides.recommendedKeepingTranslator
        updated.compatibilityDLLReplacementEnabled = true
        displayGraphicsSettings(updated, for: gameID)
        saveGraphicsSettings(for: gameID, previous: previous) { settings in
            settings.compatibilityOverrides = settings.compatibilityOverrides.recommendedKeepingTranslator
            settings.compatibilityDLLReplacementEnabled = true
        }
    }

    func compatibilityDLLReplacementEnabled(for gameID: String) -> Bool {
        displayedGraphicsSettings(for: gameID).compatibilityDLLReplacementEnabled
    }

    func applyCompatibilityDLLReplacement(_ enabled: Bool, for gameID: String) {
        let previous = displayedGraphicsSettings(for: gameID)
        guard enabled != previous.compatibilityDLLReplacementEnabled else { return }
        var updated = previous
        updated.compatibilityDLLReplacementEnabled = enabled
        displayGraphicsSettings(updated, for: gameID)
        saveGraphicsSettings(for: gameID, previous: previous) { settings in
            settings.compatibilityDLLReplacementEnabled = enabled
        }
    }

    /// Wine setup edits a draft so browsing the available versions does not
    /// change launch preferences or start runtime maintenance.
    func loadFirstRunWineSelection() async throws {
        guard firstRunWineSelection == nil else { return }
        let store = gameRegistry.persistenceStore
        await GraphicsSettingsPersistence.flush(store: store, gameID: nil)
        let saved = try await store.readAppData().wineRuntimeVariant
        try Task.checkCancellation()
        guard firstRunWineSelection == nil else { return }
        wineRuntimeVariant = saved
        firstRunWineSelection = saved
    }

    /// Startup reads the committed selection. Verify the same choice before
    /// authorizing a download, including when a previous save failed.
    func confirmFirstRunWineSelection() async throws {
        guard let requested = firstRunWineSelection, requested.isSelectable, requested.isAvailable() else {
            throw WineVersionManager.VersionManagerError.sourceInvalid(L10n.text("请选择可用的 Wine 版本"))
        }
        let store = gameRegistry.persistenceStore
        await GraphicsSettingsPersistence.flush(store: store, gameID: nil)
        try Task.checkCancellation()
        try await store.updateAppData { data in
            data.wineRuntimeVariant = requested
        }
        let saved = try await store.readAppData()
        try Task.checkCancellation()
        guard saved.wineRuntimeVariant == requested, firstRunWineSelection == requested else {
            throw WineVersionManager.VersionManagerError.persistenceFailed(L10n.text("Wine 版本选择未保存，请重试"))
        }
        wineRuntimeVariant = requested
        await wineVersionManager.applyPersistedSelection(requested)
    }

    func applyWineRuntimeVariant(_ variant: WineRuntimeVariant) {
        guard variant.isSelectable, variant.isAvailable(), wineRuntimeVariant != variant else { return }
        let previous = wineRuntimeVariant
        wineRuntimeVariant = variant
        wineVersionRows = wineVersionRows.map { row in
            var updated = row
            updated.isSelected = row.tagName == variant.runtimeTag
            return updated
        }
        let revision = UUID()
        wineRuntimeSaveRevision = revision
        let store = gameRegistry.persistenceStore
        wineRuntimeSaveTask = GraphicsSettingsPersistence.enqueue(store: store, gameID: nil) { [weak self] in
            do {
                try await store.updateAppData { $0.wineRuntimeVariant = variant }
                await self?.wineVersionManager.applyPersistedSelection(variant)
            } catch {
                let saved = try? await store.readAppData()
                if let self, self.wineRuntimeSaveRevision == revision {
                    self.wineRuntimeVariant = saved?.wineRuntimeVariant ?? previous
                    self.wineVersionRows = self.wineVersionRows.map { row in
                        var updated = row
                        updated.isSelected = row.tagName == self.wineRuntimeVariant.runtimeTag
                        return updated
                    }
                    self.errorMessage = error.localizedDescription
                }
            }
        }
        let previousMaintenance = wineRuntimeMaintenanceTask
        previousMaintenance?.cancel()
        let save = wineRuntimeSaveTask
        wineRuntimeMaintenanceTask = Task { [weak self] in
            await previousMaintenance?.value
            await save?.value
            guard let self, !Task.isCancelled, self.wineRuntimeVariant == variant else { return }
            guard !Task.isCancelled else { return }
            await self.refreshWineState()
            await self.wineVersionManager.maintainWineStorage()
        }
    }

    func wineStatus(for variant: WineRuntimeVariant) -> WineStatusText {
        wineStatus
    }

    /// Merge each edit with the committed preferences and reconcile only the latest revision.
    private func saveGraphicsSettings(
        for gameID: String,
        previous: GraphicsLaunchSettings,
        mutate: @escaping @Sendable (inout PerGameSettings) -> Void
    ) {
        let revision = UUID()
        graphicsSaveRevisions[gameID] = revision
        let store = gameRegistry.persistenceStore
        launchSettingsSaveTasks[gameID] = GraphicsSettingsPersistence.enqueue(store: store, gameID: gameID) { [weak self] in
            do {
                let saved = try await store.updateAppData { data in
                    var settings = data.perGameSettings[gameID] ?? PerGameSettings(gameID: gameID)
                    mutate(&settings)
                    settings.graphicsBackend = GraphicsLaunchSettings(settings).backend
                    data.perGameSettings[gameID] = settings
                }
                if let self, self.graphicsSaveRevisions[gameID] == revision,
                   let settings = saved.perGameSettings[gameID] {
                    self.displayGraphicsSettings(GraphicsLaunchSettings(settings), for: gameID)
                }
            } catch {
                guard let self else { return }
                if self.graphicsSaveRevisions[gameID] == revision {
                    let saved = try? await store.readAppData()
                    // Recheck after suspension: an older failure cannot roll back a newer choice.
                    if self.graphicsSaveRevisions[gameID] == revision {
                        let settings = saved?.perGameSettings[gameID]
                        let snapshot = saved == nil ? previous : GraphicsLaunchSettings(settings)
                        self.displayGraphicsSettings(snapshot, for: gameID)
                        self.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    func waitForGraphicsSettingsSave() async {
        await wineRuntimeSaveTask?.value
        for task in launchSettingsSaveTasks.values { await task.value }
    }

    // MARK: - LSFG requests (each game, next launch)

    func lsfgSettings(for gameID: String) -> LSFGSettings {
        lsfgSettingsByGame[gameID] ?? LSFGSettings()
    }

    func loadLSFGSettings() async {
        guard !Task.isCancelled else { return }
        await waitForLSFGSettingsSave()
        guard !Task.isCancelled else { return }
        do {
            let data = try await gameRegistry.persistenceStore.readAppData()
            try Task.checkCancellation()
            lsfgSettingsByGame = data.perGameSettings.mapValues(\.lsfg)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        await refreshLSFGResourceStatus()
    }

    private func refreshLSFGResourceStatus(publishingCommittedSelection: Bool = false) async {
        let revision = UUID()
        lsfgResourceRefreshRevision = revision
        let status = await Task.detached(priority: .utility) {
            let packages = (try? LSFGResources.shaderPackages()) ?? []
            let selectedID = LSFGResources.selectedShaderID()
            let selected = packages.first { $0.id == selectedID }
            let shader = LSFGResources.shaderPackageURL
            return (installed: LSFGResources.isInstalled,
                    imported: FileManager.default.fileExists(atPath: shader.path),
                    version: selected?.version ?? LSFGResources.shaderFileVersion(at: shader),
                    packages: packages, selectedID: selected?.id)
        }.value
        guard (publishingCommittedSelection || !Task.isCancelled), lsfgResourceRefreshRevision == revision else { return }
        lsfgComponentInstalled = status.installed
        lsfgShaderImported = status.imported
        lsfgShaderVersion = status.version
        lsfgShaderPackages = status.packages
        selectedLSFGShaderID = status.selectedID
    }

    func importLSFGShader(from url: URL) async {
        guard !isManagingLSFGShaders else { return }
        isManagingLSFGShaders = true
        isImportingLSFGShader = true
        defer { isImportingLSFGShader = false; isManagingLSFGShaders = false }
        do {
            try await LSFGResources.importShaderPackage(from: url)
            await refreshLSFGResourceStatus(publishingCommittedSelection: true)
            toastCenter.show(L10n.text("组件已导入"), detail: "LSFG", kind: .success)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectLSFGShader(id: String) async {
        guard !isManagingLSFGShaders, id != selectedLSFGShaderID else { return }
        isManagingLSFGShaders = true
        defer { isManagingLSFGShaders = false }
        do {
            try await LSFGResources.selectShaderPackage(id: id)
            await refreshLSFGResourceStatus(publishingCommittedSelection: true)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Update immediately for Toggle bindings, then serialize writes per game.
    /// Each transaction changes only LSFG so unrelated game facts are retained.
    func applyLSFGSettingsChange(for gameID: String, _ mutate: (inout LSFGSettings) -> Void) {
        guard wineRuntimeVariant == .stable else { return }
        let previous = lsfgSettings(for: gameID)
        var updated = previous
        mutate(&updated)
        do { try updated.validated() }
        catch {
            // Disabling must remain a recovery path even if a hand-edited or
            // older snapshot contains parameters that cannot be launched.
            guard !updated.enabled, previous.enabled else {
                errorMessage = error.localizedDescription
                return
            }
            updated = LSFGSettings()
        }
        guard updated != previous else { return }
        lsfgSettingsByGame[gameID] = updated
        let store = gameRegistry.persistenceStore
        lsfgSaveTasks[gameID] = LSFGSettingsPersistence.enqueue(store: store, gameID: gameID) { [weak self, updated] in
            do {
                try await store.updateAppData { data in
                    var settings = data.perGameSettings[gameID] ?? PerGameSettings(gameID: gameID)
                    settings.lsfg = updated
                    data.perGameSettings[gameID] = settings
                }
            } catch {
                guard let self else { return }
                if self.lsfgSettingsByGame[gameID] == updated {
                    let saved = try? await store.readAppData()
                    // Another edit may have arrived while reading the saved value.
                    if self.lsfgSettingsByGame[gameID] == updated {
                        self.lsfgSettingsByGame[gameID] = saved?.perGameSettings[gameID]?.lsfg ?? previous
                    }
                }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Also used before reloading settings, so an in-flight write cannot make
    /// a newly opened settings window briefly display an older preference.
    func waitForLSFGSettingsSave() async {
        for task in lsfgSaveTasks.values { await task.value }
    }

    // MARK: - 游戏运行设置（通用设置页；对照 YAAGL 的全局开关）

    /// 切换 Metal HUD（启动时注入 `MTL_HUD_*`）。
    public func applyMetalHUD(_ isEnabled: Bool) {
        updateGameEnvironmentSettings { $0.metalHUD = isEnabled }
    }

    func applyMetalHUDPreset(_ preset: MetalHUDPreset) {
        updateGameEnvironmentSettings { $0.metalHUDPreset = preset }
    }

    public func applyImmersiveWindow(_ enabled: Bool) {
        updateGameEnvironmentSettings { $0.immersiveWindow = enabled }
    }

    public func applyDLSSCompatibility(_ isEnabled: Bool) {
        updateGameEnvironmentSettings { $0.dlssCompatibility = isEnabled }
    }

    /// 切换 Retina 模式（`RetinaMode`：y = 按设备像素渲染）。
    public func applyRetinaMode(_ isEnabled: Bool) {
        updateGameEnvironmentSettings { $0.retinaMode = isEnabled }
    }

    /// 切换「左 Command 映射为 Control」（`LeftCommandIsCtrl`）。
    public func applyLeftCommandIsCtrl(_ isEnabled: Bool) {
        updateGameEnvironmentSettings { $0.leftCommandIsCtrl = isEnabled }
    }

    /// 同步更新内存状态（`Toggle` 的 setter 返回后立刻读到新值，开关不回弹），
    /// 持久化转后台；失败回滚并报错。与 `applyPerformanceOptionChange` 同一模式。
    private func updateGameEnvironmentSettings(_ mutate: (inout GameEnvironmentSettings) -> Void) {
        guard let previous = loadedGameEnvironmentSettings else { return }
        var updated = previous
        mutate(&updated)
        guard updated != previous else { return }
        loadedGameEnvironmentSettings = updated
        // 显式捕获 manager：`[weak self]` 下不能隐式访问 self 的成员。
        Task { [weak self, wineVersionManager] in
            do {
                try await wineVersionManager.updateGameEnvironmentSettings(updated)
            } catch {
                guard let self else { return }
                // 只有当前值仍是本次写入的值时才回滚，避免覆盖后续修改。
                if self.loadedGameEnvironmentSettings == updated {
                    self.loadedGameEnvironmentSettings = previous
                }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 恢复最近一次版本检查/完整校验任务的投影（应用重启后按钮状态正确）。
    private func restoreCheckTaskProjections() async {
        let tasks = await taskScheduler.allTaskSnapshots().sorted(by: { $0.createdAt < $1.createdAt })
        for task in tasks where task.type == .versionCheck || task.type == .gameRepair || task.type == .integrityVerification {
            guard let gameID = task.gameId else { continue }
            if task.type == .integrityVerification || task.type == .gameRepair || task.context["fileVerification"] == "true" {
                if integrityFeedbackTasks.contains(task.id), !GameDownloadPresentation.isActive(task) {
                    await projectVersionCheck(task)
                } else {
                    projectIntegritySnapshot(task, gameID: gameID)
                }
            } else {
                versionCheckTasks[gameID] = task
            }
        }
    }

    private func restoreGameDownloadProjections() async {
        let tasks = await taskScheduler.allTaskSnapshots().sorted { $0.createdAt < $1.createdAt }
        for task in tasks where task.type == .gameInstall || task.type == .gameUpdate || task.type == .gamePredownload {
            guard let gameID = task.gameId, shouldProjectGameDownload(task, for: gameID) else { continue }
            recordGameDownload(task, for: gameID)
        }
    }

    private func shouldProjectGameDownload(_ task: ScheduledTask, for gameID: String) -> Bool {
        let previous = task.isClientConversion ? clientConversionTasks[gameID] : gameDownloadTasks[gameID]
        return GameDownloadPresentation.shouldProject(task, replacing: previous)
    }

    private func recordGameDownload(_ task: ScheduledTask, for gameID: String) {
        if task.isClientConversion {
            clientConversionTasks[gameID] = task
        } else {
            gameDownloadTasks[gameID] = task
        }
    }

    private func projectGameDownload(_ task: ScheduledTask) async {
        guard let gameID = task.gameId, shouldProjectGameDownload(task, for: gameID) else { return }
        recordGameDownload(task, for: gameID)
        guard !GameDownloadPresentation.isActive(task) else { return }
        managedGames = await gameRegistry.getAllGames()
        if task.state == .completed,
           !GameDownloadPresentation.resultConfirmed(for: task, game: managedGames.first(where: { $0.id == gameID }),
                                                     using: fileSystemRepository) {
            errorMessage = L10n.text(task.isClientConversion
                ? "区服切换任务已结束，但目标区服与安装目录尚未确认。"
                : "游戏下载任务已结束，但安装版本与目录尚未确认。")
        }
    }

    // MARK: - Language

    /// 切换语言
    public func setLanguage(_ code: String) {
        L10n.setLanguage(code)
    }

    // MARK: - Game Library Management

    /// 添加游戏路径
    public func addGamePath(type: GameType, path: String) async {
        do {
            try await gameRegistry.addGame(type: type, installPath: path)
            managedGames = await gameRegistry.getAllGames()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 移除游戏
    public func removeGame(id: String) async {
        do {
            try await gameRegistry.removeGame(id: id)
            managedGames = await gameRegistry.getAllGames()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Logs

    /// 导出日志
    public func exportLogs() async {
        var exportTaskID: ScheduledTaskID?
        do {
            let receipt = try await taskScheduler.enqueueReceipt(type: .logExport, gameId: nil)
            exportTaskID = receipt.taskID
            logExportTask = try await taskScheduler.taskSnapshot(id: receipt.taskID)
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(25))
                let snapshot = try await taskScheduler.taskSnapshot(id: receipt.taskID)
                logExportTask = snapshot
                guard snapshot.state == .completed || snapshot.state == .failed || snapshot.state == .cancelled else {
                    continue
                }
                switch snapshot.state {
                case .completed:
                    logContent = await taskScheduler.logExportResult(for: receipt.taskID) ?? ""
                case .failed:
                    errorMessage = snapshot.error ?? snapshot.recovery ?? L10n.text("日志导出失败")
                case .cancelled:
                    toastCenter.show(snapshot.recovery.map { L10n.text($0) } ?? L10n.text("日志导出已取消"))
                case .pending, .running:
                    break
                }
                return
            }
            if let exportTaskID {
                try? await taskScheduler.cancel(taskId: exportTaskID)
            }
        } catch is CancellationError {
            if let exportTaskID {
                try? await taskScheduler.cancel(taskId: exportTaskID)
            }
            toastCenter.show(L10n.text("日志导出已取消"))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 清除错误
    public func clearError() {
        errorMessage = nil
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

    private func consume(_ progress: TaskProgress) async {
        guard let task = try? await taskScheduler.taskSnapshot(id: progress.taskId) else { return }
        if task.type == .versionCheck || task.type == .gameRepair || task.type == .integrityVerification {
            await projectVersionCheck(task)
            return
        }
        guard task.type == .wineRuntimeSetup else { return }
        let download = progress.phase == L10n.text(task.phaseDescription) ? progress.download : nil
        await project(task, download: download)
    }

    private func consume(_ event: TaskEvent) async {
        if event.snapshot.type == .gameInstall || event.snapshot.type == .gameUpdate || event.snapshot.type == .gamePredownload {
            await projectGameDownload(event.snapshot)
            return
        }
        if event.snapshot.type == .versionCheck || event.snapshot.type == .gameRepair || event.snapshot.type == .integrityVerification {
            await projectVersionCheck(event.snapshot)
            return
        }
        guard event.snapshot.type == .wineRuntimeSetup else { return }
        if lastTaskEventSequence != 0, event.sequence > lastTaskEventSequence + 1,
           let snapshot = try? await taskScheduler.taskSnapshot(id: event.snapshot.id) {
            await project(snapshot)
        }
        lastTaskEventSequence = max(lastTaskEventSequence, event.sequence)
        await project(event.snapshot)
    }

    private func restoreWineTaskProjection() async {
        let tasks = await taskScheduler.allTaskSnapshots().sorted(by: { $0.createdAt > $1.createdAt })
        if let task = tasks.first(where: { $0.type == .wineRuntimeSetup }) {
            await project(task, refreshCatalog: false)
        }
    }

    private func projectVersionCheck(_ task: ScheduledTask) async {
        guard let gameID = task.gameId else { return }
        // Publish the terminal snapshot with its committed Game already visible.
        if task.state == .completed {
            managedGames = await gameRegistry.getAllGames()
        }
        if task.type == .integrityVerification || task.type == .gameRepair || task.context["fileVerification"] == "true" {
            let game = managedGames.first { $0.id == gameID }
            let reportsResult = !GameDownloadPresentation.isActive(task) && integrityFeedbackTasks.remove(task.id) != nil
            if reportsResult, task.type == .integrityVerification, let game,
               let evidence = integrityEvidence(for: task, game: game),
               game.clientRegion != .channel,
               game.type.definition.contentCapabilities.sophonInstall,
               [.installed, .launchFailed, .updateAvailable].contains(game.state),
               !evidence.repairPaths(for: game).isEmpty {
                preparingIntegrityRepairs.insert(gameID)
                projectIntegritySnapshot(task, gameID: gameID)
                if game.location?.scope == .readWrite {
                    Task { [weak self] in
                        await self?.performAutomaticIntegrityRepair(for: gameID, evidence: evidence)
                    }
                } else {
                    integrityRepairAuthorizations.append(.init(
                        gameID: gameID,
                        directory: game.installPath.map { URL(fileURLWithPath: $0, isDirectory: true) },
                        evidence: evidence
                    ))
                }
                return
            }
            projectIntegritySnapshot(task, gameID: gameID)
            if reportsResult { showIntegrityResult(task, game: game) }
        } else {
            // Background checks can finish while any settings page is open.
            // Keep their results with the affected game's details.
            if let prior = versionCheckTasks[gameID],
               prior.createdAt > task.createdAt || (prior.id == task.id && prior.revision > task.revision) { return }
            versionCheckTasks[gameID] = task
        }
    }

    private func integrityEvidence(for task: ScheduledTask, game: Game) -> IntegritySummary? {
        guard task.state == .completed, let summary = game.lastIntegrity, summary.isCurrent(for: game),
              summary.status == task.outcome, summary.checkedAt >= (task.startedAt ?? task.createdAt),
              let endedAt = task.endedAt, summary.checkedAt <= endedAt else { return nil }
        return summary
    }

    private func projectIntegritySnapshot(_ task: ScheduledTask, gameID: String) {
        let previous = integrityCheckTasks[gameID]
        guard GameDownloadPresentation.shouldProject(task, replacing: previous) else { return }
        // A queued cancellation has the same revision as the original acceptance event.
        if previous?.id == task.id, !GameDownloadPresentation.isActive(previous), GameDownloadPresentation.isActive(task) {
            return
        }
        integrityCheckTasks[gameID] = task
    }

    private func showIntegrityResult(_ task: ScheduledTask, game: Game?) {
        let repair = task.type == .gameRepair
        let failureTitle = L10n.text(repair ? "修复失败" : "校验失败")
        let cancelledTitle = L10n.text(repair ? "修复已取消" : "校验已取消")
        let gameName = game?.type.displayName

        switch task.state {
        case .pending, .running: break
        case .cancelled:
            toastCenter.show(cancelledTitle, detail: gameName)
        case .failed:
            let error = task.error.map { L10n.text($0) }
            let recovery = task.recovery.map { L10n.text($0) }
            let detail = [error, recovery == error ? nil : recovery].compactMap { $0 }.joined(separator: "\n")
            if task.phaseDescription == "任务结果无法持久化" {
                errorMessage = detail.isEmpty ? failureTitle : detail
            } else {
                toastCenter.show(failureTitle, detail: detail.isEmpty ? gameName : detail, kind: .error)
            }
        case .completed:
            let summary = game.flatMap { integrityEvidence(for: task, game: $0) }
            switch task.outcome.flatMap(FileIntegrityVerifier.VerificationStatus.init(rawValue:)) {
            case .passed:
                let title = repair ? L10n.text("游戏文件已修复") : summary.map {
                    L10n.text("清单校验通过：%@ 个文件全部一致", String($0.verifiedFiles))
                } ?? L10n.text("完整性校验通过")
                toastCenter.show(title, detail: gameName, kind: .success)
            case .failed:
                let count = summary.map { $0.missingFiles.count + $0.corruptedFiles.count + ($0.errors?.count ?? 0) } ?? 0
                let mismatch = count > 0 ? L10n.text("清单校验发现 %@ 项不一致", String(count)) : nil
                let gameMustExit = game.map { [.running, .launching].contains($0.state) } ?? false
                let detail = gameMustExit && count > 0 ? L10n.text("请退出游戏后再修复文件") : gameName
                toastCenter.show(repair ? failureTitle : mismatch ?? failureTitle,
                                 detail: repair ? mismatch ?? detail : detail, kind: .warning)
            case .unsupported:
                let detail = summary?.errors?.first.map { L10n.text($0) }
                    ?? L10n.text("当前版本没有可用的完整性校验清单")
                toastCenter.show(repair ? failureTitle : L10n.text("无法校验游戏文件"), detail: detail, kind: .warning)
            case .cancelled:
                toastCenter.show(cancelledTitle, detail: gameName)
            case nil:
                toastCenter.show(L10n.text(task.phaseDescription), detail: gameName)
            }
        }
    }

    private func project(_ task: ScheduledTask, refreshCatalog: Bool = true, download: TaskDownloadProgress? = nil) async {
        _ = refreshCatalog
        if let existing = wineDownloadTask {
            if existing.id == task.id {
                guard existing.revision <= task.revision else { return }
            } else {
                guard existing.createdAt <= task.createdAt else { return }
            }
        }
        let previous = wineDownloadTask?.id == task.id && downloadProgress?.phase == L10n.text(task.phaseDescription)
            ? downloadProgress : nil
        wineDownloadTask = task
        switch task.state {
        case .pending, .running:
            activeWineDownloadTag = task.context["runtimeIdentity"] ?? WineVersionManager.fixedRuntimeTag
            downloadProgress = WineDownloadProgress(
                phase: task.phaseDescription,
                progress: task.progress,
                bytesReceived: download?.bytesReceived ?? previous?.bytesReceived,
                totalBytes: download?.totalBytes ?? previous?.totalBytes,
                speed: download?.speed ?? previous?.speed
            )
        case .completed:
            guard ["runtimePairReady", "wineInstalled", "experimentalRuntimeReady"].contains(task.outcome ?? "") else {
                wineRecoveryDetail = "Wine 任务缺少已安装结果"
                errorMessage = wineRecoveryRequired
                activeWineDownloadTag = nil
                downloadProgress = nil
                return
            }
            activeWineDownloadTag = nil
            downloadProgress = nil
            wineRecoveryDetail = nil
            await refreshWineState()
        case .cancelled:
            activeWineDownloadTag = nil
            downloadProgress = nil
            if task.outcome == "cleanupVerified" {
                wineRecoveryDetail = nil
            } else {
                wineRecoveryDetail = task.recovery ?? "Wine 取消清理未确认"
                errorMessage = wineRecoveryRequired
            }
        case .failed:
            activeWineDownloadTag = nil
            downloadProgress = nil
            wineRecoveryDetail = task.recovery
            errorMessage = task.error.map { L10n.text($0) } ?? L10n.text("Wine 下载未完成")
        }
    }

    // MARK: - 性能选项（每游戏）

    /// 加载三款游戏的性能选项投影。
    public func loadPerformanceOptions() async {
        var options: [String: [PerformanceOption]] = [:]
        for game in managedGames {
            options[game.id] = performanceOptionManager.getOptions(for: game.id)
        }
        performanceOptions = options
    }

    public func options(for gameID: String) -> [PerformanceOption] {
        performanceOptions[gameID] ?? []
    }

    /// 单个选项的当前快照（含参数值）。
    public func performanceOption(gameID: String, optionID: String) -> PerformanceOption? {
        options(for: gameID).first { $0.id == optionID }
    }

    public func setPerformanceOption(gameID: String, optionID: String, enabled: Bool) async {
        do {
            try await performanceOptionManager.setOption(
                gameId: gameID,
                optionId: optionID,
                enabled: enabled
            )
            performanceOptions[gameID] = performanceOptionManager.getOptions(for: gameID)
        } catch {
            // 失败时回滚乐观应用的内存状态，界面开关回到真实值。
            performanceOptions[gameID] = performanceOptionManager.getOptions(for: gameID)
            errorMessage = error.localizedDescription
        }
    }

    /// 同步应用开关状态并返回是否被接受。
    ///
    /// SwiftUI 的 `Toggle` 在 setter 返回后会立刻重新读取绑定值：若状态要等
    /// `Task` 里的异步持久化才更新，开关会先弹回原位。因此这里同步写入内存
    /// 状态（界面立即停在正确位置），持久化在后台进行，失败再回滚。
    @discardableResult
    public func applyPerformanceOptionChange(
        gameID: String,
        optionID: String,
        enabled: Bool
    ) -> Bool {
        var options = performanceOptionManager.getOptions(for: gameID)
        guard let index = options.firstIndex(where: { $0.id == optionID }) else {
            return false
        }
        let previous = options[index].isEnabled
        guard previous != enabled else { return true }
        options[index].isEnabled = enabled
        performanceOptions[gameID] = options
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performanceOptionManager.setOption(
                    gameId: gameID,
                    optionId: optionID,
                    enabled: enabled
                )
                self.performanceOptions[gameID] = self.performanceOptionManager.getOptions(for: gameID)
            } catch {
                // 持久化失败：回滚内存状态并报告，避免界面显示未保存的开关。
                var reverted = self.performanceOptionManager.getOptions(for: gameID)
                if let index = reverted.firstIndex(where: { $0.id == optionID }) {
                    reverted[index].isEnabled = previous
                }
                self.performanceOptions[gameID] = reverted
                self.errorMessage = error.localizedDescription
            }
        }
        return true
    }

    /// 更新选项参数（如 MetalFX 空间缩放系数）。非法输入由领域层拒绝并回报。
    public func setPerformanceOptionValue(gameID: String, optionID: String, value: String) async {
        do {
            try await performanceOptionManager.setValue(
                gameId: gameID,
                optionId: optionID,
                value: value
            )
            performanceOptions[gameID] = performanceOptionManager.getOptions(for: gameID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 报告无法解析的选项参数输入（视图层已回落到已保存值）。
    public func reportInvalidPerformanceParameter(optionName: String, rawValue: String) {
        let shown = rawValue.isEmpty ? L10n.text("空") : rawValue
        toastCenter.show(L10n.text("「%@」的参数「%@」不是数字：请输入 1.0–2.0 之间的值", optionName, shown), kind: .warning)
    }

    /// 报告被夹取到合法区间的参数输入（视图层已显示实际生效值）。
    public func reportParameterClamped(optionName: String, appliedValue: String) {
        toastCenter.show(L10n.text("「%@」的参数超出 1.0–2.0，已按 %@ 生效", optionName, appliedValue))
    }

    // MARK: - 校验文件完整性（手动入口）

    /// 排入逐文件 MD5 完整校验（耗时数分钟；不阻塞启动与媒体加载）。
    public func verifyGameFiles(for gameID: String) async {
        guard managedGames.contains(where: { $0.id == gameID }) else {
            errorMessage = L10n.text("游戏尚未定位，无法校验文件")
            return
        }
        guard !isVerifyingFiles(for: gameID), integritySubmissions.insert(gameID).inserted else { return }
        defer { integritySubmissions.remove(gameID) }
        do {
            let receipt = try await taskScheduler.enqueueReceipt(
                type: .integrityVerification,
                gameId: gameID
            )
            try await observeIntegrityReceipt(receipt)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func repairGameFiles(for gameID: String, selectedDirectory: URL? = nil) async {
        guard !isVerifyingFiles(for: gameID), integritySubmissions.insert(gameID).inserted else { return }
        defer { integritySubmissions.remove(gameID) }
        do {
            try await enqueueIntegrityRepair(for: gameID, selectedDirectory: selectedDirectory)
        } catch { errorMessage = error.localizedDescription }
    }

    func completeIntegrityRepairAuthorization(_ request: IntegrityRepairAuthorizationRequest, directory: URL?) async {
        guard integrityRepairAuthorization?.id == request.id else { return }
        integrityRepairAuthorizations.removeFirst()
        guard let directory else {
            preparingIntegrityRepairs.remove(request.gameID)
            toastCenter.show(L10n.text("修复已取消"), detail: L10n.text("游戏目录没有写入授权"))
            return
        }
        await performAutomaticIntegrityRepair(for: request.gameID, evidence: request.evidence, selectedDirectory: directory)
    }

    func isPreparingIntegrityRepair(for gameID: String) -> Bool {
        preparingIntegrityRepairs.contains(gameID)
    }

    private func performAutomaticIntegrityRepair(for gameID: String, evidence: IntegritySummary,
                                                 selectedDirectory: URL? = nil) async {
        defer { preparingIntegrityRepairs.remove(gameID) }
        do {
            guard let game = await gameRegistry.getGame(by: gameID), game.lastIntegrity == evidence,
                  !evidence.repairPaths(for: game).isEmpty else {
                throw TaskScheduler.SchedulerError.invalidRequest(L10n.text("游戏版本或目录已变化，请重新校验"))
            }
            try await enqueueIntegrityRepair(for: gameID, selectedDirectory: selectedDirectory)
        } catch {
            toastCenter.show(L10n.text("修复失败"), detail: error.localizedDescription, kind: .error)
        }
    }

    private func enqueueIntegrityRepair(for gameID: String, selectedDirectory: URL?) async throws {
        if await gameRegistry.getGame(by: gameID)?.clientRegion == .channel {
            throw TaskScheduler.SchedulerError.invalidRequest(L10n.text("请通过对应的 B 服启动器修复文件"))
        }
        var context: [String: String] = [:]
        if let url = selectedDirectory {
            guard let selectedAccess = SecurityScopedURLAccess(url: url) else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("游戏目录没有写入授权"))
            }
            defer { selectedAccess.stop() }
            let location = try fileSystemRepository.makeGameLocation(gameID: gameID, for: url, scope: .readWrite)
            context["repairWriteBookmark"] = location.bookmarkData?.base64EncodedString()
        }
        let receipt = try await taskScheduler.enqueueReceipt(type: .gameRepair, gameId: gameID, context: context)
        try await observeIntegrityReceipt(receipt)
    }

    private func observeIntegrityReceipt(_ receipt: TaskReceipt) async throws {
        integrityFeedbackTasks.insert(receipt.taskID)
        do {
            await projectVersionCheck(try await taskScheduler.taskSnapshot(id: receipt.taskID))
        } catch {
            integrityFeedbackTasks.remove(receipt.taskID)
            throw error
        }
    }

    public func cancelIntegrityTask(for gameID: String) async {
        guard let task = integrityCheckTasks[gameID], task.state == .pending || task.state == .running else { return }
        do { try await taskScheduler.cancel(taskId: task.id) }
        catch { errorMessage = error.localizedDescription }
    }

    public func isVerifyingFiles(for gameID: String) -> Bool {
        isPreparingIntegrityRepair(for: gameID) || GameDownloadPresentation.isActive(integrityCheckTasks[gameID])
    }

    // MARK: - 打开目录（快速操作）

    public func openGameDirectory(for gameID: String) {
        guard let game = managedGames.first(where: { $0.id == gameID }),
              let path = game.installPath, !path.isEmpty else {
            errorMessage = L10n.text("游戏尚未定位")
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Resolve the authorized installation rather than the display-only path.
    /// Finder gets the existing folder while the game's access scope is held.
    public func openGameScreenshotDirectory(for gameID: String) async {
        do {
            try Task.checkCancellation()
            guard let game = await gameRegistry.getGame(by: gameID),
                  let location = game.location, location.bookmarkData != nil else {
                errorMessage = L10n.text("游戏尚未定位，请先定位游戏后再打开截图目录。")
                return
            }
            try Task.checkCancellation()
            let access = try fileSystemRepository.acquireSecurityScopedAccess(location)
            defer { access.stop() }
            let directoryName = game.type.definition.screenshotDirectoryName
            let screenshots = access.url.appendingPathComponent(directoryName, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: screenshots.path, isDirectory: &isDirectory) else {
                toastCenter.show(L10n.text("截图目录尚未生成，请先在游戏内保存截图。"))
                return
            }
            guard isDirectory.boolValue else {
                errorMessage = L10n.text("无法打开截图目录：%@ 路径不是文件夹。", directoryName)
                return
            }
            if access.resolvedLocation.requiresPersistenceUpdate(from: location) {
                try await gameRegistry.updateResolvedLocation(id: gameID, location: access.resolvedLocation)
                managedGames = await gameRegistry.getAllGames()
            }
            try Task.checkCancellation()
            if !screenshotDirectoryOpener(screenshots) {
                toastCenter.show(L10n.text("无法在访达中打开截图目录，请稍后重试。"), kind: .warning)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = L10n.text("无法打开截图目录：%@", error.localizedDescription)
        }
    }

    public func openDataDirectory() async {
        let url = await fileSystemRepository.appSupportDirectory()
        NSWorkspace.shared.open(url)
    }

    public func openLogsDirectory() async {
        let url = await fileSystemRepository.logDirectory()
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

}
