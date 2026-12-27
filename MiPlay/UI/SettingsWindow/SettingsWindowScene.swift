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
    let iconURLs: [GameType: URL]
    let settingsViewModel: SettingsViewModel
    let registerWindow: (NSWindow) -> Void
    @State private var selectedSidebarItem: SettingsSidebarItem = .general
    @State private var integrityAuthorization: SettingsViewModel.IntegrityRepairAuthorizationRequest?
    @State private var selectingIntegrityDirectory = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(iconURLs: iconURLs, selection: $selectedSidebarItem)
                .frame(width: 224)

            SettingsDetailView(
                settingsViewModel: settingsViewModel,
                selectedItem: selectedSidebarItem
            )
            .frame(maxWidth: .infinity)
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .background(SettingsPalette.canvas)
        .task { await settingsViewModel.loadSettings() }
        // Draw through the native buttons' safe area while keeping the complete panel 800 × 500.
        .ignoresSafeArea(.container, edges: .top)
        .frame(width: SettingsWindowChrome.contentSize.width, height: SettingsWindowChrome.contentSize.height)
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
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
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

private struct SettingsSidebar: View {
    let iconURLs: [GameType: URL]
    @Binding var selection: SettingsSidebarItem
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focusedItem: SettingsSidebarItem?

    private let appItems: [SettingsSidebarItem] = [.general, .graphicsComponents, .wineEnvironment]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: 54)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)
                .accessibilityHidden(true)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heading("应用")
                    VStack(spacing: 2) {
                        ForEach(appItems, id: \.self) { item in row(item, height: 35) }
                    }
                    .padding(.top, 3)

                    heading("游戏").padding(.top, 16)
                    VStack(spacing: 0) {
                        ForEach(SettingsSidebarItem.gameItems, id: \.self) { item in row(item, height: 40) }
                    }
                    .padding(.top, 2)

                    Divider().padding(.horizontal, 10).padding(.vertical, 9)
                    row(.about, height: 35)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.text("设置分类"))
        }
        .onMoveCommand { direction in
            guard let focusedItem, direction == .up || direction == .down else { return }
            let items = appItems + SettingsSidebarItem.gameItems + [.about]
            guard let index = items.firstIndex(of: focusedItem) else { return }
            let next = index + (direction == .up ? -1 : 1)
            guard items.indices.contains(next) else { return }
            selection = items[next]
            self.focusedItem = items[next]
        }
        .background {
            // Match the native settings panel's outer corners.
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LinearGradient(stops: [
                    .init(color: SettingsPalette.sidebarTop, location: 0),
                    .init(color: SettingsPalette.sidebarMiddle, location: 0.52),
                    .init(color: SettingsPalette.sidebarBottom, location: 1)
                ], startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.24 : 0.09), radius: 9, y: 5)
        }
        .padding(.leading, SettingsWindowChrome.sidebarInset)
        .padding(.trailing, 8)
        .padding(.vertical, SettingsWindowChrome.sidebarInset)
    }

    private func heading(_ key: String) -> some View {
        Text(L10n.text(key))
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(contrast == .increased ? Color.primary : SettingsPalette.sidebarHeader)
            .frame(minHeight: 15)
            .padding(.leading, 10)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ item: SettingsSidebarItem, height: CGFloat) -> some View {
        let selected = selection == item
        return Button { selection = item } label: {
            HStack(spacing: 8) {
                Group {
                    if let game = item.gameType {
                        GameIconImage(gameType: game, cachedURL: iconURLs[game])
                            .scaledToFill()
                            .frame(width: 26, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else {
                        Image(item.iconAsset)
                            .renderingMode(.original)
                            .colorMultiply(colorScheme == .dark ? .white : Color(white: 0.56))
                    }
                }
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
                Text(item.sidebarTitle)
                    .font(.body.weight(selected ? .medium : .regular))
                    .foregroundStyle(contrast == .increased ? Color.primary :
                                        (selected ? SettingsPalette.selectedLabel : SettingsPalette.sidebarLabel))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .background(selected ? SettingsPalette.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedItem, equals: item)
        .help(item.title)
        .accessibilityLabel(Text(item.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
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

    var iconAsset: String {
        switch self {
        case .general: "SettingsGeneral"
        case .graphicsComponents: "SettingsGraphics"
        case .wineEnvironment: "SettingsWine"
        case .about: "SettingsAbout"
        case .game(.genshinImpact): "SettingsGenshin"
        case .game(.honkaiStarRail): "SettingsStarRail"
        case .game(.zenlessZoneZero): "SettingsZenless"
        case .game(.petitPlanet): "SettingsPetitPlanet"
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
                .font(.system(size: 18, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .foregroundStyle(SettingsPalette.label)
                .frame(height: 24)
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)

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
