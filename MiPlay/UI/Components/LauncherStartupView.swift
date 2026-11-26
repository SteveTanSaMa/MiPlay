import AppKit
import SwiftUI

struct LauncherStartupView: View {
    let lines: [StartupLogLine]
    let isReady: Bool
    var failure: String? = nil
    var progress: OperationProgressPresentation? = nil
    var onIntroFinished: () -> Void = {}
    let retry: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var printedLineIDs: Set<StartupLogLine.ID> = []
    @State private var logoLineIDs: [StartupLogLine.ID] = []
    @State private var lastPrintedAt: ContinuousClock.Instant?
    @State private var stage = Stage.logging
    @State private var introFinished = false

    private static let consoleLocale = Locale(identifier: "en_US")
    private static let statusColumnWidth: CGFloat = 126
    private static let logColumnSpacing: CGFloat = 14
    private static let logoFadeDuration = 0.36

    private enum Stage { case logging, complete, logo }

    private struct Presentation: Equatable {
        let lineIDs: [StartupLogLine.ID]
        let isReady: Bool
        let hasFailed: Bool
        let reduceMotion: Bool
    }

    private var visibleLines: ArraySlice<StartupLogLine> {
        lines.filter { printedLineIDs.contains($0.id) }.suffix(failure == nil ? 14 : 10)
    }

    private var showsLogo: Bool { stage == .logo && isReady && failure == nil }

    private var presentationLineIDs: [StartupLogLine.ID] {
        showsLogo ? logoLineIDs : lines.map(\.id)
    }

    private var measuredProgress: OperationProgressPresentation? {
        guard stage == .logging, let progress, progress.fraction != nil || progress.transfer != nil else { return nil }
        return progress
    }

    var body: some View {
        let presentation = Presentation(
            lineIDs: presentationLineIDs, isReady: isReady,
            hasFailed: failure != nil, reduceMotion: reduceMotion
        )
        ZStack {
            Color(red: 0.032, green: 0.039, blue: 0.053)
            RadialGradient(
                colors: [Color(red: 0.073, green: 0.098, blue: 0.136), .clear],
                center: .center, startRadius: 30, endRadius: 500
            )

            console
                .opacity(showsLogo ? 0 : 1)
                .allowsHitTesting(!showsLogo)
                .accessibilityHidden(showsLogo)

            brand
                .opacity(showsLogo ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(!showsLogo)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Self.consoleLocale)
        .task(id: presentation) { await present(presentation) }
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(visibleLines, id: \.id) { line in
                    logRow(line.message, status: line.status)
                        .transition(.opacity)
                }

                if isReady, stage != .logging {
                    Divider().overlay(.white.opacity(0.10))
                    logRow("MiPlay is ready", status: .succeeded, showsBadge: reduceMotion)
                        .transition(.opacity)
                }
            }
            if let failure {
                failureDetails(failure)
            } else if let measuredProgress {
                progressDetails(measuredProgress)
                    .frame(maxWidth: 320, alignment: .leading)
                    .padding(.leading, Self.statusColumnWidth + Self.logColumnSpacing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .frame(width: 960, height: 540, alignment: .topLeading)
        .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 28)
        .opacity(printedLineIDs.isEmpty && stage == .logging && failure == nil && measuredProgress == nil ? 0 : 1)
    }

    private func logRow(_ message: String, status: StartupLogLine.Status, showsBadge: Bool = false) -> some View {
        let style = logStyle(status)
        return HStack(alignment: .firstTextBaseline, spacing: Self.logColumnSpacing) {
            Text(verbatim: "[ \(style.label) ]")
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(style.color)
                .frame(width: Self.statusColumnWidth, alignment: .leading)

            Text(verbatim: message)
                .font(.system(size: 15, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if showsBadge, let badgeImage {
                Spacer(minLength: 0)
                Image(nsImage: badgeImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: message))
        .accessibilityValue(Text(verbatim: style.label))
    }

    private func logStyle(_ status: StartupLogLine.Status) -> (label: String, color: Color) {
        switch status {
        case .running:
            return ("RUNNING", Color(red: 0.48, green: 0.75, blue: 0.93))
        case .succeeded:
            return ("OK", Color(red: 0.48, green: 0.85, blue: 0.67))
        case .background:
            return ("BACKGROUND", Color(red: 0.68, green: 0.72, blue: 0.81))
        case .failed:
            return ("FAILED", Color(red: 0.97, green: 0.63, blue: 0.55))
        }
    }

    private var badgeImage: NSImage? {
        NSImage(named: "DockIconDark") ?? Bundle.main.image(forResource: "DockIconDark")
    }

    private var brand: some View {
        VStack(spacing: 16) {
            if let badgeImage {
                Image(nsImage: badgeImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 108, height: 108)
                    .shadow(color: .cyan.opacity(0.16), radius: 24, y: 5)
                    .accessibilityHidden(true)
            }

            Text(verbatim: "MiPlay")
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .tracking(-1.2)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func present(_ presentation: Presentation) async {
        guard !introFinished, !Task.isCancelled else { return }
        printedLineIDs.formIntersection(presentation.lineIDs)
        let pending = presentation.lineIDs.filter { !printedLineIDs.contains($0) }

        if presentation.hasFailed || !presentation.isReady || !pending.isEmpty {
            stage = .logging
        }
        if presentation.reduceMotion {
            printedLineIDs = Set(presentation.lineIDs)
        }

        let clock = ContinuousClock()
        do {
            if !presentation.reduceMotion {
                for id in pending {
                    if let lastPrintedAt {
                        try await clock.sleep(until: lastPrintedAt.advanced(by: .milliseconds(78)))
                    }
                    try Task.checkCancellation()
                    withAnimation(.easeOut(duration: 0.10)) { _ = printedLineIDs.insert(id) }
                    lastPrintedAt = clock.now
                }
            }
            guard presentation.isReady, !presentation.hasFailed else { return }
            try Task.checkCancellation()

            if presentation.reduceMotion {
                stage = .complete
                try await clock.sleep(for: .milliseconds(110))
            } else {
                if let lastPrintedAt {
                    try await clock.sleep(until: lastPrintedAt.advanced(by: .milliseconds(112)))
                }
                withAnimation(.easeOut(duration: 0.10)) { stage = .complete }
                try await clock.sleep(for: .milliseconds(210))
                withAnimation(.easeInOut(duration: Self.logoFadeDuration)) {
                    logoLineIDs = presentation.lineIDs
                    stage = .logo
                }
                try await clock.sleep(for: .seconds(Self.logoFadeDuration))
                try await clock.sleep(for: .seconds(1))
            }

            try Task.checkCancellation()
            introFinished = true
            onIntroFinished()
        } catch {
            return
        }
    }

    private func progressDetails(_ progress: OperationProgressPresentation) -> some View {
        let percentage = progress.fraction?.formatted(
            .percent.precision(.fractionLength(0)).rounded(rule: .down).locale(Self.consoleLocale)
        )
        let amount = progress.transfer?.amount
        let speed = progress.transfer?.speed
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: progress.title)
                    .fontWeight(.semibold)
                Spacer(minLength: 0)
                if let percentage {
                    Text(verbatim: percentage)
                        .monospacedDigit()
                        .fixedSize()
                }
            }
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
            if amount != nil || speed != nil {
                HStack(spacing: 8) {
                    if let amount { Text(verbatim: amount) }
                    if let speed {
                        Spacer(minLength: 0)
                        Text(verbatim: speed)
                    }
                }
                .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13, design: .monospaced))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: progress.title))
        .accessibilityValue(Text(verbatim: [percentage, amount, speed].compactMap { $0 }.joined(separator: ", ")))
    }

    private func failureDetails(_ failure: String) -> some View {
        let title = "Wine environment setup failed"
        return VStack(alignment: .leading, spacing: 10) {
            Divider().overlay(.white.opacity(0.10))
            Label {
                Text(verbatim: title)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.headline)
            if !failure.isEmpty, failure != title {
                ViewThatFits(in: .vertical) {
                    failureText(failure)
                    ScrollView { failureText(failure) }.frame(height: 130)
                }
                .frame(maxHeight: 130)
                .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: retry) { Text(verbatim: "Retry") }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func failureText(_ failure: String) -> some View {
        Text(verbatim: failure)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
