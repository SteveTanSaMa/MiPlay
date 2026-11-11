import AppKit
import SwiftUI

/// Keep the Settings utility panel's focus behavior, but give it normal macOS
/// window controls. A native unified titlebar supplies the controls' placement
/// and drag region without drawing replacement traffic lights.
struct SettingsWindowChrome: NSViewRepresentable {
    private static let toolbarIdentifier = NSToolbar.Identifier("MiPlay.SettingsWindowChrome")

    func makeNSView(context: Context) -> ChromeView { ChromeView() }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.configureWindow()
    }

    /// Internal so window-role and native-control geometry can be regression
    /// tested without opening or activating a real application window.
    static func configure(_ window: NSWindow) {
        let originalFrame = window.frame

        // UtilityWindow creates an NSPanel with mini (10pt) traffic lights.
        // Removing only this appearance flag restores native 14pt controls;
        // the panel class still accepts key focus without becoming main.
        var mask = window.styleMask
        mask.remove(.utilityWindow)
        mask.insert(.fullSizeContentView)
        if mask != window.styleMask { window.styleMask = mask }

        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none

        let toolbar: NSToolbar
        if let installed = window.toolbar, installed.identifier == toolbarIdentifier {
            toolbar = installed
        } else {
            toolbar = NSToolbar(identifier: toolbarIdentifier)
            window.toolbar = toolbar
        }
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbarStyle = .unified
        toolbar.isVisible = true

        // With iconOnly unified chrome, AppKit positions its real controls
        // at x=19/42/65, top=19 on the current macOS design. It also manages
        // later layout changes; no manual standardWindowButton frames.
        if window.frame != originalFrame {
            window.setFrame(originalFrame, display: false)
        }
    }

    final class ChromeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureWindow()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configureWindow() {
            guard let window else { return }
            SettingsWindowChrome.configure(window)
        }
    }
}
