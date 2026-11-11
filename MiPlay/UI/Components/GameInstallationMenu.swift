import AppKit
import SwiftUI

/// 未安装游戏共用一个入口；中断的安装保留直接续传操作。
struct GameInstallationMenu: View {
    let canDownload: Bool
    let resume: (() -> Void)?
    let download: () -> Void
    let locate: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var isMenuPresented = false

    private let buttonSize = LauncherControlMetrics.actionSize
    private var expandedSize: CGSize {
        let scale: CGFloat = reduceMotion ? 1 : LauncherControlMetrics.hoverScale
        return CGSize(width: buttonSize.width * scale, height: buttonSize.height * scale)
    }

    var body: some View {
        controls
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .modifier(LauncherGlassControlSurface(
                size: buttonSize, isHovered: isHovered || isMenuPresented
            ))
            .foregroundStyle(.primary)
            .background {
                InstallationMenuPresenter(
                    isPresented: $isMenuPresented,
                    minimumWidth: expandedSize.width,
                    topClearance: (expandedSize.height - buttonSize.height) / 2 + 6,
                    canDownload: canDownload, resume: resume, download: download, locate: locate
                )
            }
            .onHover { isHovered = $0 && isEnabled }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { isHovered = false; isMenuPresented = false }
            }
            .onDisappear { isHovered = false; isMenuPresented = false }
    }

    @ViewBuilder
    private var controls: some View {
        if let resume {
            HStack(spacing: 0) {
                Button(action: resume) {
                    actionLabel
                        .frame(width: buttonSize.width - 36, height: buttonSize.height)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("继续安装")
                .accessibilityHint("从已完成的进度继续安装")
                Button { isMenuPresented = true } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .modifier(AdaptiveForegroundProtection())
                        .frame(width: 36, height: buttonSize.height)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("其他安装选项")
                .accessibilityHint("展开菜单可选择下载目录或定位已有游戏")
            }
        } else {
            Button { isMenuPresented = true } label: {
                actionLabel
                    .frame(width: buttonSize.width, height: buttonSize.height)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("添加游戏")
            .accessibilityHint("展开菜单可下载国服或定位已有游戏")
        }
    }

    private var actionLabel: some View {
        LauncherActionLabel(
            title: resume == nil ? "添加游戏" : "继续安装",
            symbol: resume == nil ? "plus.circle" : "arrow.down.circle"
        )
    }
}

/// SwiftUI Menu chooses its own placement and intrinsic width. Keep the native
/// menu's tracking, keyboard navigation and dismissal, but explicitly anchor it
/// above the source control and size it to the expanded glass outline.
private struct InstallationMenuPresenter: NSViewRepresentable {
    @Binding var isPresented: Bool
    let minimumWidth: CGFloat
    let topClearance: CGFloat
    let canDownload: Bool
    let resume: (() -> Void)?
    let download: () -> Void
    let locate: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.configuration = self
        guard isPresented else {
            coordinator.menu?.cancelTracking()
            return
        }
        guard !coordinator.isPresenting else { return }
        coordinator.isPresenting = true
        // Present after SwiftUI has committed the expanded control's layout.
        DispatchQueue.main.async { [weak coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.present(from: view)
        }
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: Coordinator) {
        coordinator.configuration = nil
        coordinator.menu?.cancelTracking()
    }

    final class AnchorView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator: NSObject {
        var configuration: InstallationMenuPresenter?
        var menu: NSMenu?
        var isPresenting = false
        private var selectedAction: Action?

        private enum Action: Int { case resume, download, locate }

        func present(from view: AnchorView) {
            guard let configuration, configuration.isPresented, view.window != nil else {
                isPresenting = false
                self.configuration?.isPresented = false
                return
            }
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.minimumWidth = configuration.minimumWidth
            if configuration.resume != nil {
                menu.addItem(item("继续安装", symbol: "arrow.down.circle", action: .resume))
                menu.addItem(.separator())
            }
            let downloadItem = item(configuration.resume == nil ? "下载国服…" : "选择其他下载目录…",
                                    symbol: "arrow.down.circle", action: .download)
            downloadItem.isEnabled = configuration.canDownload
            menu.addItem(downloadItem)
            menu.addItem(item("定位已有游戏…", symbol: "folder", action: .locate))
            menu.update()
            self.menu = menu
            selectedAction = nil

            // With nil positioning item, AppKit places the menu content's top
            // left at this point. AnchorView is flipped, so a negative y puts
            // the entire menu above the button, leaving room for its hover rim.
            let horizontalDirection: CGFloat = view.userInterfaceLayoutDirection == .rightToLeft ? 1 : -1
            let location = CGPoint(
                x: view.bounds.midX + horizontalDirection * menu.size.width / 2,
                y: view.bounds.minY - configuration.topClearance - menu.size.height
            )
            menu.popUp(positioning: nil, at: location, in: view)
            self.menu = nil
            isPresenting = false
            guard let currentConfiguration = self.configuration, currentConfiguration.isPresented else {
                selectedAction = nil
                return
            }
            currentConfiguration.isPresented = false
            // Run the action after native menu tracking has ended, so directory
            // panels and other SwiftUI presentations don't compete with it.
            switch selectedAction {
            case .resume: currentConfiguration.resume?()
            case .download:
                if currentConfiguration.canDownload { currentConfiguration.download() }
            case .locate: currentConfiguration.locate()
            case nil: break
            }
            selectedAction = nil
        }

        private func item(_ title: String, symbol: String, action: Action) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(select(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.rawValue
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            return item
        }

        @objc private func select(_ sender: NSMenuItem) {
            selectedAction = Action(rawValue: sender.tag)
        }
    }
}
