import SwiftUI

struct LauncherStartupView: View {
    let lines: [StartupLogLine]
    var failure: String? = nil
    var progress: OperationProgressPresentation? = nil
    let retry: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var revealedCount = 1
    @State private var lastReveal: ContinuousClock.Instant?

    private struct Transcript: Equatable {
        let count: Int
        let showsAll: Bool
    }

    private static let consoleFont = Font.system(size: 15, design: .monospaced)
    private static let timestampWidth: CGFloat = 200
    private static let statusWidth: CGFloat = 80
    private static let columnSpacing: CGFloat = 8
    private static let messageIndent: CGFloat =
        timestampWidth + columnSpacing + statusWidth + columnSpacing

    private static let mint = Color(red: 0.51, green: 0.88, blue: 0.66)
    private static let cyan = Color(red: 0.49, green: 0.77, blue: 0.95)
    private static let salmon = Color(red: 1.0, green: 0.65, blue: 0.57)
    private static let info = Color(red: 0.70, green: 0.75, blue: 0.80)

    /// systemd-style console output updates a unit in place; it does not print a
    /// second line for every state transition. Keep the first timestamp so the
    /// dmesg offset stays stable while the row turns from "running" to "OK".
    private var bootLines: [StartupLogLine] {
        var merged: [StartupLogLine] = []
        for line in lines {
            if let last = merged.last,
               last.step == line.step,
               last.status == .running || last.status == .background {
                merged[merged.count - 1] = StartupLogLine(
                    id: last.id,
                    step: line.step,
                    message: line.message,
                    status: line.status,
                    timestamp: last.timestamp
                )
            } else {
                merged.append(line)
            }
        }
        return merged
    }

    private var transcript: Transcript {
        Transcript(count: bootLines.count, showsAll: reduceMotion || failure != nil)
    }

    private var visibleLines: ArraySlice<StartupLogLine> {
        bootLines.prefix(transcript.showsAll ? bootLines.count : revealedCount)
    }

    /// A bare phase title duplicates the running log row. Only add the console
    /// progress block when it carries a measurement or a detail the log lacks.
    private var showsProgress: Bool {
        guard let progress else { return false }
        return progress.state != .working
            || progress.fraction != nil
            || progress.transfer != nil
            || progress.note?.isEmpty == false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 18)
            log
        }
        .padding(.horizontal, 44)
        .padding(.top, 34)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.black.ignoresSafeArea())
        .overlay {
            if !reduceTransparency, contrast == .standard {
                ScanlineOverlay()
            }
        }
        .environment(\.colorScheme, .dark)
        .task(id: transcript) { await reveal(transcript) }
    }

    // MARK: - Header

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
    }

    private var versionLabel: String {
        appVersion.isEmpty ? "MiPlay (tty1)" : "MiPlay \(appVersion) (tty1)"
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: versionLabel)
                .fontWeight(.semibold)
                .foregroundStyle(.white.opacity(0.92))
            Spacer(minLength: 12)
            Text(verbatim: "boot")
                .foregroundStyle(.white.opacity(0.34))
        }
        .font(Self.consoleFont)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: versionLabel))
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Log

    private var log: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(visibleLines) { line in
                    row(line)
                        .transition(reduceMotion ? .identity : .opacity)
                }
                if let failure {
                    failureDetails(failure)
                        .padding(.top, 14)
                } else if let progress, showsProgress {
                    consoleProgress(progress)
                        .padding(.top, 14)
                }
                if failure == nil && !showsProgress {
                    cursorLine
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.topLeading, for: .alignment)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ line: StartupLogLine) -> some View {
        let status = style(for: line.status)
        return HStack(alignment: .firstTextBaseline, spacing: Self.columnSpacing) {
            Text(verbatim: timestampText(for: line))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white.opacity(0.42))
                .frame(width: Self.timestampWidth, alignment: .leading)
            statusLabel(for: line)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: unitName(for: line.step) + ":")
                    .foregroundStyle(.white.opacity(0.38))
                    .fixedSize(horizontal: true, vertical: false)
                Text(verbatim: line.message)
                    .foregroundStyle(status.messageColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(Self.consoleFont)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: line.message))
        .accessibilityValue(Text(verbatim: status.label))
    }

    private func timestampText(for line: StartupLogLine) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: line.timestamp
        )
        return String(
            format: "[%04d-%02d-%02d %02d:%02d:%02d]",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
    }

    private func unitName(for step: String) -> String {
        switch step {
        case "launcher": return "miplay-launcher.service"
        case "settings": return "miplay-settings.service"
        case "library": return "miplay-library.service"
        case "backgroundCache": return "miplay-media-cache.service"
        case "wine": return "miplay-wine.service"
        case "background": return "miplay-background.service"
        case "version": return "miplay-update-check.service"
        case "predownload": return "miplay-predownload.service"
        default: return "miplay-\(step).service"
        }
    }

    @ViewBuilder
    private func statusLabel(for line: StartupLogLine) -> some View {
        let status = style(for: line.status)
        Group {
            if line.status == .running, !reduceMotion {
                TimelineView(.periodic(from: .now, by: 0.18)) { context in
                    Text(verbatim: spinnerLabel(at: context.date))
                }
            } else {
                Text(verbatim: status.text)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .fontWeight(.semibold)
        .foregroundStyle(status.color)
        .frame(width: Self.statusWidth, alignment: .leading)
    }

    private func spinnerLabel(at date: Date) -> String {
        let frames = ["|", "/", "-", "\\"]
        let index = Int(date.timeIntervalSinceReferenceDate / 0.18) % frames.count
        return "[  \(frames[index])   ]"
    }

    private func style(for status: StartupLogLine.Status) -> (text: String, label: String, color: Color, messageColor: Color) {
        switch status {
        case .running:
            return ("[  ..  ]", "RUNNING", Self.cyan, .white.opacity(0.92))
        case .succeeded:
            return ("[  OK  ]", "OK", Self.mint, .white.opacity(0.78))
        case .background:
            return ("[ INFO ]", "BACKGROUND", Self.info, .white.opacity(0.56))
        case .failed:
            return ("[FAILED]", "FAILED", Self.salmon, .white.opacity(0.92))
        }
    }

    // MARK: - Cursor

    @ViewBuilder
    private var cursorLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: ">")
                .foregroundStyle(Self.mint)
            if reduceMotion {
                blockCursor
            } else {
                TimelineView(.periodic(from: .now, by: 0.53)) { context in
                    let isOn = Int(context.date.timeIntervalSinceReferenceDate / 0.53).isMultiple(of: 2)
                    blockCursor.opacity(isOn ? 1 : 0.12)
                }
            }
        }
        .font(Self.consoleFont)
        .accessibilityHidden(true)
    }

    private var blockCursor: some View {
        Text(verbatim: "█")
            .foregroundStyle(Self.mint)
    }

    // MARK: - Progress

    private func consoleProgress(_ progress: OperationProgressPresentation) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: Self.columnSpacing) {
                Text(verbatim: "")
                    .frame(width: Self.timestampWidth, alignment: .leading)
                progressStatusLabel(progress.state)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "miplay-boot.service:")
                        .foregroundStyle(.white.opacity(0.38))
                        .fixedSize(horizontal: true, vertical: false)
                    Text(verbatim: progressTitle(progress))
                        .foregroundStyle(.white.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if progress.fraction != nil || progress.transfer != nil {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    if let fraction = progress.fraction {
                        meter(fraction)
                    }
                    if let transfer = progress.transfer {
                        if let amount = transfer.amount {
                            Text(verbatim: amount)
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        if let speed = transfer.speed {
                            Text(verbatim: speed)
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                }
                .padding(.leading, Self.messageIndent)
            }
            if let note = progress.note, !note.isEmpty {
                Text(verbatim: note)
                    .foregroundStyle(.white.opacity(0.50))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Self.messageIndent)
            }
        }
        .font(Self.consoleFont)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: progressTitle(progress)))
        .accessibilityValue(Text(verbatim: progressAccessibility(progress)))
    }

    @ViewBuilder
    private func progressStatusLabel(_ state: OperationProgressPresentation.State) -> some View {
        Group {
            switch state {
            case .working:
                if reduceMotion {
                    Text(verbatim: "[  ..  ]")
                } else {
                    TimelineView(.periodic(from: .now, by: 0.18)) { context in
                        Text(verbatim: spinnerLabel(at: context.date))
                    }
                }
            case .queued, .waiting:
                Text(verbatim: "[ WAIT ]")
            case .stopping:
                Text(verbatim: "[ STOP ]")
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .fontWeight(.semibold)
        .foregroundStyle(state == .stopping ? Self.salmon : Self.cyan)
        .frame(width: Self.statusWidth, alignment: .leading)
    }

    private func progressTitle(_ progress: OperationProgressPresentation) -> String {
        if let context = progress.context, !context.isEmpty, context != progress.title {
            return "\(context): \(progress.title)"
        }
        return progress.title
    }

    private func progressAccessibility(_ progress: OperationProgressPresentation) -> String {
        var parts: [String] = []
        if let fraction = progress.fraction {
            parts.append("\(Int((fraction * 100).rounded(.down)))%")
        }
        if let detail = progress.detail {
            parts.append(detail)
        }
        return parts.joined(separator: ", ")
    }

    private func meter(_ fraction: Double) -> some View {
        let cells = 36
        let filled = max(0, min(cells, Int((fraction * Double(cells)).rounded())))
        return HStack(spacing: 0) {
            Text(verbatim: "[")
                .foregroundStyle(.white.opacity(0.50))
            Text(verbatim: String(repeating: "#", count: filled))
                .foregroundStyle(Self.mint)
            Text(verbatim: String(repeating: "-", count: cells - filled))
                .foregroundStyle(.white.opacity(0.20))
            Text(verbatim: "]")
                .foregroundStyle(.white.opacity(0.50))
            Text(verbatim: " " + String(format: "%3d%%", Int((fraction * 100).rounded(.down))))
                .foregroundStyle(.white.opacity(0.62))
        }
        .font(Self.consoleFont)
        .accessibilityHidden(true)
    }

    // MARK: - Failure

    private func failureDetails(_ failure: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: Self.columnSpacing) {
                Text(verbatim: "")
                    .frame(width: Self.timestampWidth, alignment: .leading)
                Text(verbatim: "[FAILED]")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .fontWeight(.semibold)
                    .foregroundStyle(Self.salmon)
                    .frame(width: Self.statusWidth, alignment: .leading)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "miplay-wine.service:")
                        .foregroundStyle(.white.opacity(0.38))
                        .fixedSize(horizontal: true, vertical: false)
                    Text(verbatim: L10n.text("Wine 环境准备失败"))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
            if !failure.isEmpty {
                Text(verbatim: failure)
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, Self.messageIndent)
            }
            Button(L10n.text("重试"), action: retry)
                .buttonStyle(.borderedProminent)
                .tint(Self.mint)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .padding(.leading, Self.messageIndent)
        }
        .font(Self.consoleFont)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Reveal

    private func reveal(_ transcript: Transcript) async {
        guard !Task.isCancelled else { return }
        if transcript.showsAll {
            revealedCount = max(1, transcript.count)
            lastReveal = nil
            return
        }
        // Keep the live tail within a short burst even if the window reopens mid-boot.
        revealedCount = min(max(1, transcript.count), max(revealedCount, transcript.count - 12))
        let clock = ContinuousClock()
        do {
            while revealedCount < transcript.count {
                let previous = lastReveal ?? clock.now
                lastReveal = previous
                let deadline = previous.advanced(by: .milliseconds(90))
                try await clock.sleep(until: deadline)
                try Task.checkCancellation()
                withAnimation(.easeOut(duration: 0.10)) { revealedCount += 1 }
                lastReveal = clock.now
            }
        } catch {
            return
        }
    }
}

/// A restrained CRT scanline wash: one dim line every few points. It only
/// darkens glyphs, never the pure-black background, and is disabled for
/// increased contrast or reduced transparency.
private struct ScanlineOverlay: View {
    var body: some View {
        Canvas { context, size in
            var y: CGFloat = 0
            while y < size.height {
                context.fill(
                    Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                    with: .color(.black.opacity(0.16))
                )
                y += 4
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
