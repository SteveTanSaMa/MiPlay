import SwiftUI

/// Lightweight tabs share the news panel's glass and ink. Selection is a short
/// line, like the game rail's marker, rather than another control-shaped surface.
struct NewsCategoryPicker: View {
    @Binding var selection: GameNewsCategory
    @Environment(\.backgroundContrastPalette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered: GameNewsCategory?
    @FocusState private var focused: GameNewsCategory?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(GameNewsCategory.allCases, id: \.self) { category in
                categoryButton(category)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 34)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("新闻分类"))
        .onDisappear { hovered = nil }
    }

    private func categoryButton(_ category: GameNewsCategory) -> some View {
        let selected = selection == category
        return Button {
            selection = category
        } label: {
            VStack(spacing: 5) {
                Text(category.title)
                    .font(.system(size: 16, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? palette.foreground.color : inactiveColor(hovered == category))
                    .lineLimit(1)
                    .modifier(AdaptiveForegroundProtection(isText: true))
                Capsule()
                    .fill(palette.foreground.color)
                    .frame(width: 20, height: 3)
                    .modifier(AdaptiveForegroundProtection())
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        // Button owns its keyboard focus; adding focusable() here would also
        // capture mouse focus and leave a second focus ring after clicking.
        .focused($focused, equals: category)
        .onHover { inside in
            if inside && isEnabled { hovered = category }
            else if hovered == category { hovered = nil }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end], phases: .down) { press in
            guard isEnabled else { return .ignored }
            let categories = GameNewsCategory.allCases
            guard let index = categories.firstIndex(of: category) else { return .ignored }
            let next: Int
            switch press.key {
            case .home: next = 0
            case .end: next = categories.count - 1
            case .leftArrow: next = max(index - 1, 0)
            default: next = min(index + 1, categories.count - 1)
            }
            selection = categories[next]
            focused = categories[next]
            return .handled
        }
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard isEnabled else { return .ignored }
            selection = category
            return .handled
        }
        .help(category.title)
        .accessibilityLabel(category.title)
        .accessibilityValue(selected ? L10n.text("已选中") : L10n.text("未选中"))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint(L10n.text("显示%@新闻", category.title))
    }

    private func inactiveColor(_ isHovered: Bool) -> Color {
        // Use neutral gray rather than lowering opacity, so moving artwork
        // cannot tint the unselected labels. Accessibility keeps it stronger.
        let emphasized = isHovered || contrast == .increased
        let gray = palette.usesLightText ? (emphasized ? 0.86 : 0.74) : (emphasized ? 0.20 : 0.34)
        return Color(.sRGB, white: gray, opacity: 1)
    }
}
