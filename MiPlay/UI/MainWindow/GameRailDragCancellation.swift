import AppKit
import SwiftUI

/// Buttons cannot take keyboard focus when macOS keyboard navigation is off.
/// Mount this narrow, window-local Escape handler only for an active drag.
struct GameRailDragCancellation: NSViewRepresentable {
    let cancel: () -> Void

    func makeNSView(context: Context) -> EscapeView { EscapeView(cancel: cancel) }
    func updateNSView(_ view: EscapeView, context: Context) { view.cancel = cancel }
    static func dismantleNSView(_ view: EscapeView, coordinator: ()) { view.stopMonitoring() }

    final class EscapeView: NSView {
        var cancel: () -> Void
        private var monitor: Any?

        init(cancel: @escaping () -> Void) {
            self.cancel = cancel
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { return nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow,
                      event.window === window, event.keyCode == 53 else { return event }
                self.stopMonitoring()
                self.cancel()
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
