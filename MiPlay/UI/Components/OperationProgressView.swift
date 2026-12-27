import SwiftUI

struct OperationProgressView: View {
    let operation: OperationProgressPresentation
    let usesBackgroundPalette: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    init(
        _ operation: OperationProgressPresentation,
        usesBackgroundPalette: Bool = false
    ) {
        self.operation = operation
        self.usesBackgroundPalette = usesBackgroundPalette
    }

    init(title: String, fraction: Double? = nil, detail: String? = nil, usesBackgroundPalette: Bool = false) {
        self.init(.init(title: title, fraction: fraction, detail: detail), usesBackgroundPalette: usesBackgroundPalette)
    }

    private var context: String? {
        operation.context == operation.title ? nil : operation.context
    }

    private var percentage: String? {
        operation.fraction?.formatted(
            .percent.precision(.fractionLength(0)).rounded(rule: .down).locale(L10n.locale)
        )
    }

    private var hasMeasurements: Bool {
        operation.fraction != nil || operation.transfer != nil
    }

    private let statusFont: Font = .subheadline.weight(.semibold)
    private let detailFont: Font = .caption

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let context {
                Text(verbatim: context)
                    .font(detailFont.weight(.medium))
                    .foregroundStyle(.secondary)
                    .modifier(AdaptiveForegroundProtection(isText: true, isEnabled: usesBackgroundPalette))
            }
            statusLine
            if let fraction = operation.fraction {
                meter(fraction)
            }
            if let transfer = operation.transfer {
                transferMetrics(transfer)
            }
            if let note = operation.note, !note.isEmpty {
                Text(verbatim: note)
                    .font(detailFont)
                    .foregroundStyle(.secondary)
                    .modifier(AdaptiveForegroundProtection(isText: true, isEnabled: usesBackgroundPalette))
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: usesBackgroundPalette || hasMeasurements || context != nil ? .leading : .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([context, operation.title].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue([
            percentage ?? (operation.state == .working ? L10n.text("进行中") : nil),
            operation.detail,
        ].compactMap { $0 }.joined(separator: ", "))
    }

    private var statusLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if operation.fraction == nil {
                activityIndicator
                    .alignmentGuide(.firstTextBaseline) { dimensions in
                        dimensions[VerticalAlignment.center] + 4
                    }
            }
            Text(verbatim: operation.title)
                .font(statusFont)
                .layoutPriority(1)
                .modifier(AdaptiveForegroundProtection(isText: true, isEnabled: usesBackgroundPalette))
            if let percentage {
                Spacer(minLength: 2)
                Text(verbatim: percentage)
                    .font(statusFont)
                    .monospacedDigit()
                    .fixedSize()
                    .modifier(AdaptiveForegroundProtection(isText: true, isEnabled: usesBackgroundPalette))
            }
        }
    }

    private var activityIndicator: some View {
        Group {
            switch operation.state {
            case .queued, .waiting:
                Image(systemName: "clock")
            case .stopping:
                Image(systemName: "pause.circle")
            case .working:
                if reduceMotion {
                    Image(systemName: "ellipsis.circle")
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                }
            }
        }
        .font(.system(size: 14, weight: .medium))
        .frame(width: 16, height: 16)
        .modifier(AdaptiveForegroundProtection(isEnabled: usesBackgroundPalette))
        .accessibilityHidden(true)
    }

    private func meter(_ fraction: Double) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.primary.opacity(contrast == .increased ? 0.35 : 0.16))
                Capsule()
                    .fill(.tint)
                    .frame(width: geometry.size.width * fraction)
            }
        }
        .frame(height: usesBackgroundPalette ? 6 : 5)
        .modifier(AdaptiveForegroundProtection(isEnabled: usesBackgroundPalette))
        .accessibilityHidden(true)
    }

    private func transferMetrics(_ transfer: OperationProgressPresentation.Transfer) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                if let amount = transfer.amount {
                    Text(verbatim: amount)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if let speed = transfer.speed {
                    if transfer.amount != nil { Spacer(minLength: 2) }
                    Text(verbatim: speed)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                if let amount = transfer.amount {
                    Text(verbatim: amount)
                }
                if let speed = transfer.speed {
                    Text(verbatim: speed)
                }
            }
        }
        .font(detailFont)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .modifier(AdaptiveForegroundProtection(isText: true, isEnabled: usesBackgroundPalette))
    }
}
