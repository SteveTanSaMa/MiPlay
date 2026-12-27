import AppKit
import SwiftUI

/// Use the same transparent title area as the launcher, with AppKit's window buttons.
struct SettingsWindowChrome: NSViewRepresentable {
    /// A full-size, titled panel includes its native title area in the outer frame.
    /// Ask AppKit for the remaining layout size, which varies between macOS versions.
    static let contentSize = NSWindow.contentRect(
        forFrameRect: NSRect(x: 0, y: 0, width: 800, height: 500),
        styleMask: .titled
    ).size

    static let sidebarInset: CGFloat = 12

    func makeNSView(context: Context) -> ChromeView { ChromeView() }

    func updateNSView(_ view: ChromeView, context: Context) {
        if let window = view.window { Self.configure(window) }
    }

    static func configure(_ window: NSWindow) {
        let originalFrame = window.frame
        // Keep UtilityWindow's NSPanel focus behavior with regular-size window buttons.
        var mask = window.styleMask
        mask.remove(.utilityWindow)
        mask.insert(.fullSizeContentView)
        if mask != window.styleMask { window.styleMask = mask }
        if window.toolbar != nil { window.toolbar = nil }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none

        if window.frame != originalFrame { window.setFrame(originalFrame, display: false) }
        positionWindowButtons(in: window)
    }

    fileprivate static func positionWindowButtons(in window: NSWindow) {
        guard let close = window.standardWindowButton(.closeButton),
              let content = window.contentView, let frameView = content.superview else { return }

        // Move the native title area so hit testing includes the bottom of each button.
        var titleArea: NSView = close
        while let parent = titleArea.superview, parent !== frameView { titleArea = parent }
        guard titleArea.superview === frameView, titleArea !== content, titleArea !== close else { return }

        let inset = sidebarInset + 11
        let button = close.convert(close.bounds, to: frameView)
        let dx = frameView.bounds.minX + inset - button.minX
        let dy = frameView.isFlipped
            ? frameView.bounds.minY + inset - button.minY
            : frameView.bounds.maxY - inset - button.maxY
        guard dx != 0 || dy != 0 else { return }
        var frame = titleArea.frame.offsetBy(dx: dx, dy: dy)
        frame.size.width = frameView.bounds.maxX - frame.minX
        titleArea.frame = frame
        // AppKit caches the group's hover region separately from the title area's frame.
        close.superview?.updateTrackingAreas()
    }

    final class ChromeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self, name: NSWindow.didUpdateNotification, object: nil)
            guard let window else { return }
            SettingsWindowChrome.configure(window)
            notifications.addObserver(self, selector: #selector(positionButtons(_:)), name: NSWindow.didUpdateNotification,
                                      object: window)
        }

        @objc private func positionButtons(_ notification: Notification) {
            if let window { SettingsWindowChrome.positionWindowButtons(in: window) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
