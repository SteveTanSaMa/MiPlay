import SwiftUI

/// The detail pane follows macOS form density while preserving native controls
/// and Form/Section semantics. Dimensions come from the supplied design reference.
struct SettingsFormStyle: FormStyle {
    var bottomInset: CGFloat = 16

    static func singleLineHelp(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    func makeBody(configuration: Configuration) -> some View {
        SettingsFormScrollView(configuration: configuration, bottomInset: bottomInset)
    }
}

private struct SettingsFormScrollView: View {
    let configuration: FormStyleConfiguration
    let bottomInset: CGFloat
    @State private var hasMoreBelow = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(sections: configuration.content) { section in
                    SettingsFormSection(section: section)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height - geometry.visibleRect.maxY > bottomInset + 1
        } action: { _, more in hasMoreBelow = more }
        .overlay(alignment: .bottom) {
            if hasMoreBelow {
                LinearGradient(stops: [.init(color: SettingsPalette.canvas.opacity(0), location: 0),
                                       .init(color: SettingsPalette.canvas.opacity(0.34), location: 0.38),
                                       .init(color: SettingsPalette.canvas, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 24)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .font(.body)
        .foregroundStyle(SettingsPalette.label)
        .tint(SettingsPalette.link)
        .controlSize(.regular)
        .labeledContentStyle(SettingsLabeledContentStyle(valueColor: SettingsPalette.secondary))
    }
}

private struct SettingsFormSection: View {
    let section: SectionConfiguration
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !section.header.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(section.header) { $0 }
                }
                .font(.headline)
                .foregroundStyle(SettingsPalette.label)
                .frame(minHeight: 20)
                .padding(.horizontal, 12)
                .accessibilityAddTraits(.isHeader)
            }

            VStack(spacing: 0) {
                ForEach(section.content) { row in
                    if row.id != section.content.first?.id {
                        Rectangle()
                            .fill(contrast == .increased ? Color.secondary : SettingsPalette.divider)
                            .frame(height: 1)
                            .accessibilityHidden(true)
                    }
                    row
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                        .frame(minHeight: 40)
                }
            }
            .padding(.horizontal, 12)
            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.secondary, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }

            if !section.footer.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(section.footer) { $0 }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
            }
        }
    }
}

/// LabeledContent remains left-label/right-value even in a custom Form style.
struct SettingsLabeledContentStyle: LabeledContentStyle {
    var valueColor: Color = .secondary

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 16) {
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            Spacer(minLength: 0)
            configuration.content
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 300, alignment: .trailing)
        }
    }
}

extension View {
    /// Row height and insets are owned by SettingsFormStyle, not applied twice.
    func settingsRowLayout() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
    }

    func settingsHelp(_ note: String) -> some View {
        let message = SettingsFormStyle.singleLineHelp(note)
        return contentShape(Rectangle())
            .help(message)
            .accessibilityHint(message)
    }

    func settingsActionButton() -> some View {
        buttonStyle(SettingsActionButtonStyle())
    }

    func settingsValuePicker(width: CGFloat = 100, selectedTitle: String) -> some View {
        labelsHidden()
            .pickerStyle(.menu)
            .tint(SettingsPalette.label)
            .controlSize(.regular)
            .font(.system(size: 15))
            .foregroundStyle(SettingsPalette.label)
            .frame(width: width, height: 28)
            .help(SettingsFormStyle.singleLineHelp(selectedTitle))
    }
}

private struct SettingsActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13))
            .foregroundStyle(SettingsPalette.label)
            .padding(.horizontal, 10)
            .frame(minHeight: 24)
            .background(SettingsPalette.control, in: RoundedRectangle(cornerRadius: 5))
            .brightness(configuration.isPressed ? -0.08 : 0)
            .opacity(isEnabled ? 1 : 0.5)
    }
}

struct CenteredSettingsToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 16) {
                configuration.label
                    .foregroundStyle(isEnabled ? SettingsPalette.label : SettingsPalette.disabledSwitchLabel)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Capsule()
                    .fill(SettingsPalette.switchTrack(isOn: configuration.isOn, isEnabled: isEnabled))
                    .frame(width: 44, height: 20)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Capsule().fill(isEnabled ? .white : SettingsPalette.disabledSwitchThumb)
                            .frame(width: 26, height: 16)
                            .padding(.horizontal, 2)
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isOn)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(SettingsToggleButtonStyle())
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

/// The track and thumb supply their own disabled colors.
private struct SettingsToggleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}
