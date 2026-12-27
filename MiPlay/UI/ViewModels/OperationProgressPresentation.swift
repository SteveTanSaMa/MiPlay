import Foundation

struct OperationProgressPresentation: Equatable {
    nonisolated enum State: Equatable, Sendable {
        case working
        case queued
        case waiting
        case stopping
    }

    nonisolated struct Transfer: Equatable, Sendable {
        let amount: String?
        let speed: String?

        init?(_ transfer: TaskDownloadProgress) {
            self.init(transfer, locale: L10n.locale) { L10n.text("%@/秒", $0) }
        }

        init?(_ transfer: TaskDownloadProgress, locale: Locale, formatSpeed: (String) -> String) {
            let format = ByteCountFormatStyle(style: .file, locale: locale)
            if transfer.totalBytes > 0 {
                amount = format.format(max(0, transfer.bytesReceived)) + " / " + format.format(transfer.totalBytes)
            } else if transfer.bytesReceived > 0 {
                amount = format.format(transfer.bytesReceived)
            } else {
                amount = nil
            }

            if transfer.speed.isFinite, transfer.speed >= 1 {
                let bytesPerSecond = Int64(exactly: transfer.speed.rounded(.down)) ?? Int64.max
                speed = formatSpeed(format.format(bytesPerSecond))
            } else {
                speed = nil
            }
            guard amount != nil || speed != nil else { return nil }
        }
    }

    let title: String
    let fraction: Double?
    let note: String?
    let transfer: Transfer?
    let state: State
    let context: String?

    var detail: String? {
        let lines = [note, transfer?.amount, transfer?.speed].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " · ")
    }

    init(
        title: String,
        fraction: Double? = nil,
        detail: String? = nil,
        transfer: Transfer? = nil,
        state: State = .working,
        context: String? = nil
    ) {
        self.title = title
        self.fraction = state == .working ? fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil } : nil
        self.note = detail
        self.transfer = state == .working ? transfer : nil
        self.state = state
        self.context = context
    }

    init(task: ScheduledTask, tick: TaskProgress? = nil, transfer: Transfer? = nil) {
        let phase = L10n.text(task.phaseDescription)
        let isCommit = task.phaseDescription == ScheduledTask.sophonCommitPhaseDescription
        let matchingDownload = tick?.taskId == task.id && tick?.phase == phase ? tick?.download : nil
        let taskTransfer = !isCommit && task.state == .running ? transfer ?? matchingDownload.flatMap(Transfer.init) : nil
        // An initial install measures file promotion. An update's final commit
        // emits a single 99% marker, so this phase has no measured progress.
        let fraction = isCommit && task.type == .gameUpdate ? nil : task.progress
        let state = Self.state(for: task)
        self.init(title: phase, fraction: fraction, transfer: taskTransfer,
                  state: state, context: Self.context(for: task, state: state))
    }

    static func state(for task: ScheduledTask) -> State {
        if task.state == .pending { return .queued }
        if GameDownloadPresentation.isStopping(task) { return .stopping }
        switch task.phaseDescription {
        case ScheduledTask.sophonWaitingForGameExitPhaseDescription, ScheduledTask.sophonLowSpaceWaitingForGameExitPhaseDescription,
             "等待游戏退出后安装": return .waiting
        default: return .working
        }
    }

    private static func context(for task: ScheduledTask, state: State) -> String? {
        switch task.type {
        case .gameInstall: return L10n.text("游戏安装任务")
        case .gameUpdate: return L10n.text("游戏更新任务")
        case .gamePredownload:
            guard let version = task.context["predownloadVersion"], !version.isEmpty else {
                return L10n.text("后台预下载")
            }
            return L10n.text("后台预下载 · %@", version)
        case .gameRepair where state != .working: return L10n.text("修复文件")
        default: return nil
        }
    }
}

struct GameDownloadMeterPresentation: Equatable {
    private enum Phase {
        case preparing, downloading, downloaded, installing, waiting, pausing, cleaning

        var status: String {
            switch self {
            case .preparing: return L10n.text("正在准备…")
            case .downloading: return L10n.text("正在下载")
            case .downloaded: return L10n.text("已下载")
            case .installing: return L10n.text("安装中")
            case .waiting: return L10n.text("等待游戏退出")
            case .pausing: return L10n.text("正在暂停…")
            case .cleaning: return L10n.text("正在清理")
            }
        }
    }

    let title: String
    let status: String?
    let isPaused: Bool
    let fraction: Double?
    let amount: String?

    var percentage: String? {
        fraction?.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down).locale(L10n.locale))
    }

    static func acceptsMeasurement(_ localizedPhase: String) -> Bool {
        let phase = Self.phase(for: localizedPhase)
        return phase == .downloading || phase == .downloaded
    }

    static func isTransferring(_ task: ScheduledTask, tick: TaskProgress?) -> Bool {
        guard task.state == .running,
              !GameDownloadPresentation.isStopping(task),
              let bytes = transfer(for: task, tick: tick, phaseLabel: L10n.text(task.phaseDescription)),
              bytes.isTransferring else { return false }
        return bytes.totalBytes == 0 || bytes.bytesReceived < bytes.totalBytes
    }

    init?(launcherTask task: ScheduledTask, tick: TaskProgress?) {
        guard !task.isClientConversion else { return nil }
        if task.type == .gamePredownload {
            guard GameDownloadPresentation.isActive(task) else { return nil }
        } else {
            guard Self.isTransferring(task, tick: tick) else { return nil }
        }
        self.init(task: task, tick: tick)
    }

    init(task: ScheduledTask, tick: TaskProgress? = nil) {
        let phaseLabel = L10n.text(task.phaseDescription)
        let transfer = Self.transfer(for: task, tick: tick, phaseLabel: phaseLabel)
        let phase: Phase = transfer?.isTransferring == true ? .downloading : Self.phase(for: phaseLabel)

        title = L10n.text(task.type == .gamePredownload ? "预下载" : "游戏资源")
        isPaused = task.state == .cancelled
        amount = transfer.flatMap(OperationProgressPresentation.Transfer.init)?.amount
        if let transfer, transfer.totalBytes > 0 {
            let ratio = Double(transfer.bytesReceived) / Double(transfer.totalBytes)
            fraction = transfer.bytesReceived == transfer.totalBytes ? 1 : min(ratio, Double(1).nextDown)
        } else {
            fraction = nil
        }

        switch task.state {
        case .pending: status = L10n.text("等待执行")
        case .running where task.type == .gamePredownload && phase == .preparing:
            status = phaseLabel
        case .running: status = phase == .downloading && fraction != nil ? nil : phase.status
        case .cancelled: status = L10n.text("已暂停")
        case .failed: status = L10n.text("下载失败")
        // Callers present completion after validating the business result.
        case .completed: status = L10n.text("已完成")
        }
    }

    private static func transfer(
        for task: ScheduledTask,
        tick: TaskProgress?,
        phaseLabel: String
    ) -> TaskDownloadProgress? {
        guard let tick, tick.taskId == task.id, let bytes = tick.download,
              bytes.isTransferring || acceptsMeasurement(tick.phase),
              bytes.bytesReceived >= 0, bytes.totalBytes >= 0,
              bytes.totalBytes == 0 || bytes.bytesReceived <= bytes.totalBytes else { return nil }
        switch task.state {
        case .pending:
            return nil
        case .running:
            return tick.phase == phaseLabel ? bytes : nil
        case .cancelled, .failed:
            return bytes
        case .completed:
            return bytes.totalBytes > 0 && bytes.bytesReceived == bytes.totalBytes ? bytes : nil
        }
    }

    private static func phase(for label: String) -> Phase {
        switch label {
        case L10n.text("正在暂停…"): return .pausing
        case L10n.text("正在清理"): return .cleaning
        case L10n.text(ScheduledTask.sophonWaitingForGameExitPhaseDescription),
             L10n.text(ScheduledTask.sophonLowSpaceWaitingForGameExitPhaseDescription), L10n.text("等待游戏退出后安装"):
            return .waiting
        case L10n.text("更新资源已就绪"), L10n.text("预下载资源已就绪"), L10n.text("预下载缓存已就绪，正式更新时将校验资源"):
            return .downloaded
        case L10n.text(ScheduledTask.sophonCommitPhaseDescription), L10n.text("正在获取官方续装清单"),
             L10n.text("正在继续上次中断的更新"), L10n.text("正在下载本批完整资源"):
            return .installing
        case L10n.text("正在下载游戏资源"), L10n.text("正在下载差分补丁（阶段进度）"),
             L10n.text("正在下载完整资源（阶段进度）"), L10n.text("正在下载"), L10n.text("下载中"),
             L10n.text("正在预下载"), L10n.text("预下载中"), L10n.text("预下载中…"):
            return .downloading
        default:
            if matchesCountedPhase(label, key: "正在预下载差分资源（阶段进度，%@/%@ 组）") { return .downloading }
            let installPhases = ["正在分批安装游戏文件（%@/%@）", "正在验证更新后的游戏文件（%@/%@）", "已安装 %@/%@ 个文件"]
            return installPhases.contains { matchesCountedPhase(label, key: $0) } ? .installing : .preparing
        }
    }

    private static func matchesCountedPhase(_ label: String, key: String) -> Bool {
        // The scheduler receives these phases already localized with file or group counts.
        let marker = "\u{FFFC}"
        let components = L10n.text(key, marker, marker).components(separatedBy: marker)
        return components.count == 3 && label.hasPrefix(components[0]) && label.hasSuffix(components[2])
    }
}
