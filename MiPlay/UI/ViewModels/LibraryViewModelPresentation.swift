//
//  LibraryViewModelPresentation.swift
//  MiPlay
//

import Foundation

// Source: Architecture Design -> ViewModel Layer -> LibraryViewModel
// Presentation-only derived state for the main window.
extension LibraryViewModel {
    var isPreparingStartup: Bool {
        startupPhase != .ready || isLoading
    }

    var startupFailureDetail: String? {
        guard isPreparingStartup, isInitialized, !isRetryingStartup, let startupFailure else { return nil }
        return WinePreparationFailurePresentation.message(startupFailure)
    }

    var firstRunWineProgress: OperationProgressPresentation? {
        guard isPreparingStartup, startupFailureDetail == nil else { return nil }
        return .init(title: L10n.text(startupWinePhase ?? "正在准备…"),
                     fraction: startupProgress,
                     transfer: startupWineTransfer.flatMap(OperationProgressPresentation.Transfer.init),
                     state: startupOperationState)
    }

    var startupOperationProgress: OperationProgressPresentation? {
        guard isPreparingStartup, startupFailureDetail == nil else { return nil }
        let phase = startupFailure == nil ? startupDetail : "Checking the Wine environment"
        return .init(title: phase ?? "Preparing MiPlay",
                     fraction: startupProgress,
                     transfer: startupWineTransfer.flatMap {
                         OperationProgressPresentation.Transfer($0, locale: Locale(identifier: "en_US")) { "\($0)/s" }
                     },
                     state: startupFailure == nil ? startupOperationState : .working)
    }

    var selectedRecoveryRecord: RecoveryRecord? {
        guard let selectedGameId else { return nil }
        return recoveryRecords.first { $0.gameID == selectedGameId && $0.resolvedAt == nil }
    }

    var primaryOperationProgress: OperationProgressPresentation? {
        guard !isPreparingStartup else { return nil }
        if let launchProgress {
            return .init(title: launchProgress.phase, fraction: launchProgress.progress, state: launchProgress.state,
                         context: launchProgress.state == .working ? nil : L10n.text("启动游戏"))
        }
        return primaryButtonState.isLoading ? .init(title: primaryButtonState.label) : nil
    }

    func operationProgress(for task: ScheduledTask) -> OperationProgressPresentation {
        .init(task: task, tick: task.gameId.flatMap { gameDownloadProgress[$0] })
    }

    var primaryDetail: String? {
        guard !isPreparingStartup else { return nil }
        if launchProgress != nil, let progress = primaryOperationProgress {
            let percentage = progress.fraction?.formatted(
                .percent.precision(.fractionLength(0)).rounded(rule: .down).locale(L10n.locale)
            )
            return [progress.title, percentage].compactMap { $0 }.joined(separator: " · ")
        }
        if selectedRecoveryRecord != nil { return nil }
        if selectedGame?.state == .gameUpdating || primaryButtonState.action == .resumeDownload, let id = selectedGameId,
           let task = gameDownloadTasks[id], !GameDownloadPresentation.isActive(task) {
            return downloadDetail(for: task)
        }
        return nil
    }

    func downloadDetail(for task: ScheduledTask) -> String {
        var lines: [String] = []
        switch task.state {
        case .pending, .running:
            lines.append(L10n.text(task.phaseDescription))
            if let detail = operationProgress(for: task).detail { lines.append(detail) }
        case .cancelled:
            lines.append(GameDownloadPresentation.pausedMessage(for: task, game: games.first { $0.id == task.gameId }))
        case .failed:
            lines.append(task.error.map { L10n.text($0) } ?? L10n.text("游戏下载未完成"))
        case .completed:
            lines.append(L10n.text(task.phaseDescription))
        }
        if let recovery = task.recovery, task.state != .completed {
            lines.append(L10n.text(recovery))
        }
        return lines.joined(separator: "\n")
    }
}

/// Startup uses fixed English summaries. The task and application log retain the original detail.
enum WinePreparationFailurePresentation {
    static func message(_ detail: String) -> String {
        let normalized = detail.lowercased()
        if normalized.contains("api rate limit exceeded") || normalized.contains("ratelimitremaining=0") {
            return "GitHub rate limit reached. Try again later. Devices sharing a public IP also share its request limit."
        }
        if normalized.contains("磁盘空间不足") || normalized.contains("no space left on device") {
            return "Free up disk space, then retry."
        }
        if detail == L10n.text("Wine 环境准备已取消") {
            return "Wine setup was canceled. Select Retry to start again."
        }
        return "Wine setup did not finish. Select Retry to try again."
    }
}
