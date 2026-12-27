import SwiftUI

struct FirstRunDownloadView: View {
    let libraryViewModel: LibraryViewModel
    let settings: SettingsViewModel
    let setupStarted: Bool
    let isStartingSetup: Bool
    let setupError: String?
    let onStartSetup: () -> Void
    let onRetryMedia: () -> Void
    let onFinish: () -> Void

    private var failure: String? {
        setupError ?? (libraryViewModel.startupFailureDetail == nil ? nil : libraryViewModel.startupFailure)
    }

    private var wine: FirstRunResourceStatus {
        if let failure { return .failed(failure) }
        if setupStarted && !libraryViewModel.isPreparingStartup {
            return .ready
        }
        if setupStarted || isStartingSetup {
            return .working(libraryViewModel.firstRunWineProgress ?? .init(title: L10n.text("正在准备…")))
        }
        return .waiting
    }

    private var media: FirstRunResourceStatus {
        switch libraryViewModel.firstRunMediaState {
        case .waiting: .waiting
        case let .working(operation): .working(operation)
        case .ready: .ready
        case let .failed(detail): .failed(detail)
        }
    }

    var body: some View {
        let canFinish = wine.isReady && (media.isReady || media.failure != nil)
        let isRunning = isStartingSetup || (setupStarted && failure == nil && !canFinish)
        FirstRunDownloadPage(
            selection: Binding(get: { settings.firstRunWineSelection },
                               set: { settings.firstRunWineSelection = $0 }),
            canSelectWine: !isStartingSetup && (!setupStarted || failure != nil),
            wine: wine,
            media: media,
            primaryTitle: primaryTitle(canFinish: canFinish, isRunning: isRunning),
            primaryDisabled: isRunning || (!canFinish && failure == nil && settings.firstRunWineSelection == nil),
            onPrimary: canFinish ? onFinish : onStartSetup,
            onRetryMedia: onRetryMedia
        )
    }

    private func primaryTitle(canFinish: Bool, isRunning: Bool) -> String {
        if canFinish { return L10n.text("进入主页") }
        if failure != nil { return L10n.text("重试") }
        if isRunning { return L10n.text("正在准备…") }
        return L10n.text("开始下载")
    }
}

enum FirstRunResourceStatus: Equatable {
    case waiting
    case working(OperationProgressPresentation)
    case ready
    case failed(String)

    var isReady: Bool { self == .ready }

    var failure: String? {
        if case let .failed(detail) = self { return detail }
        return nil
    }

    var operation: OperationProgressPresentation? {
        if case let .working(operation) = self { return operation }
        return nil
    }

    var title: String {
        switch self {
        case .waiting: L10n.text("等待中")
        case let .working(operation): operation.state == .working ? L10n.text("进行中") : operation.title
        case .ready: L10n.text("已就绪")
        case .failed: L10n.text("准备失败")
        }
    }

    var symbol: String {
        switch self {
        case .waiting: "clock"
        case .working: "arrow.down.circle"
        case .ready: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .waiting: .secondary
        case .working: .blue
        case .ready: .green
        case .failed: .orange
        }
    }
}
