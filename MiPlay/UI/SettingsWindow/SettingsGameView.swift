//
//  SettingsGameView.swift
//  MiPlay
//

import SwiftUI
import AppKit

// Source: UI Design -> Settings per-game panel
// 用户指令：三款游戏各自独立；内容尽量精简；游戏功能设置对齐 YAAGL。

/// 单款游戏设置（原神 / 星穹铁道 / 绝区零各自独立）。
struct GameSettingsView: View {
    let settingsViewModel: SettingsViewModel
    let gameType: GameType
    @State private var showingIntegrityDetails = false

    private var game: Game? {
        settingsViewModel.managedGames.first { $0.type == gameType }
    }

    private var gameID: String {
        game?.id ?? gameType.rawValue
    }

    private var hasInstallation: Bool {
        guard let game else { return false }
        return game.state != .notInstalled && game.location?.bookmarkData != nil
    }

    private var gameOperationBlocked: Bool {
        settingsViewModel.isDownloadingGame(for: gameID)
            || game?.state == .running || game?.state == .launching || game?.state == .gameUpdating
    }

    var body: some View {
        Form {
            gameSection
            gameOptionsSection
            GraphicsSettingsSection(settingsViewModel: settingsViewModel, gameID: gameID, gameType: gameType)
            LSFGSettingsSection(settingsViewModel: settingsViewModel, gameID: gameID)
        }
        .formStyle(SettingsFormStyle())
    }

    // MARK: - 游戏

    @ViewBuilder
    private var gameSection: some View {
        Section(L10n.text("游戏详情")) {
            let status = gameStatus
            let failure = settingsViewModel.versionCheckFailure(for: gameID) ?? game?.metadataFailure
            if status != nil || failure != nil {
                LabeledContent(L10n.text("状态")) {
                    HStack(spacing: 8) {
                        if let status {
                            Text(status.label).foregroundStyle(status.color)
                        }
                        if let failure {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .help(failure)
                                .accessibilityLabel(Text(failure))
                        }
                    }
                }
                .settingsRowLayout()
            }

            downloadStatusRow

            if let path = game?.installPath, !path.isEmpty {
                LabeledContent(L10n.text("安装目录")) {
                    HStack(spacing: 8) {
                        Text(path)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(path)
                        Button {
                            settingsViewModel.openGameDirectory(for: gameID)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .focusEffectDisabled()
                        .accessibilityLabel(L10n.text("在访达中打开游戏目录"))
                        .help(L10n.text("在访达中打开游戏目录"))
                    }
                }
                .settingsRowLayout()

                LabeledContent(L10n.text("截图目录")) {
                    let screenshotPath = URL(fileURLWithPath: path, isDirectory: true)
                        .appendingPathComponent("ScreenShot", isDirectory: true).path
                    HStack(spacing: 8) {
                        Text(screenshotPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(screenshotPath)
                        Button {
                            Task { await settingsViewModel.openGameScreenshotDirectory(for: gameID) }
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .focusEffectDisabled()
                        .disabled(!hasInstallation)
                        .accessibilityLabel(L10n.text("在访达中打开游戏截图目录"))
                        .help(L10n.text("在访达中打开游戏截图目录"))
                    }
                }
                .settingsRowLayout()
            }

            integrityRow
            if !hasInstallation,
               let task = settingsViewModel.gameDownloadTasks[gameID], task.type == .gameInstall,
               let path = task.context["installPath"] {
                LabeledContent(L10n.text("下载目录")) {
                    Text(path)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(path)
                }
                .settingsRowLayout()
            }
        }
    }

    @ViewBuilder
    private var downloadStatusRow: some View {
        if let task = settingsViewModel.gameDownloadTasks[gameID] {
            if GameDownloadPresentation.isActive(task) {
                let tick = settingsViewModel.gameDownloadProgress[gameID]
                if GameDownloadMeterPresentation.isTransferring(task, tick: tick) {
                    GameDownloadMeter(.init(task: task, tick: tick))
                        .foregroundStyle(.primary)
                        .settingsRowLayout()
                } else {
                    Text(L10n.text(task.state == .pending ? "等待执行" : task.phaseDescription))
                        .foregroundStyle(.secondary)
                        .settingsRowLayout()
                }
            } else if task.state == .failed {
                downloadFailureRow(detail: (task.error ?? task.recovery).map { L10n.text($0) })
            }
        }
    }

    private func downloadFailureRow(detail: String?) -> some View {
        let title = L10n.text("游戏下载未完成")
        return LabeledContent(L10n.text("上次下载")) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let detail, detail != title {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
        }
        .settingsRowLayout()
    }

    private var integrityRow: some View {
        LabeledContent(L10n.text("文件完整性")) {
            if let task = settingsViewModel.integrityCheckTasks[gameID], GameDownloadPresentation.isActive(task) {
                HStack(spacing: 8) {
                    OperationProgressView(.init(task: task))
                        .foregroundStyle(.primary)
                    if GameDownloadPresentation.canPause(task) {
                        Button(L10n.text("取消")) { Task { await settingsViewModel.cancelIntegrityTask(for: gameID) } }
                            .settingsActionButton()
                    }
                }
            } else if settingsViewModel.isPreparingIntegrityRepair(for: gameID) {
                OperationProgressView(title: L10n.text("正在准备修复…"))
            } else {
                let evidence = integrityDetails
                if evidence.isEmpty {
                    integrityCheckButton
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            integrityDetailsButton
                            integrityCheckButton
                        }
                        VStack(alignment: .trailing, spacing: 6) {
                            integrityCheckButton
                            integrityDetailsButton
                        }
                    }
                    .popover(isPresented: $showingIntegrityDetails) { integrityDetailsPopover(evidence) }
                }
            }
        }
        .settingsRowLayout()
    }

    private var integrityCheckButton: some View {
        Button(L10n.text("校验并修复")) { Task { await settingsViewModel.verifyGameFiles(for: gameID) } }
            .settingsActionButton()
            .settingsHelp(L10n.text("发现缺失或损坏的文件时，会从官方来源补齐并再次校验"))
            .disabled(!hasInstallation || gameOperationBlocked)
    }

    private var integrityDetailsButton: some View {
        Button(L10n.text("查看详情")) { showingIntegrityDetails = true }
            .settingsActionButton()
    }

    private var integrityDetails: [String] {
        guard let game else { return [] }
        if let summary = game.lastIntegrity, summary.isCurrent(for: game) {
            return summary.missingFiles + summary.corruptedFiles + (summary.errors ?? [])
        }
        guard let metadata = game.lastMetadata, metadata.localEvidence.fileVerificationPerformed == true,
              metadata.locationRevision != nil, metadata.locationRevision == game.location?.bookmarkVersion,
              metadata.localEvidence.gameVersion == game.version else { return [] }
        return metadata.localEvidence.pkgVersionValidationErrors
    }

    private func integrityDetailsPopover(_ evidence: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("文件完整性"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(evidence.enumerated()), id: \.offset) { _, detail in
                        Text(verbatim: detail)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 180)
        }
        .multilineTextAlignment(.leading)
        .padding(14)
        .frame(width: 360)
    }

    // MARK: - 游戏设置（每游戏独立）

    @ViewBuilder
    private var gameOptionsSection: some View {
        // 搁置的选项（`isSuspended`，目前是 MetalFX 空间缩放）不展示开关：
        // 选项代码与参数输入保留在 `PerformanceOptionRow`/`PerformanceParameterField`
        // 中，恢复该功能时只需让领域层不再标记搁置，这里会自动重新出现。
        // 搁置原因见 `PerformanceOptionManager.defaultOptions` 与
        // `Docs/01-research/research-dxmt-metalfx-2026-10-05.md`。
        let options = settingsViewModel.options(for: gameID).filter { !$0.isSuspended }
        if !options.isEmpty {
            Section(L10n.text("游戏设置")) {
                ForEach(options) { option in
                    PerformanceOptionRow(
                        option: option,
                        gameID: gameID,
                        settingsViewModel: settingsViewModel
                    )
                }
            }
        }
    }

    // MARK: - Presentation

    private var gameStatus: (label: String, color: Color)? {
        switch game?.state {
        case .notInstalled, .none: return (L10n.text("未定位"), .secondary)
        case .installed: return nil
        case .updateAvailable: return (L10n.text("有可用更新"), .orange)
        case .gameUpdating:
            return (L10n.text(settingsViewModel.isDownloadingGame(for: gameID) ? "更新中" : "需要恢复"), .orange)
        case .launching: return (L10n.text("启动中"), .orange)
        case .running: return (L10n.text("正在运行"), .green)
        case .launchFailed: return (L10n.text("启动失败"), .red)
        }
    }
}

// MARK: - 性能选项行

/// 一个性能选项：开关 + （可选）参数输入。
/// 带 `{value}` 模板的选项（目前是 MetalFX 空间缩放系数）在开启后展开参数输入。
private struct PerformanceOptionRow: View {
    let option: PerformanceOption
    let gameID: String
    let settingsViewModel: SettingsViewModel

    /// 当前生效的选项（以 ViewModel 为准，避免使用构造期快照）。
    private var current: PerformanceOption {
        settingsViewModel.performanceOption(gameID: gameID, optionID: option.id) ?? option
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                // 从 ViewModel 读取当前值，而不是读构造时捕获的快照：
                // 快照在异步持久化完成后可能与模型不一致，导致开关回弹。
                get: { current.isEnabled },
                set: { enabled in
                    // 同步应用（避免开关因异步持久化而回弹），持久化在后台进行。
                    settingsViewModel.applyPerformanceOptionChange(
                        gameID: gameID,
                        optionID: option.id,
                        enabled: enabled
                    )
                }
            )) {
                Text(option.displayName)
            }
            .toggleStyle(CenteredSettingsToggleStyle())
            .controlSize(.small)
            .settingsHelp(option.optionDescription)
            .accessibilityLabel(option.displayName)

            if current.requiresValue, current.isEnabled {
                HStack(spacing: 6) {
                    Text(L10n.text("系数"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    PerformanceParameterField(
                        option: current,
                        gameID: gameID,
                        settingsViewModel: settingsViewModel
                    )
                }
                .padding(.leading, 2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 数值参数输入框：本地草稿 + 失焦/回车时提交；
/// 领域层负责区间校验与归一化，非法输入回落到已保存值。
private struct PerformanceParameterField: View {
    let option: PerformanceOption
    let gameID: String
    let settingsViewModel: SettingsViewModel

    @State private var draft: String
    @FocusState private var isEditing: Bool

    init(option: PerformanceOption, gameID: String, settingsViewModel: SettingsViewModel) {
        self.option = option
        self.gameID = gameID
        self.settingsViewModel = settingsViewModel
        _draft = State(initialValue: option.displayValue)
    }

    var body: some View {
        TextField("", text: $draft)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.center)
            .frame(width: 64)
            .focused($isEditing)
            .onSubmit(commit)
            .onChange(of: isEditing) { _, editing in
                if !editing { commit() }
            }
            .onChange(of: option.value) { _, _ in
                // 保存被拒绝或选项值被其它路径改写时回到真实值。
                if !isEditing { draft = option.displayValue }
            }
            .settingsHelp(L10n.text("系数 = 屏幕分辨率 ÷ 游戏内渲染分辨率（如游戏内 720p 输出到 1440p 用 2.0）"))
            .accessibilityLabel(L10n.text("%@系数", option.displayName))
    }

    private func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        guard let normalized = PerformanceOption.normalizedValue(trimmed) else {
            reportInvalidParameter(trimmed)
            return
        }
        // 只有真正越界的输入才提示"已按实际值生效"（`1,33` 这类合法小数不算）。
        let wasClamped = PerformanceOption.parsedValue(trimmed).map {
            !PerformanceOption.valueRange.contains($0)
        } ?? false
        draft = normalized
        guard normalized != option.displayValue else { return }
        Task {
            await settingsViewModel.setPerformanceOptionValue(
                gameID: gameID,
                optionID: option.id,
                value: normalized
            )
            draft = option.displayValue
            if wasClamped {
                settingsViewModel.reportParameterClamped(
                    optionName: option.displayName,
                    appliedValue: option.displayValue
                )
            }
        }
    }

    private func reportInvalidParameter(_ raw: String) {
        settingsViewModel.reportInvalidPerformanceParameter(
            optionName: option.displayName,
            rawValue: raw
        )
        draft = option.displayValue
    }
}
