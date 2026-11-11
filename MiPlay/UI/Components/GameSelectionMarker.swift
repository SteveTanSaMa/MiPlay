import SwiftUI

/// Selection ink sits directly on the artwork, without a glass backing.
struct GameSelectionMarker: View {
    /// The rail supplies its destination before layout animation begins.
    let samplingFrame: CGRect
    var tracksPointer = false
    @Environment(\.backgroundContrastContext) private var background
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let style = GameSelectionMarkerStyle(
            background: background,
            frame: samplingFrame,
            increasedContrast: contrast == .increased,
            reduceTransparency: reduceTransparency
        )

        Capsule()
            .fill(style.palette.foreground.color)
            // Keep this inside the geometry transform: the pointer remains
            // immediate while the ink can interpolate across a light boundary.
            .animation(reduceMotion ? nil : .easeInOut(duration: tracksPointer ? 0.08 : 0.22),
                       value: style.palette.foreground)
            .overlay {
                if style.outlineWidth > 0 {
                    Capsule()
                        .stroke(style.palette.shadow.color, lineWidth: style.outlineWidth)
                }
            }
            .frame(width: GameRailMarkerPlacement.size.width, height: GameRailMarkerPlacement.size.height)
            .modifier(AdaptiveForegroundProtection())
            .environment(\.backgroundContrastPalette, style.palette)
            // The protection must not fade to the same middle grey as the ink.
            // Only the inner fill has an explicit color animation.
            .transaction { $0.animation = nil }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Position and sampling use the same destination, without a geometry callback
/// after the marker has already moved. The rail's fixed slot stays unscaled.
nonisolated struct GameRailMarkerPlacement: Equatable {
    static let size = CGSize(width: 3, height: 20)
    let offset: CGSize
    let samplingFrame: CGRect

    init(railFrame: CGRect, slotIndex: Int, dragOffset: CGSize = .zero) {
        offset = CGSize(
            width: (railFrame.width - GameRailDragSession.slotSize) / 2 - 5 + dragOffset.width,
            height: GameRailDragSession.topInset + CGFloat(slotIndex) * GameRailDragSession.stride
                + (GameRailDragSession.slotSize - Self.size.height) / 2 + dragOffset.height
        )
        samplingFrame = railFrame.isEmpty ? .zero : CGRect(
            x: railFrame.minX + offset.width, y: railFrame.minY + offset.height,
            width: Self.size.width, height: Self.size.height
        )
    }
}

nonisolated struct GameSelectionMarkerStyle {
    let palette: BackgroundContrastPalette
    let outlineWidth: CGFloat

    init(background: BackgroundContrastContext, frame: CGRect,
         increasedContrast: Bool = false, reduceTransparency: Bool = false) {
        if let snapshot = background.snapshot,
           background.viewport.width > 0, background.viewport.height > 0,
           frame.width > 0, frame.height > 0 {
            let region = CGRect(
                x: frame.minX / background.viewport.width,
                y: frame.minY / background.viewport.height,
                width: frame.width / background.viewport.width,
                height: frame.height / background.viewport.height
            )
            // Accessibility's opaque-dark palette belongs to backed glass
            // surfaces. Bare ink must still follow the actual artwork.
            palette = snapshot.palette(in: region, viewport: background.viewport)
        } else {
            palette = .fallback
        }
        outlineWidth = increasedContrast || reduceTransparency ? 0.7 : 0
    }
}
