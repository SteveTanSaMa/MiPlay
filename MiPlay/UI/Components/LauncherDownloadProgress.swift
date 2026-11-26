import SwiftUI

struct LauncherDownloadProgress: View {
    struct Control {
        let symbol: String
        let label: String
        let perform: () -> Void
    }

    let download: GameDownloadMeterPresentation
    let gameName: String
    let control: Control?

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            GameDownloadMeter(download, usesBackgroundPalette: true, target: gameName)
            if let control {
                Button(action: control.perform) {
                    Image(systemName: control.symbol)
                        .font(.caption.weight(.semibold))
                        .modifier(AdaptiveForegroundProtection())
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(LauncherHoverInteraction())
                .accessibilityLabel(control.label)
                .help(control.label)
            }
        }
        .modifier(LauncherProgressSurface(compact: true))
        .accessibilityElement(children: .contain)
    }
}

struct GameDownloadMeter: View {
    let download: GameDownloadMeterPresentation
    let usesBackgroundPalette: Bool
    let target: String?

    init(
        _ download: GameDownloadMeterPresentation,
        usesBackgroundPalette: Bool = false,
        target: String? = nil
    ) {
        self.download = download
        self.usesBackgroundPalette = usesBackgroundPalette
        self.target = target
    }

    private var detailFont: Font { usesBackgroundPalette ? .caption2 : .caption }

    var body: some View {
        let percentage = download.percentage
        let measurementPercentage = usesBackgroundPalette || download.status != nil ? percentage : nil
        VStack(alignment: .leading, spacing: 4) {
            heading(status: download.isPaused ? nil : download.status, percentage: percentage)
            if let fraction = download.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(usesBackgroundPalette ? .mini : .small)
                    .scaleEffect(x: 1, y: usesBackgroundPalette ? 0.55 : 1)
                    .frame(height: usesBackgroundPalette ? 4 : nil)
            }
            if download.amount != nil || measurementPercentage != nil {
                measurements(percentage: measurementPercentage)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.primary)
        .modifier(AdaptiveForegroundProtection(isText: true, isEnabled: usesBackgroundPalette))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([target, download.title].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue([download.status, percentage, download.amount].compactMap { $0 }.joined(separator: ", "))
    }

    private var title: some View {
        Text(verbatim: download.title)
            .font(usesBackgroundPalette ? LauncherControlMetrics.titleFont : .subheadline.weight(.semibold))
            .layoutPriority(1)
    }

    @ViewBuilder
    private func heading(status: String?, percentage: String?) -> some View {
        if usesBackgroundPalette {
            if let status {
                compactRow(title, statusText(status))
            } else {
                title.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                title
                Spacer(minLength: 0)
                if let status {
                    statusText(status)
                        .multilineTextAlignment(.trailing)
                } else if let percentage {
                    percentageText(percentage)
                }
            }
        }
    }

    private func measurements(percentage: String?) -> some View {
        Group {
            if usesBackgroundPalette, let amount = download.amount, let percentage {
                compactRow(Text(verbatim: amount).monospacedDigit(), percentageText(percentage))
            } else {
                HStack(spacing: 8) {
                    if let amount = download.amount {
                        Text(verbatim: amount)
                            .monospacedDigit()
                    }
                    if let percentage {
                        Spacer(minLength: 0)
                        percentageText(percentage)
                    }
                }
            }
        }
        .font(detailFont)
        .foregroundStyle(.secondary)
    }

    private func compactRow<Leading: View, Trailing: View>(_ leading: Leading, _ trailing: Trailing) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                leading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                trailing.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 2) {
                leading
                trailing
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func statusText(_ status: String) -> some View {
        Text(verbatim: status)
            .font(detailFont)
            .foregroundStyle(.secondary)
    }

    private func percentageText(_ percentage: String) -> some View {
        Text(verbatim: percentage)
            .font(detailFont.weight(.semibold))
            .monospacedDigit()
            .fixedSize()
    }
}

struct LauncherProgressSurface: ViewModifier {
    var compact = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, compact ? 10 : 14)
            .frame(width: LauncherControlMetrics.actionSize.width)
            .frame(minHeight: compact ? 58 : 84)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(DarkGlassSurface(interactive: false))
    }
}
