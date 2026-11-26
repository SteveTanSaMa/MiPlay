//
//  MainWindowScene.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import SwiftUI
import UniformTypeIdentifiers

// Source: UI Design → Screen Inventory → 主界面
// Source: ADR 020 — 主窗口简化（移除 GameInformationView、设置 overlay、详情 sheet）

/// 主窗口场景。MiPlay 的核心交互场景。
struct MainWindowScene: Scene {
    let libraryViewModel: LibraryViewModel
    let newsProvider: HoYoPlayNewsProvider
    let newsImageCache: NewsBannerImageCache
    let isUnitTestHost: Bool
    let registerWindow: (NSWindow) -> Void

    var body: some Scene {
        WindowGroup(id: "main") {
            Group {
                if isUnitTestHost {
                    Color.clear
                } else {
                    MainWindowContentView(
                        libraryViewModel: libraryViewModel,
                        newsProvider: newsProvider,
                        newsImageCache: newsImageCache
                    )
                }
            }
            .frame(width: 1280, height: 688)
            .background(WindowRegistrar(registerWindow: registerWindow))
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 688)
        // Source: UI-9 — 窗口固定不可缩放
        .windowResizability(.contentSize)

    }
}

/// 主窗口内容视图
struct MainWindowContentView: View {
    private static let controlsInsets = EdgeInsets(top: 0, leading: 30, bottom: 48, trailing: 30)

    // Source: Code Review → CR-3 — @State 语义误用
    let libraryViewModel: LibraryViewModel
    let newsProvider: HoYoPlayNewsProvider
    let newsImageCache: NewsBannerImageCache
    /// 游戏库为空时默认选中的占位游戏类型
    // Source: UI Design → UI-11/UI-12 — 材质按钮 + hover 效果
    @AppStorage("showGameNews") private var showGameNews = true
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedPlaceholderType: GameType? = .genshinImpact
    @State private var isMainlandConfirmationPresented = false
    @State private var mainlandUpdateGame: Game?
    @State private var isConfirmingDownloadResume = false
    @State private var isConfirmingPredownload = false
    @State private var isAppActive = false
    @State private var waitsForStartupIntro: Bool
    @State private var recoveryDirectoryRequest: Game?
    @State private var isChoosingRecoveryDirectory = false

    init(libraryViewModel: LibraryViewModel, newsProvider: HoYoPlayNewsProvider, newsImageCache: NewsBannerImageCache) {
        self.libraryViewModel = libraryViewModel
        self.newsProvider = newsProvider
        self.newsImageCache = newsImageCache
        _waitsForStartupIntro = State(initialValue: libraryViewModel.isPreparingStartup)
    }

    private var showsStartup: Bool {
        libraryViewModel.isPreparingStartup || waitsForStartupIntro
    }

    private var shouldMonitorPredownloads: Bool {
        isAppActive && libraryViewModel.isInitialized
    }

    private var predownloadOffers: [String: String] {
        guard !showsStartup else { return [:] }
        return libraryViewModel.unstartedPredownloadVersions
    }

    private var predownloadNotices: [String: String] {
        shouldMonitorPredownloads && appearsActive ? predownloadOffers : [:]
    }

    /// 当前有效的游戏类型（真实游戏优先，否则用占位选择）
    private var effectiveGameType: GameType? {
        if let game = libraryViewModel.selectedGame {
            return game.type
        }
        if let id = libraryViewModel.selectedGameId, let type = GameType(rawValue: id) {
            return type
        }
        return selectedPlaceholderType
    }

    private var effectivePrimaryButtonState: LibraryViewModel.PrimaryButtonState {
        libraryViewModel.primaryButtonState(placeholder: effectiveGameType)
    }

    private var installationMenuType: GameType? {
        guard libraryViewModel.selectedGame == nil || libraryViewModel.selectedGame?.state == .notInstalled,
              effectivePrimaryButtonState.action == .locate else {
            return nil
        }
        return effectiveGameType
    }

    private var selectedDownloadTask: ScheduledTask? {
        guard let game = libraryViewModel.selectedGame else { return nil }
        return libraryViewModel.gameDownloadTasks[game.id]
    }

    private var selectedDownloadMeter: GameDownloadMeterPresentation? {
        guard let task = selectedDownloadTask, let gameID = task.gameId else { return nil }
        let tick = libraryViewModel.gameDownloadProgress[gameID]
        guard GameDownloadMeterPresentation.isTransferring(task, tick: tick) else { return nil }
        return .init(task: task, tick: tick)
    }

    private var primaryProgressDetails: OperationProgressPresentation? {
        let state = effectivePrimaryButtonState
        guard state.isLoading,
              let progress = libraryViewModel.primaryOperationProgress,
              progress.title != state.label || progress.fraction != nil ||
              progress.context != nil || progress.detail != nil else { return nil }
        return progress
    }

    private var completedPredownloadVersion: String? {
        guard let game = libraryViewModel.selectedGame,
              let task = libraryViewModel.gameDownloadTasks[game.id], task.type == .gamePredownload,
              let version = libraryViewModel.availablePredownloadVersion(for: game.id),
              task.context["predownloadVersion"] == version,
              GameDownloadPresentation.resultConfirmed(for: task, game: game) else { return nil }
        return version
    }

    var body: some View {
        windowContent
            .task { await libraryViewModel.initialize() }
            .task(id: shouldMonitorPredownloads) {
                guard shouldMonitorPredownloads else { return }
                await libraryViewModel.pollPredownloadAvailability()
            }
            .onAppear { isAppActive = NSApp.isActive }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                isAppActive = true
                Task { await libraryViewModel.refreshUpdatesOnActivation() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                isAppActive = false
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                guard NSApp.isActive else { return }
                Task { await libraryViewModel.refreshUpdatesOnActivation() }
            }
            .onChange(of: predownloadNotices, initial: true) { _, offers in
                guard !offers.isEmpty else { return }
                libraryViewModel.announcePredownloadOffers()
            }
            .confirmationDialog(
                L10n.text("确认国服客户端"), isPresented: $isMainlandConfirmationPresented,
                titleVisibility: .visible, presenting: mainlandUpdateGame
            ) { game in
                Button(isConfirmingPredownload ? L10n.text("确认是国服，继续预下载") : L10n.text("确认是国服，继续更新")) {
                    Task {
                        if isConfirmingDownloadResume {
                            await libraryViewModel.resumeGameDownload(for: game.id, confirmedMainland: true,
                                                                     confirmedLocationBookmark: game.location?.bookmarkData)
                        } else if isConfirmingPredownload {
                            await libraryViewModel.startPredownload(for: game.id, confirmedMainland: true,
                                                                   confirmedLocationBookmark: game.location?.bookmarkData)
                        } else {
                            await libraryViewModel.updateGame(game: game, confirmedMainland: true,
                                                              confirmedLocationBookmark: game.location?.bookmarkData)
                        }
                    }
                }
                Button(L10n.text("取消"), role: .cancel) {}
            } message: { target in
                if isConfirmingPredownload {
                    Text(L10n.text("目标目录：%@\n\n此游戏目录的区服尚未确认。预下载会使用国服资源并写入独立缓存，请仅在确认这是国服官方客户端时继续。", target.installPath ?? L10n.text("路径未知")))
                } else {
                    Text(L10n.text("目标目录：%@\n\n此游戏目录的区服尚未确认。继续将使用国服官方资源更新；如果此目录属于国际服，可能覆盖为国服文件。请仅在确认这是国服官方客户端时继续。", target.installPath ?? L10n.text("路径未知")))
                }
            }
            .fileImporter(isPresented: $isChoosingRecoveryDirectory, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                let request = recoveryDirectoryRequest
                recoveryDirectoryRequest = nil
                if let request, let directory = try? result.get().first {
                    Task { await libraryViewModel.reauthorizeGameDirectory(request, selectedURL: directory) }
                }
            } onCancellation: {
                recoveryDirectoryRequest = nil
            }
            .fileDialogDefaultDirectory(recoveryDirectoryRequest?.installPath.map {
                URL(fileURLWithPath: $0, isDirectory: true).deletingLastPathComponent()
            })
            .fileDialogMessage(Text(L10n.text("请选择当前游戏的安装目录")))
            .environment(\.locale, L10n.locale)
    }

    // MARK: - Main Layout

    private var windowContent: some View {
        ZStack {
            if showsStartup {
                LauncherStartupView(lines: libraryViewModel.startupLogLines,
                                    isReady: !libraryViewModel.isPreparingStartup,
                                    failure: libraryViewModel.startupFailureDetail,
                                    progress: libraryViewModel.startupOperationProgress,
                                    onIntroFinished: { waitsForStartupIntro = false }) {
                    Task { await libraryViewModel.retryStartupPreparation() }
                }
                .transition(.opacity)
                .zIndex(1)
            } else {
                mainContent
                    .modifier(AdaptiveBackgroundStyle(
                        media: effectiveGameType.flatMap { libraryViewModel.backgroundMedia[$0] },
                        availableMedia: Array(libraryViewModel.backgroundMedia.values)
                    ))
                    .transition(.identity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.38), value: showsStartup)
        .alert(L10n.text("错误"), isPresented: .init(
            get: { !showsStartup && libraryViewModel.errorMessage != nil },
            set: { if !$0 { libraryViewModel.clearError() } }
        )) {
            Button(L10n.text("确定")) { libraryViewModel.clearError() }
        } message: {
            Text(libraryViewModel.errorMessage ?? "")
        }
        .toastPresenter(libraryViewModel.toastCenter, alignment: .topTrailing,
                        insets: EdgeInsets(top: 36, leading: 0, bottom: 0, trailing: Self.controlsInsets.trailing))
    }

    /// 主内容区域：导航栏在左下角，内容居中
    private var mainContent: some View {
        ZStack {
            // 沉浸式背景
            // Source: UI/UX Review → UX-16 — 视图切换动画
            BackgroundView(
                gameType: effectiveGameType,
                media: libraryViewModel.backgroundMedia
            )
            .accessibilityHidden(true)

            // 前景内容
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    Spacer()

                    // 底部区域：左侧导航栏 + 中央操作按钮
                    GlassEffectContainer(spacing: 8) {
                        HStack(alignment: .bottom) {
                            // 左下角：游戏选择栏
                            GameSelectionRailView(
                                games: libraryViewModel.games,
                                selectedId: Binding(
                                    get: { libraryViewModel.selectedGameId },
                                    set: { newId in if let id = newId { libraryViewModel.selectGame(id: id) } }
                                ),
                                selectedPlaceholderType: $selectedPlaceholderType,
                                gameOrder: Binding(
                                    get: { libraryViewModel.gameRailOrder },
                                    set: { libraryViewModel.setGameRailOrder($0) }
                                ),
                                onPreload: { gameType in
                                    Task { await libraryViewModel.preloadMedia(for: gameType.rawValue) }
                                },
                                iconURLs: libraryViewModel.gameIconURLs,
                                availablePredownloadVersions: predownloadOffers
                            )
                            .frame(width: 76)

                            if showGameNews, let game = effectiveGameType {
                                GameNewsPanel(game: game, provider: newsProvider, imageCache: newsImageCache)
                                    .frame(width: min(340, geometry.size.width * 0.27))
                                    .padding(.leading, 18)
                            }

                            Spacer()

                            launcherActions
                        }
                    }
                    .padding(Self.controlsInsets)
                }
            }
        }
    }

    private var launcherActions: some View {
        let progress = primaryProgressDetails
        return VStack(alignment: .trailing, spacing: 12) {
            downloadActivity
            if let progress {
                OperationProgressView(progress, usesBackgroundPalette: true,
                                      target: effectiveGameType?.displayName,
                                      presentation: .launcherCard)
                    .modifier(LauncherProgressSurface())
            }
            HStack(alignment: .bottom, spacing: 10) {
                downloadControls
                if let type = installationMenuType {
                    GameInstallationMenu(
                        canDownload: libraryViewModel.canInstallGame(for: type.rawValue),
                        download: { chooseInstallationDirectory(for: type) },
                        locate: { locateGame(type: type) }
                    )
                } else {
                    PrimaryActionButton(
                        state: effectivePrimaryButtonState,
                        detail: progress == nil ? libraryViewModel.primaryDetail : nil,
                        action: activatePrimaryAction
                    )
                    .contextMenu {
                        if effectivePrimaryButtonState.action == .resumeDownload, let type = effectiveGameType {
                            Button(L10n.text("选择安装目录")) { chooseInstallationDirectory(for: type) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var downloadActivity: some View {
        if let game = libraryViewModel.selectedGame, let task = selectedDownloadTask, let meter = selectedDownloadMeter {
            LauncherDownloadProgress(download: meter, gameName: game.type.displayName,
                                     control: downloadPauseControl(for: task, game: game))
        }
    }

    private func downloadPauseControl(for task: ScheduledTask, game: Game) -> LauncherDownloadProgress.Control? {
        guard GameDownloadPresentation.canPause(task) else { return nil }
        let label = task.type == .gamePredownload ? L10n.text("暂停预下载") : GameDownloadPresentation.pauseButtonLabel(for: task)
        return .init(symbol: "pause.fill", label: label) {
            Task {
                guard libraryViewModel.selectedGameId == game.id,
                      libraryViewModel.gameDownloadTasks[game.id]?.id == task.id else { return }
                await libraryViewModel.cancelGameDownload(for: game.id)
            }
        }
    }

    @ViewBuilder
    private var downloadControls: some View {
        if let game = libraryViewModel.selectedGame {
            let task = selectedDownloadTask
            let size = CGSize(width: 168, height: LauncherControlMetrics.actionSize.height)
            if let task, GameDownloadPresentation.isActive(task) {
                if selectedDownloadMeter == nil, let pause = downloadPauseControl(for: task, game: game) {
                    Button(action: pause.perform) {
                        LauncherActionLabel(title: pause.label, symbol: pause.symbol)
                    }
                    .buttonStyle(LauncherGlassButtonStyle(size: size))
                    .focusEffectDisabled()
                    .help(L10n.text(task.phaseDescription))
                }
            } else {
                let canResume = libraryViewModel.canResumeGameDownload(for: game.id)
                if let task, canResume, effectivePrimaryButtonState.action != .resumeDownload,
                   !(effectivePrimaryButtonState.action == .recoverGame && task.type == .gameUpdate) {
                    PrimaryActionButton(state: .enabled(label: GameDownloadPresentation.resumeButtonLabel(for: task), action: .resumeDownload),
                                        detail: libraryViewModel.downloadDetail(for: task), size: size) {
                        requestDownloadResume(for: game)
                    }
                }
                if libraryViewModel.canStartGameUpdate(for: game.id), !(canResume && task?.type == .gameUpdate) {
                    PrimaryActionButton(state: .enabled(label: L10n.text("下载更新"), action: .update), size: size) {
                        requestUpdate(for: game)
                    }
                }
                if let version = libraryViewModel.availablePredownloadVersion(for: game.id),
                   libraryViewModel.canStartPredownload(for: game.id), !(canResume && task?.type == .gamePredownload) {
                    let completed = completedPredownloadVersion == version
                    PrimaryActionButton(
                        state: .enabled(label: completed ? L10n.text("重新预下载") : L10n.text("预下载 %@", version),
                                        action: .predownload),
                        detail: completed ? L10n.text("上次预下载完成（%@）", version)
                            : L10n.text("游玩时可下载官方预更新包，正式更新时再应用"),
                        size: size
                    ) {
                        requestPredownload(for: game)
                    }
                }
            }
        }
    }

    private func activatePrimaryAction() {
        guard let action = effectivePrimaryButtonState.action else { return }
        if action == .locate {
            if let type = effectiveGameType { locateGame(type: type) }
        } else if action == .reauthorizeDirectory, let game = libraryViewModel.selectedGame {
            recoveryDirectoryRequest = game
            isChoosingRecoveryDirectory = true
        } else if action == .chooseInstallationDirectory {
            if let type = effectiveGameType { chooseInstallationDirectory(for: type) }
        } else {
            let selection = libraryViewModel.selectedGameId
            Task {
                guard libraryViewModel.selectedGameId == selection, libraryViewModel.primaryButtonState.action == action else { return }
                await libraryViewModel.performPrimaryAction(requestUpdateDirectory: chooseUpdateDirectory)
            }
        }
    }

    private func requestUpdate(for game: Game) {
        if GameDownloadPresentation.mainlandEligibility(for: game) == .requiresConfirmation {
            mainlandUpdateGame = game
            isConfirmingDownloadResume = false
            isConfirmingPredownload = false
            isMainlandConfirmationPresented = true
        } else {
            Task { await libraryViewModel.updateGame(game: game) }
        }
    }

    private func requestDownloadResume(for game: Game) {
        let type = libraryViewModel.gameDownloadTasks[game.id]?.type
        if type == .gameUpdate, game.state == .gameUpdating {
            Task { await libraryViewModel.recoverGameFiles(for: game.id, requestUpdateDirectory: chooseUpdateDirectory) }
            return
        }
        if (type == .gameUpdate || type == .gamePredownload),
           GameDownloadPresentation.mainlandEligibility(for: game) == .requiresConfirmation {
            mainlandUpdateGame = game
            isConfirmingDownloadResume = true
            isConfirmingPredownload = type == .gamePredownload
            isMainlandConfirmationPresented = true
        } else {
            Task { await libraryViewModel.resumeGameDownload(for: game.id) }
        }
    }

    private func chooseUpdateDirectory(for game: Game) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.text("继续更新")
        panel.message = L10n.text("请选择「%@」的原安装目录，选好后将自动继续更新。", game.type.displayName)
        if let path = game.installPath {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        return await withCheckedContinuation { continuation in
            let completion: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    private func requestPredownload(for game: Game) {
        if GameDownloadPresentation.mainlandEligibility(for: game) == .requiresConfirmation {
            mainlandUpdateGame = game
            isConfirmingDownloadResume = false
            isConfirmingPredownload = true
            isMainlandConfirmationPresented = true
        } else {
            Task { await libraryViewModel.startPredownload(for: game.id) }
        }
    }

    private func chooseInstallationDirectory(for type: GameType) {
        guard libraryViewModel.canInstallGame(for: type.rawValue) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.text("选择安装目录")
        panel.message = L10n.text("选择用于安装「%@」国服的专用空文件夹，或此前中断下载的目录。", type.displayName)
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await libraryViewModel.installGame(type: type, selectedURL: url) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func canChooseExistingGameDirectory(for type: GameType) -> Bool {
        effectiveGameType == type && effectivePrimaryButtonState.action == .locate
    }

    /// 定位游戏：弹 NSOpenPanel 选择游戏安装目录，跳过类型选择界面。
    private func locateGame(type: GameType) {
        // 菜单打开后任务状态仍可能变化，执行前再次验证可操作状态。
        guard canChooseExistingGameDirectory(for: type) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = L10n.text("选择 %@ 的游戏安装目录", type.displayName)

        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url, canChooseExistingGameDirectory(for: type) else { return }
            Task { await libraryViewModel.locateGame(type: type, selectedURL: url) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}
