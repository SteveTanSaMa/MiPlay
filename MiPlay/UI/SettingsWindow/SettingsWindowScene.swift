//
//  SettingsWindowScene.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Source: ADR 020 — 设置独立窗口
// Source: UI Design → Screen Inventory → 设置
// Source: UI Design → 组件树 → SettingsWindow

/// 设置窗口内容。由 UtilityWindow 承载，接收键盘焦点但不接管主窗口身份。
struct SettingsWindowScene: View {
    let settingsViewModel: SettingsViewModel
    let gameIconURLs: [GameType: URL]
    let registerWindow: (NSWindow) -> Void
    @State private var selectedSidebarItem: SettingsSidebarItem = .general
    @State private var integrityAuthorization: SettingsViewModel.IntegrityRepairAuthorizationRequest?
    @State private var selectingIntegrityDirectory = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $selectedSidebarItem, gameIconURLs: gameIconURLs)
                .frame(width: 240)

            SettingsDetailView(
                settingsViewModel: settingsViewModel,
                selectedItem: selectedSidebarItem
            )
            .frame(width: 560)
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .task { await settingsViewModel.loadSettings() }
        // Expand the flexible panes before fixing the content size, so the
        // unified titlebar's safe area does not leave an empty bottom strip.
        .ignoresSafeArea(.container, edges: .top)
        .frame(width: 800, height: 448)
        .background(SettingsWindowChrome())
        .background(SettingsWindowPositioner())
        // 用户指令：点击主窗口时要能关闭设置窗口 —— 这里把本窗口注册给 AppDelegate。
        .background(WindowRegistrar(registerWindow: registerWindow))
        .alert(L10n.text("无法完成操作"), isPresented: .init(
            get: { settingsViewModel.errorMessage != nil },
            set: { if !$0 { settingsViewModel.clearError() } }
        )) {
            Button(L10n.text("好")) { settingsViewModel.clearError() }
        } message: {
            Text(settingsViewModel.errorMessage ?? "")
        }
        .toastPresenter(settingsViewModel.toastCenter, alignment: .bottomTrailing,
                        insets: EdgeInsets(top: 0, leading: 0, bottom: 18, trailing: 18))
        .background { integrityAuthorizationPicker }
        .environment(\.locale, L10n.locale)
    }

    private var integrityAuthorizationPicker: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .fileImporter(isPresented: $selectingIntegrityDirectory,
                          allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                finishIntegrityAuthorization(directory: try? result.get().first)
            } onCancellation: {
                finishIntegrityAuthorization(directory: nil)
            }
            .fileDialogDefaultDirectory(integrityAuthorization?.directory?.deletingLastPathComponent())
            .fileDialogMessage(Text(verbatim: [
                L10n.text("请选择当前游戏的安装目录"),
                integrityAuthorization?.directory?.path,
            ].compactMap { $0 }.joined(separator: "\n")))
            .onChange(of: settingsViewModel.integrityRepairAuthorization?.id, initial: true) { _, _ in
                guard integrityAuthorization == nil, let request = settingsViewModel.integrityRepairAuthorization else { return }
                integrityAuthorization = request
                selectingIntegrityDirectory = true
            }
            .onDisappear { finishIntegrityAuthorization(directory: nil) }
    }

    private func finishIntegrityAuthorization(directory: URL?) {
        guard let request = integrityAuthorization else { return }
        integrityAuthorization = nil
        selectingIntegrityDirectory = false
        Task { await settingsViewModel.completeIntegrityRepairAuthorization(request, directory: directory) }
    }
}

// MARK: - Sidebar

/// A single floating surface replaces the split view's edge-to-edge sidebar
/// and divider. The inset and corner radius follow the supplied macOS design.
private struct SettingsSidebar: View {
    @Binding var selection: SettingsSidebarItem
    let gameIconURLs: [GameType: URL]

    var body: some View {
        VStack(spacing: 0) {
            // Native traffic lights are positioned above this empty drag area.
            Color.clear
                .frame(height: 42)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)
                .accessibilityHidden(true)

            List(selection: $selection) {
                Section(L10n.text("应用")) {
                    sidebarRow(.general)
                    sidebarRow(.graphicsComponents)
                    sidebarRow(.wineEnvironment)
                }
                Section(L10n.text("游戏")) {
                    ForEach(SettingsSidebarItem.gameItems, id: \.self) { item in
                        sidebarRow(item)
                    }
                }
                Section {
                    sidebarRow(.about)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 0, for: .scrollContent)
            .focusEffectDisabled()
            .accessibilityLabel(L10n.text("设置分类"))
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .padding(8)
    }

    private func sidebarRow(_ item: SettingsSidebarItem) -> some View {
        Label {
            Text(item.sidebarTitle)
        } icon: {
            if let gameType = item.gameType {
                GameIconImage(gameType: gameType, cachedURL: gameIconURLs[gameType])
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else if let systemIcon = item.systemIcon {
                Image(systemName: systemIcon)
            }
        }
        .font(.system(size: 13))
        .padding(.vertical, 3)
        .listRowSeparator(.hidden)
        .tag(item)
    }
}

enum SettingsSidebarItem: Hashable {
    case general
    case graphicsComponents
    case game(GameType)
    case wineEnvironment
    case about

    /// Only games explicitly included in the built-in catalog appear here.
    static var gameItems: [SettingsSidebarItem] { GameType.allCases.map(Self.game) }

    var systemIcon: String? {
        switch self {
        case .general: return "gearshape"
        case .graphicsComponents: return "cpu"
        case .game: return nil
        case .wineEnvironment: return "wineglass"
        case .about: return "info.circle"
        }
    }

    var title: String {
        switch self {
        case .general: return L10n.text("通用")
        case .graphicsComponents: return L10n.text("图形组件")
        case .game(let game): return game.displayName
        case .wineEnvironment: return L10n.text("Wine 环境")
        case .about: return L10n.text("关于")
        }
    }

    var sidebarTitle: String {
        if case .game(let game) = self { return L10n.text(game.definition.settingsSidebarTitle) }
        return title
    }

    var gameType: GameType? {
        switch self {
        case .game(let game): return game
        default: return nil
        }
    }
}

// MARK: - Detail

/// 设置内容详情视图
struct SettingsDetailView: View {
    let settingsViewModel: SettingsViewModel
    let selectedItem: SettingsSidebarItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(selectedItem.title)
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)

            detailContent
                .id(selectedItem)
                // Keep scrolling content below the fixed title, including
                // when the window extends into the native titlebar safe area.
                .clipped()
        }
    }

    private var detailContent: some View {
        Group {
            switch selectedItem {
            case .general:
                GeneralSettingsView(settingsViewModel: settingsViewModel)
            case .graphicsComponents:
                ComponentsSettingsView(settingsViewModel: settingsViewModel)
            case .game(let gameType):
                GameSettingsView(
                    settingsViewModel: settingsViewModel,
                    gameType: gameType
                )
            case .wineEnvironment:
                WineSettingsView(settingsViewModel: settingsViewModel)
            case .about:
                AboutView(settingsViewModel: settingsViewModel)
            }
        }
    }
}

/// Positions the Settings window when it is presented and keeps it within the
/// current screen's visible frame. AppDelegate separately configures its Space
/// activation behavior; changing screen coordinates does not move between Spaces.
private struct SettingsWindowPositioner: NSViewRepresentable {
    func makeNSView(context: Context) -> PositioningView { PositioningView() }

    func updateNSView(_ nsView: PositioningView, context: Context) {
        nsView.centerWindowIfNeededAsync()
    }

    final class PositioningView: NSView {
        private var windowObservers: [NSObjectProtocol] = []
        private var needsCentering = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowObservers.forEach(NotificationCenter.default.removeObserver)
            windowObservers.removeAll()
            guard let window else { return }
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.centerWindowIfNeededAsync()
                }
            })
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.needsCentering = true
                }
            })
            centerWindowIfNeededAsync()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                windowObservers.forEach(NotificationCenter.default.removeObserver)
                windowObservers.removeAll()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        func centerWindowIfNeededAsync() {
            guard needsCentering else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.needsCentering else { return }
                self.centerWindow()
                self.needsCentering = false
            }
        }

        func centerWindow() {
            guard let window else { return }
            let mainWindow = NSApp.windows.first(where: {
                $0 !== window &&
                !($0 is NSPanel) &&
                $0.frame.size == NSSize(width: 1280, height: 688)
            }) ?? NSApp.windows.first(where: {
                $0 !== window && !($0 is NSPanel) && $0.contentView != nil
            })
            let mainFrame = mainWindow?.frame
            let screen = mainWindow?.screen ?? window.screen ?? NSScreen.main
            guard let screen else { return }

            let size = window.frame.size
            let reference = mainFrame ?? screen.visibleFrame
            let desiredOrigin = CGPoint(
                x: reference.midX - size.width / 2,
                y: reference.midY - size.height / 2
            )
            let visible = screen.visibleFrame
            let clampedOrigin = CGPoint(
                x: min(max(desiredOrigin.x, visible.minX), visible.maxX - size.width),
                y: min(max(desiredOrigin.y, visible.minY), visible.maxY - size.height)
            )
            window.setFrameOrigin(clampedOrigin)
        }
    }
}
