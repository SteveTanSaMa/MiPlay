import SwiftUI

struct FirstRunDownloadProgress: View {
    let wine: FirstRunResourceStatus
    let media: FirstRunResourceStatus

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private struct Stage {
        let title: String
        let symbol: String
        var resource: String?
        var detail: String?
        var fraction: Double?
        var indeterminate = false
        var showsLeadingEdge = false

        init(title: String, symbol: String, resource: String? = nil,
             detail: String? = nil, fraction: Double? = nil) {
            self.title = title
            self.symbol = symbol
            self.resource = resource
            self.detail = detail
            self.fraction = fraction
        }

        init(resource: String, operation: OperationProgressPresentation) {
            self.init(title: operation.title, symbol: "arrow.down.circle", resource: resource,
                      detail: operation.detail, fraction: operation.fraction)
            indeterminate = operation.state == .working && operation.fraction == nil
            showsLeadingEdge = operation.state == .working && (operation.fraction ?? 1) < 1
        }
    }

    private var stage: Stage {
        if let failure = wine.failure {
            return .init(title: L10n.text("准备失败"), symbol: "exclamationmark.triangle",
                         resource: L10n.text("Wine 运行环境"), detail: failure)
        }
        // Prefer a transfer the user can measure. Wine leads when both tasks have equally detailed updates.
        if let background = media.operation,
           prominence(background) > prominence(wine.operation) {
            return .init(resource: L10n.text("主页背景素材"), operation: background)
        }
        if let operation = wine.operation {
            return .init(resource: L10n.text("Wine 运行环境"), operation: operation)
        }
        if wine.isReady {
            if media.isReady {
                return .init(title: L10n.text("资源已就绪"), symbol: "checkmark", fraction: 1)
            }
            if media.failure != nil {
                return .init(title: L10n.text("准备失败"), symbol: "exclamationmark.triangle",
                             resource: L10n.text("主页背景素材"), detail: L10n.text("可以进入主页，也可以重试背景下载。"))
            }
            return .init(title: L10n.text("正在等待主页背景"), symbol: "clock")
        }
        return .init(title: L10n.text("等待开始"), symbol: "arrow.down.to.line")
    }

    private func prominence(_ operation: OperationProgressPresentation?) -> Int {
        guard let operation else { return 0 }
        guard operation.state == .working else { return 1 }
        if operation.transfer != nil { return 4 }
        return operation.fraction == nil ? 2 : 3
    }

    var body: some View {
        let stage = stage
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .center, spacing: 13) {
                Image(systemName: stage.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(colorScheme == .dark ? Color.cyan : Color.blue)
                    .frame(width: 38, height: 38)
                    .background(.blue.opacity(colorScheme == .dark ? 0.18 : 0.10),
                                in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if let context = stage.resource {
                        Text(verbatim: context)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(verbatim: stage.title)
                        .font(.system(size: 19, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if let fraction = stage.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down).locale(L10n.locale))
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
            }
            FirstRunProgressTrack(fraction: stage.fraction, indeterminate: stage.indeterminate, showsLeadingEdge: stage.showsLeadingEdge)
                .id(stage.resource)
                .frame(height: 8)
                .accessibilityHidden(true)
            if let detail = stage.detail {
                Text(verbatim: detail)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background {
            ZStack {
                Color(nsColor: .controlBackgroundColor)
                LinearGradient(colors: [.blue.opacity(colorScheme == .dark ? 0.16 : 0.055),
                                        .cyan.opacity(colorScheme == .dark ? 0.07 : 0.035)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [.cyan.opacity(colorScheme == .dark ? 0.16 : 0.09),
                                        .blue.opacity(colorScheme == .dark ? 0.09 : 0.045), .clear],
                               center: UnitPoint(x: 0.92, y: -0.3), startRadius: 0, endRadius: 210)
            }
            .clipShape(RoundedRectangle(cornerRadius: 17))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(.blue.opacity(contrast == .increased ? 0.55 : 0.17))
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct FirstRunProgressTrack: View {
    let fraction: Double?
    let indeterminate: Bool
    let showsLeadingEdge: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private let fill = LinearGradient(colors: [.blue, .cyan], startPoint: .leading, endPoint: .trailing)

    var body: some View {
        GeometryReader { track in
            ZStack(alignment: .leading) {
                Capsule().fill(.primary.opacity(contrast == .increased ? 0.23 : 0.095))
                if let fraction {
                    Capsule()
                        .fill(fill)
                        .overlay(alignment: .trailing) {
                            if showsLeadingEdge {
                                LinearGradient(colors: [.clear, .white.opacity(0.3), .white.opacity(0.85)],
                                               startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 16)
                            }
                        }
                        .frame(width: track.size.width * fraction)
                        .clipShape(Capsule())
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: fraction)
                } else if indeterminate {
                    if reduceMotion {
                        highlight(in: track.size.width, position: 0.5)
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                            let time = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.6)
                            let position = 0.5 - 0.5 * cos(time * 2 * .pi / 2.6)
                            highlight(in: track.size.width, position: position)
                        }
                    }
                }
            }
        }
    }

    private func highlight(in width: CGFloat, position: CGFloat) -> some View {
        let segment = width * 0.23
        return Capsule()
            .fill(fill)
            .frame(width: segment)
            .shadow(color: .cyan.opacity(0.36), radius: 2)
            .offset(x: (width - segment) * position)
    }
}
