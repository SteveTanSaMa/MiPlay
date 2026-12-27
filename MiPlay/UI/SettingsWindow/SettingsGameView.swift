//
//  SettingsGameView.swift
//  MiPlay
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Source: UI Design -> Settings per-game panel
// 用户指令：各款游戏设置独立；内容尽量精简；游戏功能设置对齐 YAAGL。

/// 单款游戏设置。
struct GameSettingsView: View {
    let settingsViewModel: SettingsViewModel
    let gameType: GameType
    @State private var showingIntegrityDetails = false
    @State private var conversionSelection: ClientConversionSelection?
    @State private var isConversionConfirmationPresented = false

    private struct ClientConversionSelection {
        let game: Game
        let source: GameClientRegion
        let target: GameClientRegion

        var confirmsMainland: Bool { game.clientRegion == .unknown }
    }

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

    private var supportsLaunch: Bool { LaunchCompatibilityEnvironment.profile(for: gameType).canLaunch }

    var body: some View {
        Form {
            gameSection
            if supportsLaunch {
                compatibilitySection
                GraphicsSettingsSection(settingsViewModel: settingsViewModel, gameID: gameID, gameType: gameType)
                LSFGSettingsSection(settingsViewModel: settingsViewModel, gameID: gameID)
                gameOptionsSection
            }
        }
        // Let the expanded frame-generation controls and graphics backend scroll into view together.
        .formStyle(SettingsFormStyle(bottomInset: supportsLaunch && settingsViewModel.lsfgSettings(for: gameID).enabled ? 115 : 12))
        .alert(L10n.text("切换区服"), isPresented: $isConversionConfirmationPresented, presenting: conversionSelection) { selection in
            Button(L10n.text(selection.confirmsMainland ? "确认国服并开始切换" : "开始切换")) {
                Task {
                    await settingsViewModel.startClientConversion(for: selection.game, to: selection.target,
                                                                 confirmedMainland: selection.confirmsMainland)
                }
            }
            Button(L10n.text("取消"), role: .cancel) {}
        } message: { selection in
            let details = L10n.text(
                "「%@」将从%@切换到%@。MiPlay 会在同一个安装目录中复用未变化的资源，并下载切换所需的差异文件。\n\n%@",
                selection.game.type.displayName,
                GameDownloadPresentation.clientRegionLabel(selection.source),
                GameDownloadPresentation.clientRegionLabel(selection.target),
                selection.game.installPath ?? L10n.text("路径未知")
            )
            Text(selection.confirmsMainland ? L10n.text("请确认当前安装是国服官方客户端。") + "\n\n" + details : details)
        }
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
                                .help(SettingsFormStyle.singleLineHelp(failure))
                                .accessibilityLabel(Text(failure))
                        }
                    }
                }
                .settingsRowLayout()
            }

            clientRegionRow

            downloadStatusRow

            if let path = game?.installPath, !path.isEmpty {
                LabeledContent(L10n.text("安装目录")) {
                    directoryPath(path, openLabel: L10n.text("在访达中打开游戏目录")) {
                        settingsViewModel.openGameDirectory(for: gameID)
                    }
                }
                .settingsRowLayout()

                LabeledContent(L10n.text("截图目录")) {
                    let screenshotPath = URL(fileURLWithPath: path, isDirectory: true)
                        .appendingPathComponent(gameType.definition.screenshotDirectoryName, isDirectory: true).path
                    directoryPath(screenshotPath, openLabel: L10n.text("在访达中打开游戏截图目录"),
                                  canOpen: hasInstallation) {
                        Task { await settingsViewModel.openGameScreenshotDirectory(for: gameID) }
                    }
                }
                .settingsRowLayout()
            }

            if supportsLaunch, gameType == .honkaiStarRail { passwordlessNetworkHelperRow }

            if gameType.definition.contentCapabilities.sophonInstall { integrityRow }
            if !hasInstallation, let task = settingsViewModel.gameDownloadTasks[gameID], task.type == .gameInstall,
               task.state != .completed, let path = task.context["installPath"] {
                LabeledContent(L10n.text("下载目录")) {
                    Text(path)
                        .foregroundStyle(SettingsPalette.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(SettingsFormStyle.singleLineHelp(path))
                }
                .settingsRowLayout()
            }
        }
    }

    @ViewBuilder
    private func directoryPath(_ path: String, openLabel: String,
                               canOpen: Bool = true, open: @escaping () -> Void) -> some View {
        let value = Text(verbatim: path)
            .foregroundStyle(SettingsPalette.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        if canOpen {
            Button(action: open) { value }
                .buttonStyle(.plain)
                .help(openLabel)
                .accessibilityLabel(openLabel)
                .accessibilityValue(path)
                .copyable([path])
                .contextMenu {
                    Button(openLabel, action: open)
                    Button(L10n.text("复制路径")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                    }
                }
        } else {
            value.textSelection(.enabled).help(SettingsFormStyle.singleLineHelp(path))
        }
    }

    @ViewBuilder
    private var clientRegionRow: some View {
        let region = hasInstallation ? game?.clientRegion
            : GameDownloadPresentation.installRegion(in: settingsViewModel.gameDownloadTasks[gameID])
        if let region {
            LabeledContent(L10n.text("客户端区服")) {
                if hasInstallation, let game {
                    HStack(spacing: 8) {
                        if region == .unknown {
                            Text(GameDownloadPresentation.clientRegionLabel(region))
                        }
                        ClientRegionSegments(region: region, gameType: game.type) { target in
                            guard settingsViewModel.canStartClientConversion(for: game),
                                  let source = settingsViewModel.clientConversionSource(for: game),
                                  source != target else { return }
                            conversionSelection = ClientConversionSelection(game: game, source: source, target: target)
                            isConversionConfirmationPresented = true
                        }
                        .frame(maxWidth: 276, minHeight: 28)
                        .disabled(!settingsViewModel.canStartClientConversion(for: game))
                    }
                } else {
                    Text(GameDownloadPresentation.clientRegionLabel(region))
                }
            }
            .settingsRowLayout()
        }
    }

    @ViewBuilder
    private var downloadStatusRow: some View {
        let regularTask = settingsViewModel.gameDownloadTasks[gameID]
        if let conversion = settingsViewModel.clientConversionTasks[gameID], !GameDownloadPresentation.isActive(regularTask),
           GameDownloadPresentation.hasUnfinishedClientConversion(conversion) {
            conversionStatusRow(conversion)
        } else if let task = regularTask {
            if GameDownloadPresentation.isActive(task) {
                if let meter = GameDownloadMeterPresentation(launcherTask: task, tick: task.progressEvent) {
                    GameDownloadMeter(meter)
                        .foregroundStyle(.primary)
                        .settingsRowLayout()
                } else {
                    Text(L10n.text(task.state == .pending ? "等待执行" : task.phaseDescription))
                        .foregroundStyle(SettingsPalette.secondary)
                        .settingsRowLayout()
                }
            } else if task.state == .failed {
                downloadFailureRow(detail: (task.error ?? task.recovery).map { L10n.text($0) })
            }
        }
    }

    private func conversionStatusRow(_ task: ScheduledTask) -> some View {
        let region = task.clientConversionTarget.map { GameDownloadPresentation.clientRegionLabel($0) } ?? L10n.text("未知")
        return LabeledContent(L10n.text("切换到%@", region)) {
            if GameDownloadPresentation.isActive(task) {
                let tick = task.progressEvent
                HStack(spacing: 8) {
                    if GameDownloadMeterPresentation.isTransferring(task, tick: tick) {
                        GameDownloadMeter(.init(task: task, tick: tick))
                    } else {
                        OperationProgressView(.init(task: task))
                    }
                    if GameDownloadPresentation.canPause(task) {
                        Button(L10n.text("暂停")) { Task { await settingsViewModel.pauseClientConversion(for: gameID) } }
                            .settingsActionButton()
                    }
                }
            } else {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(L10n.text(task.state == .cancelled ? "区服切换已暂停" : "区服切换未完成"))
                            .foregroundStyle(SettingsPalette.secondary)
                        let canResume = settingsViewModel.canResumeClientConversion(for: gameID)
                        if !canResume, settingsViewModel.canReauthorizeClientConversion(for: gameID) {
                            Button(L10n.text("重新授权目录…")) { chooseConversionDirectory() }
                                .settingsActionButton()
                        } else {
                            Button(L10n.text("继续切换")) { Task { await settingsViewModel.resumeClientConversion(for: gameID) } }
                                .settingsActionButton()
                                .disabled(!canResume)
                        }
                    }
                    if let detail = task.error ?? task.recovery {
                        Text(L10n.text(detail))
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsPalette.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
        }
        .settingsRowLayout()
    }

    private func chooseConversionDirectory() {
        let id = gameID
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.text("继续切换")
        panel.message = L10n.text("请选择当前游戏的安装目录")
        panel.directoryURL = game?.installPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let directory = panel.url else { return }
            Task { await settingsViewModel.resumeClientConversion(for: id, selectedDirectory: directory) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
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
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsPalette.secondary)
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

    private var compatibilitySection: some View {
        let overrides = settingsViewModel.compatibilityOverrides(for: gameID)
        let recommended = overrides == overrides.recommendedKeepingTranslator
            && settingsViewModel.compatibilityDLLReplacementEnabled(for: gameID)
        return Section {
            ForEach(GameCompatibilityOption.allCases, id: \.self) { option in
                if option != .fex || (settingsViewModel.wineRuntimeVariant.usesARM64Graphics && !settingsViewModel.wineRuntimeVariant.usesCXPreview) {
                    compatibilityRow(option)
                }
            }
            compatibilityDLLReplacementToggleRow
            compatibilityDLLRow
        } header: {
            HStack {
                Text(L10n.text("游戏兼容性"))
                Spacer()
                Button(L10n.text(recommended ? "已使用推荐配置" : "使用推荐配置")) {
                    settingsViewModel.applyRecommendedCompatibility(for: gameID)
                }
                .settingsActionButton()
                .disabled(recommended || gameOperationBlocked || !settingsViewModel.canManageCompatibilityDLL(for: gameType))
            }
        }
    }

    private func compatibilityTitle(_ option: GameCompatibilityOption) -> String {
        switch option {
        case .fex: L10n.text("ARM Wine 翻译器")
        case .steam: L10n.text("Steam 兼容启动")
        case .timeoutFix: L10n.text("Wine 超时修复")
        case .esync: L10n.text("Wine 同步方式")
        case .videoDecode: L10n.text("优先使用兼容视频解码器")
        case .networkWindow: L10n.text("启动时临时屏蔽域名")
        }
    }

    private func compatibilityRow(_ option: GameCompatibilityOption) -> some View {
        let title = compatibilityTitle(option)
        let recommended = LaunchCompatibilityEnvironment.profile(for: gameType).recommendation(option)
        let selection = Binding<Bool>(
            get: { settingsViewModel.compatibilityOverrides(for: gameID)[option] ?? recommended ?? false },
            set: { settingsViewModel.applyCompatibility(option, enabled: $0, gameType: gameType, for: gameID) }
        )
        return Group {
            if option == .fex {
                LabeledContent(title) {
                    Picker(title, selection: selection) {
                        Text("CrossArch").tag(false)
                        Text("FEX").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }
            } else if option == .esync {
                LabeledContent(title) {
                    Picker(title, selection: selection) {
                        Text("ESync").tag(true)
                        Text("MSync").tag(false)
                    }
                    .settingsValuePicker(selectedTitle: selection.wrappedValue ? "ESync" : "MSync")
                }
            } else if recommended == nil {
                LabeledContent(title) {
                    Text(L10n.text(option == .steam ? "此游戏需要 Jadeite 启动" : "此游戏不支持"))
                        .foregroundStyle(SettingsPalette.secondary)
                }
            } else {
                Toggle(title, isOn: selection)
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsHelp(option == .steam ? L10n.text("使用内置兼容程序，无需安装 Steam")
                        : L10n.text(recommended == true ? "推荐开启" : "推荐关闭"))
            }
        }
        .settingsRowLayout()
        .disabled(gameOperationBlocked)
    }

    private var compatibilityDLLReplacementToggleRow: some View {
        Toggle(L10n.text("启动时替换兼容 DLL"), isOn: Binding(
            get: { settingsViewModel.compatibilityDLLReplacementEnabled(for: gameID) },
            set: { settingsViewModel.applyCompatibilityDLLReplacement($0, for: gameID) }
        ))
        .toggleStyle(CenteredSettingsToggleStyle())
        .settingsRowLayout()
        .settingsHelp(L10n.text("启动时使用已导入的 mhypbase.dll"))
        .disabled(gameOperationBlocked || !settingsViewModel.canManageCompatibilityDLL(for: gameType))
    }

    private var passwordlessNetworkHelperRow: some View {
        let status = settingsViewModel.passwordlessNetworkHelperStatus
        return LabeledContent(L10n.text("免密启动辅助")) {
            HStack(spacing: 8) {
                Text(status.installed ? L10n.text("已安装") : L10n.text("未安装"))
                    .foregroundStyle(SettingsPalette.secondary)
                Button(status.installed ? L10n.text("重新安装") : L10n.text("安装")) {
                    Task { await settingsViewModel.installPasswordlessNetworkHelper() }
                }
                .settingsActionButton()
                .disabled(settingsViewModel.passwordlessNetworkHelperInstalling)
            }
        }
        .settingsRowLayout()
        .settingsHelp(L10n.text("仅免除崩铁启动时临时屏蔽域名的授权提示"))
    }

    private var compatibilityDLLRow: some View {
        let selection = settingsViewModel.compatibilityDLLSelections[gameType]
        return LabeledContent(L10n.text("兼容 DLL")) {
            if settingsViewModel.compatibilityDLLOperations.contains(gameType) {
                OperationProgressView(title: L10n.text("正在处理…"), fraction: nil)
                    .foregroundStyle(.primary)
            } else {
                HStack(spacing: 8) {
                    Text(selection == nil ? L10n.text("尚未导入") : "mhypbase.dll")
                        .foregroundStyle(SettingsPalette.secondary)
                        .lineLimit(1)
                    Button(L10n.text("导入")) { chooseCompatibilityDLL() }
                        .settingsActionButton()
                        .accessibilityLabel(L10n.text("导入兼容 DLL"))
                    if selection != nil {
                        Button(L10n.text("移除")) {
                            Task { await settingsViewModel.removeCompatibilityDLL(for: gameType) }
                        }
                        .settingsActionButton()
                        .accessibilityLabel(L10n.text("移除兼容 DLL"))
                    }
                }
                .disabled(gameOperationBlocked || !settingsViewModel.canManageCompatibilityDLL(for: gameType))
            }
        }
        .settingsRowLayout()
        .settingsHelp(L10n.text("导入后默认启用替换"))
        .contextMenu {
            if let selection {
                Button(L10n.text("复制 SHA-256")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(selection.sha256, forType: .string)
                }
            }
        }
    }

    private func chooseCompatibilityDLL() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "dll") ?? .data]
        panel.prompt = L10n.text("导入")
        panel.message = L10n.text("选择用于 %@ 的 mhypbase.dll", gameType.displayName)
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await settingsViewModel.importCompatibilityDLL(from: url, for: gameType) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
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
        let usesBilibili = game?.clientRegion == .channel
        return Button(L10n.text(usesBilibili ? "校验文件完整性" : "校验并修复")) {
            Task { await settingsViewModel.verifyGameFiles(for: gameID) }
        }
            .settingsActionButton()
            .settingsHelp(L10n.text(usesBilibili
                ? "请通过对应的 B 服启动器修复文件"
                : "从官方来源修复缺失或损坏的文件"))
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
                            .font(.system(size: 12, design: .monospaced))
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
                        .font(.system(size: 12))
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
            .settingsHelp(L10n.text("系数 = 屏幕分辨率 ÷ 渲染分辨率"))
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

/// The highlight represents installed files. Clicking another segment only requests confirmation.
struct ClientRegionSegments: NSViewRepresentable {
    static let regions: [GameClientRegion] = [.cn, .channel, .global]
    let region: GameClientRegion
    let gameType: GameType
    let request: (GameClientRegion) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: Self.regions.map { _ in "" }, trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.selectRegion(_:)))
        control.segmentDistribution = .fillEqually
        control.segmentStyle = .rounded
        control.font = .systemFont(ofSize: 14)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        control.setAccessibilityLabel(L10n.text("客户端区服"))
        control.isEnabled = context.environment.isEnabled
        for (index, target) in Self.regions.enumerated() {
            let title = switch target {
            case .cn: L10n.text("settings.region.mainland")
            case .channel: L10n.text("settings.region.bilibili")
            default: GameDownloadPresentation.clientRegionLabel(target)
            }
            control.setLabel(title, forSegment: index)
            control.setEnabled(gameType.canConvertClient(to: target) && !(region == .unknown && target == .cn),
                               forSegment: index)
        }
        control.selectedSegment = Self.regions.firstIndex(of: region) ?? -1
    }

    @MainActor final class Coordinator: NSObject {
        var parent: ClientRegionSegments
        init(_ parent: ClientRegionSegments) { self.parent = parent }

        @objc func selectRegion(_ control: NSSegmentedControl) {
            let index = control.selectedSegment
            control.selectedSegment = regions.firstIndex(of: parent.region) ?? -1
            guard control.isEnabled, regions.indices.contains(index), control.isEnabled(forSegment: index) else { return }
            let target = regions[index]
            guard target != parent.region, parent.gameType.canConvertClient(to: target) else { return }
            parent.request(target)
        }
    }
}
