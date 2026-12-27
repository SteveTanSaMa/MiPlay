import AppKit
import SwiftUI

/// 选择新下载目录或定位已有的游戏。
struct GameInstallationMenu: View {
    let canDownload: Bool
    let downloadableRegions: [GameClientRegion]
    let download: (GameClientRegion) -> Void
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
        Button { isMenuPresented = true } label: {
            LauncherActionLabel(title: L10n.text("添加游戏"), symbol: "plus.circle")
                .frame(width: buttonSize.width, height: buttonSize.height)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("添加游戏"))
        .accessibilityHint(L10n.text("展开菜单可选择下载目录或定位已有游戏"))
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
                canDownload: canDownload, downloadableRegions: downloadableRegions, download: download, locate: locate
            )
        }
        .onHover { isHovered = $0 && isEnabled }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { isHovered = false; isMenuPresented = false }
        }
        .onDisappear { isHovered = false; isMenuPresented = false }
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
    let downloadableRegions: [GameClientRegion]
    let download: (GameClientRegion) -> Void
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
        private var actions: [Action] = []

        private enum Action { case download(GameClientRegion), locate }

        func present(from view: AnchorView) {
            guard let configuration, configuration.isPresented, view.window != nil else {
                isPresenting = false
                self.configuration?.isPresented = false
                return
            }
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.minimumWidth = configuration.minimumWidth
            actions.removeAll()
            for region in configuration.downloadableRegions {
                let downloadItem = item(GameDownloadPresentation.downloadRegionLabel(region), symbol: "arrow.down.circle",
                                        action: .download(region))
                downloadItem.isEnabled = configuration.canDownload
                menu.addItem(downloadItem)
            }
            menu.addItem(item(L10n.text("定位已有游戏…"), symbol: "folder", action: .locate))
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
            actions.removeAll()
            guard let currentConfiguration = self.configuration, currentConfiguration.isPresented else {
                selectedAction = nil
                return
            }
            currentConfiguration.isPresented = false
            // Run the action after native menu tracking has ended, so directory
            // panels and other SwiftUI presentations don't compete with it.
            switch selectedAction {
            case .download(let region):
                if currentConfiguration.canDownload, currentConfiguration.downloadableRegions.contains(region) {
                    currentConfiguration.download(region)
                }
            case .locate: currentConfiguration.locate()
            case nil: break
            }
            selectedAction = nil
        }

        private func item(_ title: String, symbol: String, action: Action) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(select(_:)), keyEquivalent: "")
            item.target = self
            item.tag = actions.count
            actions.append(action)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            return item
        }

        @objc private func select(_ sender: NSMenuItem) {
            guard actions.indices.contains(sender.tag) else { return }
            selectedAction = actions[sender.tag]
        }
    }
}
