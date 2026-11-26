import Accessibility
import AppKit
import Combine
import SwiftUI

struct ToastMessage: Identifiable {
    enum Kind {
        case information
        case success
        case warning
        case error

        var symbol: String {
            switch self {
            case .information: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }

        var color: Color {
            switch self {
            case .information: return .blue
            case .success: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }
    }

    let id = UUID()
    let title: String
    let detail: String?
    let kind: Kind

    var announcement: String {
        [title, detail].compactMap { $0 }.joined(separator: "\n")
    }

    var duration: Duration {
        .seconds(detail == nil ? 6 : 10)
    }

    func matchesContent(of other: Self) -> Bool {
        title == other.title && detail == other.detail && kind == other.kind
    }
}

@MainActor
final class ToastCenter {
    private let subject = PassthroughSubject<ToastMessage, Never>()

    var messages: AnyPublisher<ToastMessage, Never> { subject.eraseToAnyPublisher() }

    func show(_ title: String, detail: String? = nil, kind: ToastMessage.Kind = .information) {
        subject.send(ToastMessage(title: title, detail: detail?.isEmpty == false ? detail : nil, kind: kind))
    }
}

extension View {
    func toastPresenter(_ center: ToastCenter, alignment: Alignment, insets: EdgeInsets) -> some View {
        modifier(ToastPresenter(center: center, alignment: alignment, insets: insets))
    }
}

private struct ToastPresenter: ViewModifier {
    let center: ToastCenter
    let alignment: Alignment
    let insets: EdgeInsets

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowReference = WindowReference()
    @State private var current: ToastMessage?
    @State private var pending: [ToastMessage] = []

    private var visibleWindow: NSWindow? {
        guard let window = windowReference.window, window.isVisible, !window.isMiniaturized,
              window.isOnActiveSpace else { return nil }
        return window
    }

    func body(content: Content) -> some View {
        let message = current
        content
            .background {
                WindowRegistrar { windowReference.window = $0 }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: alignment) {
                if let message {
                    ToastBanner(message: message) { dismiss(message.id) }
                        .padding(insets)
                        .transition(.opacity)
                }
            }
            .onReceive(center.messages, perform: enqueue)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification))) { notification in
                    guard (notification.object as? NSWindow) === windowReference.window else { return }
                    reset()
                }
            .onDisappear(perform: reset)
            .task(id: message?.id) {
                guard let message, !Task.isCancelled else { return }
                if visibleWindow?.isKeyWindow == true {
                    var announcement = AttributedString(message.announcement)
                    announcement.accessibilitySpeechAnnouncementPriority = .low
                    AccessibilityNotification.Announcement(announcement).post()
                }
                try? await Task.sleep(for: message.duration)
                guard !Task.isCancelled else { return }
                dismiss(message.id)
            }
    }

    private func enqueue(_ message: ToastMessage) {
        guard visibleWindow != nil else { return }
        if let current {
            guard !current.matchesContent(of: message),
                  !pending.contains(where: { $0.matchesContent(of: message) }) else { return }
            if pending.count == 3 { pending.removeFirst() }
            pending.append(message)
        } else {
            setCurrent(message)
        }
    }

    private func dismiss(_ id: ToastMessage.ID) {
        guard current?.id == id else { return }
        guard visibleWindow != nil else {
            reset()
            return
        }
        setCurrent(pending.isEmpty ? nil : pending.removeFirst())
    }

    private func setCurrent(_ message: ToastMessage?) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            current = message
        }
    }

    private func reset() {
        current = nil
        pending.removeAll()
    }

    private final class WindowReference {
        weak var window: NSWindow?
    }
}

private struct ToastBanner: View {
    let message: ToastMessage
    let dismiss: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private let shape = RoundedRectangle(cornerRadius: 14)

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: message.kind.symbol)
                .foregroundStyle(message.kind.color)
                .font(.title3)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: message.title)
                    .font(.headline)
                    .lineLimit(2)
                if let detail = message.detail {
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .help(message.announcement)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message.announcement)

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("关闭提示"))
            .help(L10n.text("关闭提示"))
        }
        .padding(12)
        .frame(width: 360, alignment: .leading)
        .background {
            if reduceTransparency || contrast == .increased {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else {
                shape.fill(.thickMaterial)
            }
        }
        .overlay {
            shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.4 : 0.12))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
    }
}
