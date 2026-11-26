import SwiftUI

/// The detail pane follows macOS form density while preserving native controls
/// and Form/Section semantics. Dimensions come from the supplied design reference.
struct SettingsFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(sections: configuration.content) { section in
                    SettingsFormSection(section: section)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .font(.system(size: 13))
        .controlSize(.regular)
        .buttonStyle(.bordered)
        .labeledContentStyle(SettingsLabeledContentStyle())
    }
}

private struct SettingsFormSection: View {
    let section: SectionConfiguration
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !section.header.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(section.header) { $0 }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .accessibilityAddTraits(.isHeader)
            }

            VStack(spacing: 0) {
                ForEach(section.content) { row in
                    if row.id != section.content.first?.id {
                        Divider()
                            .overlay(contrast == .increased ? Color.primary.opacity(0.25) : Color.clear)
                    }
                    row
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .frame(minHeight: 42, alignment: .center)
                }
            }
            .padding(.horizontal, 10)
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.035))
            }
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(.secondary, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }

            if !section.footer.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(section.footer) { $0 }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
            }
        }
    }
}

/// LabeledContent remains left-label/right-value even in a custom Form style.
struct SettingsLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 16) {
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            Spacer(minLength: 0)
            configuration.content
                .foregroundStyle(.secondary)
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

    func settingsHelp(_ notes: String...) -> some View {
        let message = notes.joined(separator: "\n")
        return contentShape(Rectangle())
            .help(message)
            .accessibilityHint(message)
    }

    func settingsActionButton() -> some View {
        buttonStyle(.bordered)
            .focusEffectDisabled()
            .controlSize(.regular)
            .foregroundStyle(.primary)
    }

    func settingsValuePicker() -> some View {
        labelsHidden()
            .pickerStyle(.menu)
            .focusEffectDisabled()
            .frame(width: 200, alignment: .trailing)
            .foregroundStyle(.primary)
    }
}

/// Explicitly center the switch beside either one or several lines of text.
struct CenteredSettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 16) {
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: configuration.$isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .focusEffectDisabled()
                .controlSize(.small)
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}
