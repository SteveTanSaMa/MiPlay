import SwiftUI

enum LauncherControlMetrics {
    static let actionSize = CGSize(width: 220, height: 64)
    static let titleFont = Font.title2.weight(.semibold)
    static let hoverScale: CGFloat = 1.04
}

/// Primary and installation actions share the same SwiftUI typography.
struct LauncherActionLabel: View {
    let title: String
    let symbol: String?

    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.title3.weight(.semibold))
                    .modifier(AdaptiveForegroundProtection())
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(LauncherControlMetrics.titleFont)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.center)
                .modifier(AdaptiveForegroundProtection(isText: true))
        }
        .padding(.horizontal, 10)
    }
}

/// Resize the glass in layout, then place it in an unchanged, centered slot.
/// Scaling a completed native glass/control hierarchy can transform its label
/// and glass in different coordinate spaces. Only the label gets a transform;
/// the glass receives its final size directly and stays centered around it.
struct LauncherGlassControlSurface: ViewModifier {
    var size = LauncherControlMetrics.actionSize
    let isHovered: Bool
    var busy = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var scale: CGFloat {
        isHovered && isEnabled && !reduceMotion ? LauncherControlMetrics.hoverScale : 1
    }

    func body(content: Content) -> some View {
        content
            .frame(width: size.width, height: size.height, alignment: .center)
            .scaleEffect(scale, anchor: .center)
            .frame(width: size.width * scale, height: size.height * scale, alignment: .center)
            // This control owns its hover animation; don't apply a second
            // system interaction transform to the same glass surface.
            .modifier(DarkGlassSurface(interactive: false, adaptsToBackground: !busy, samplingSize: size))
            .frame(width: size.width, height: size.height, alignment: .center)
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: scale)
    }
}

/// The primary action keeps a full hit region and a centered hover surface.
struct LauncherGlassButtonStyle: ButtonStyle {
    let size: CGSize
    let busy: Bool
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    init(size: CGSize = LauncherControlMetrics.actionSize, busy: Bool = false) {
        self.busy = busy
        self.size = size
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(LauncherGlassControlSurface(size: size, isHovered: isHovered, busy: busy))
            .onHover { isHovered = $0 && isEnabled }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { isHovered = false }
            }
            .onDisappear { isHovered = false }
    }
}

/// A visual transform only; callers keep their original layout and hit area.
/// The rail supplies the same hover state to its icon and separate status rim.
struct LauncherHoverScale: ViewModifier {
    let isHovered: Bool
    var enabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var expanded: Bool { isHovered && enabled && !reduceMotion }

    func body(content: Content) -> some View {
        content
            .scaleEffect(expanded ? LauncherControlMetrics.hoverScale : 1, anchor: .center)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: expanded)
    }
}

struct LauncherHoverInteraction: ViewModifier {
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .modifier(LauncherHoverScale(isHovered: isHovered, enabled: isEnabled))
            .contentShape(Rectangle())
            .onHover { isHovered = $0 && isEnabled }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { isHovered = false }
            }
            .onDisappear { isHovered = false }
    }
}
