import SwiftUI

// Source: 用户要求（2026-10-07）— 用黑色液态玻璃改善主题背景上的控件识别度。
// Source: 用户反馈（2026-11-07）— 打开设置时不能先失活、再恢复玻璃。
// 设置使用只接管 key 的工具窗口，避免切换 main 后再异步恢复。
// 仅应用于主窗口的浮动控件；不改变设置窗口或系统弹窗的外观。
struct DarkGlassSurface: ViewModifier {
    var interactive = true
    var adaptsToBackground = true
    var samplingTopInset: CGFloat = 0
    /// A control may grow visually while keeping its palette sampled at rest.
    var samplingSize: CGSize?

    @Environment(\.backgroundContrastContext) private var background
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var layoutFrame: CGRect = .zero

    private let shape = RoundedRectangle(cornerRadius: 16)

    private var palette: BackgroundContrastPalette {
        if reduceTransparency || contrast == .increased { return .opaqueDark }
        guard adaptsToBackground, let snapshot = background.snapshot,
              layoutFrame.width > 0, layoutFrame.height > 0 else { return .fallback }
        let inset = min(samplingTopInset, max(0, layoutFrame.height - 1))
        let region = CGRect(
            x: layoutFrame.minX / background.viewport.width,
            y: (layoutFrame.minY + inset) / background.viewport.height,
            width: layoutFrame.width / background.viewport.width,
            height: (layoutFrame.height - inset) / background.viewport.height
        )
        return snapshot.palette(in: region, viewport: background.viewport,
                                increasedContrast: contrast == .increased,
                                reduceTransparency: reduceTransparency)
    }

    func body(content: Content) -> some View {
        let palette = palette
        return surface(content, palette: palette)
            .overlay {
                shape.strokeBorder(
                    palette.outline.color.opacity(contrast == .increased ? 0.7 : 0.3),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            .foregroundStyle(palette.foreground.color, palette.secondaryForeground.color)
            .tint(palette.foreground.color)
            .environment(\.backgroundContrastPalette, palette)
            .environment(\.colorScheme, palette.usesLightText ? .dark : .light)
            .onGeometryChange(for: CGRect.self) { proxy in
                let transformed = proxy.frame(in: .named(BackgroundContrastContext.coordinateSpace))
                // A hover transform enlarges the rendered frame, not its layout
                // size. Sample the original area so hovering cannot flip colors.
                let size = samplingSize ?? proxy.size
                return CGRect(x: transformed.midX - size.width / 2,
                              y: transformed.midY - size.height / 2,
                              width: size.width, height: size.height)
            } action: { layoutFrame = $0 }
    }

    @ViewBuilder
    private func surface(_ content: Content, palette: BackgroundContrastPalette) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(white: 0.08), in: shape)
        } else {
            // Keep native clear glass; protect detailed artwork at glyph edges
            // instead of adding a thick opaque backing across the whole panel.
            content
                .glassEffect(
                    .clear.tint(adaptsToBackground
                                ? palette.tint.color.opacity(palette.tintOpacity)
                                : .black.opacity(0.6))
                        .interactive(interactive && !reduceMotion),
                    in: shape
                )
        }
    }
}
