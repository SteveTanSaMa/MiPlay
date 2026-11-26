import SwiftUI

/// Only launcher surfaces consume this environment; Settings and system menus
/// keep their own appearance. The image is sampled once, never once per frame.
nonisolated struct BackgroundContrastContext {
    static let coordinateSpace = "MiPlay.BackgroundCanvas"
    var snapshot: BackgroundContrastSnapshot?
    var viewport = CGSize(width: 1280, height: 688)
}

private enum BackgroundContrastContextKey: EnvironmentKey {
    nonisolated static let defaultValue = BackgroundContrastContext()
}

private enum BackgroundContrastPaletteKey: EnvironmentKey {
    nonisolated static let defaultValue = BackgroundContrastPalette.fallback
}

extension EnvironmentValues {
    var backgroundContrastContext: BackgroundContrastContext {
        get { self[BackgroundContrastContextKey.self] }
        set { self[BackgroundContrastContextKey.self] = newValue }
    }

    var backgroundContrastPalette: BackgroundContrastPalette {
        get { self[BackgroundContrastPaletteKey.self] }
        set { self[BackgroundContrastPaletteKey.self] = newValue }
    }
}

struct AdaptiveBackgroundStyle: ViewModifier {
    let media: BackgroundMedia?
    var availableMedia: [BackgroundMedia] = []
    @State private var snapshots = BackgroundContrastLibrary()
    @State private var refreshRevision = 0

    private struct Request: Equatable {
        let keys: [BackgroundContrastMediaKey]
        let revision: Int
    }

    func body(content: Content) -> some View {
        let selectedKey = BackgroundContrastMediaKey(media)
        let request = Request(keys: BackgroundContrastMediaKey.preloadOrder(
            selected: media, available: availableMedia
        ), revision: refreshRevision)
        content
            .coordinateSpace(name: BackgroundContrastContext.coordinateSpace)
            .environment(\.backgroundContrastContext, BackgroundContrastContext(
                snapshot: selectedKey.flatMap { snapshots.snapshot(for: $0) }
            ))
            .task(id: request) {
                // Cached games switch synchronously. Refresh file versions in
                // the background, keeping the current valid ink while waiting.
                for key in request.keys {
                    let snapshot = await BackgroundContrastSampler.shared.snapshot(
                        imagePath: key.image, themePath: key.theme
                    )
                    guard !Task.isCancelled else { return }
                    if let snapshot { snapshots.insert(snapshot, for: key) }
                    else { snapshots.remove(key) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshRevision &+= 1
            }
    }
}

/// Icons and markers keep their halo over detailed artwork. Text uses it only for dark ink.
struct AdaptiveForegroundProtection: ViewModifier {
    var isText = false
    var isEnabled = true
    @Environment(\.backgroundContrastPalette) private var palette

    func body(content: Content) -> some View {
        if isEnabled && !(isText && palette.usesLightText) {
            let color = palette.shadow.color.opacity(palette.shadowOpacity)
            let edge: CGFloat = palette.requiresStrongOutline ? 0.65 : 0
            content
                .shadow(color: color, radius: palette.requiresStrongOutline ? 0 : 1, x: edge, y: edge)
                .shadow(color: color, radius: 0, x: -edge, y: -edge)
        } else {
            content
        }
    }
}
