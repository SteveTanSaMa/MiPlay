//
//  SettingsAppViews.swift
//  MiPlay
//

import SwiftUI

// Source: UI Design -> Settings panels
// 用户指令：设置界面尽可能精简；诊断信息移入「关于」。

/// 通用设置：只保留常用项。
struct GeneralSettingsView: View {
    let settingsViewModel: SettingsViewModel
    @AppStorage("showGameNews") private var showGameNews = true
    @AppStorage(BackgroundMediaService.retainOutdatedBackgroundsKey) private var retainOutdatedBackgrounds = BackgroundMediaService.retainOutdatedBackgroundsDefault

    private var languageLabel: String {
        let title = L10n.text("界面语言")
        return settingsViewModel.currentLanguage == "en" ? title : "\(title) · Language"
    }

    private var selectedLanguageName: String {
        settingsViewModel.availableLanguages.first { $0.code == settingsViewModel.currentLanguage }?.name
            ?? settingsViewModel.currentLanguage
    }

    var body: some View {
        Form {
            // 用户指令：把影响游戏运行的设置（Metal HUD、Retina、按键映射）
            // 统一放在通用设置里（原先分散在每款游戏与 Wine 页），并置顶；
            // 「语言」「更新」下移到其后。
            Section {
                if settingsViewModel.hasLoadedGameEnvironmentSettings {
                    WindowStyleChoices(immersive: Binding(
                        get: { settingsViewModel.gameEnvironmentSettings.immersiveWindow },
                        set: { settingsViewModel.applyImmersiveWindow($0) }
                    ))

                    Toggle(isOn: Binding(
                        get: { settingsViewModel.gameEnvironmentSettings.metalHUD },
                        set: { settingsViewModel.applyMetalHUD($0) }
                    )) {
                        HStack(spacing: 12) {
                            SettingsGamePreview()
                                .frame(width: 74, height: 36)
                                .overlay(alignment: .topTrailing) {
                                    if settingsViewModel.gameEnvironmentSettings.metalHUD {
                                        HUDPreview(preset: settingsViewModel.gameEnvironmentSettings.metalHUDPreset)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                            Text(verbatim: "Metal HUD")
                        }
                    }
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("在游戏中显示性能数据"))

                    if settingsViewModel.gameEnvironmentSettings.metalHUD {
                        HStack(spacing: 12) {
                            Text(L10n.text("Metal HUD 预设"))
                            Spacer(minLength: 0)
                            Picker(L10n.text("Metal HUD 预设"), selection: Binding(
                                get: { settingsViewModel.gameEnvironmentSettings.metalHUDPreset },
                                set: { settingsViewModel.applyMetalHUDPreset($0) }
                            )) {
                                ForEach(MetalHUDPreset.allCases, id: \.self) { preset in
                                    Text(preset.title).tag(preset)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .fixedSize()
                            .help(settingsViewModel.gameEnvironmentSettings.metalHUDPreset.title)
                        }
                        .settingsRowLayout()
                        .settingsHelp(L10n.text("Lite 是系统默认布局，Full 显示最多指标"))
                    }

                    if !settingsViewModel.wineRuntimeVariant.usesCXPreview {
                        Toggle(L10n.text("DLSS 兼容（实验性）"), isOn: Binding(
                            get: { settingsViewModel.gameEnvironmentSettings.dlssCompatibility },
                            set: { settingsViewModel.applyDLSSCompatibility($0) }
                        ))
                        .toggleStyle(CenteredSettingsToggleStyle())
                        .settingsRowLayout()
                        .settingsHelp(L10n.text("《绝区零》需开启 GPTK 和 DX12，再在游戏内选择 DLSS"))
                    }

                    Toggle(L10n.text("Retina 模式"), isOn: Binding(
                        get: { settingsViewModel.gameEnvironmentSettings.retinaMode },
                        set: { settingsViewModel.applyRetinaMode($0) }
                    ))
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsRowLayout()
                    .settingsHelp(
                        settingsViewModel.gameEnvironmentSettings.retinaMode
                            ? L10n.text("以 Retina 模式渲染")
                            : L10n.text("以 macOS 逻辑分辨率渲染")
                    )

                    Toggle(L10n.text("左 Command 键用作 Control"), isOn: Binding(
                        get: { settingsViewModel.gameEnvironmentSettings.leftCommandIsCtrl },
                        set: { settingsViewModel.applyLeftCommandIsCtrl($0) }
                    ))
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("使用左 Command 执行游戏内 Control 快捷键"))
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .accessibilityLabel(L10n.text("游戏运行"))
                }
            } header: {
                Text(L10n.text("游戏运行"))
            } footer: {
                Text(L10n.text("更改将在下次启动游戏时生效"))
            }

            Section(L10n.text("主窗口")) {
                Toggle(L10n.text("游戏新闻"), isOn: $showGameNews)
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("在主窗口显示当前游戏的新闻"))
            }

            Section(L10n.text("背景缓存")) {
                Toggle(L10n.text("保留过时背景素材"), isOn: $retainOutdatedBackgrounds)
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("关闭后将在下次加载背景时自动清理旧背景"))
                    .onChange(of: retainOutdatedBackgrounds) { _, _ in
                        settingsViewModel.backgroundRetentionSettingDidChange()
                    }

                if retainOutdatedBackgrounds {
                    ForEach(GameType.allCases, id: \.rawValue) { game in
                        GameBackgroundRetentionToggle(game: game, settingsViewModel: settingsViewModel)
                    }
                }
            }

            Section {
                LabeledContent(languageLabel) {
                    Picker(languageLabel, selection: Binding(
                        get: { settingsViewModel.currentLanguage },
                        set: { settingsViewModel.setLanguage($0) }
                    )) {
                        ForEach(settingsViewModel.availableLanguages, id: \.code) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                    .settingsValuePicker(width: 106, selectedTitle: selectedLanguageName)
                }
            } header: {
                Text(L10n.text("语言"))
            }

            Section(L10n.text("目录")) {
                HStack {
                    Text(L10n.text("应用数据目录"))
                    Spacer()
                    Button {
                        Task { await settingsViewModel.openDataDirectory() }
                    } label: {
                        Text(L10n.text("打开"))
                    }
                    .settingsActionButton()
                    .accessibilityLabel(L10n.text("打开应用数据目录"))
                }
                .settingsRowLayout()
                HStack {
                    Text(L10n.text("日志目录"))
                    Spacer()
                    Button {
                        Task { await settingsViewModel.openLogsDirectory() }
                    } label: {
                        Text(L10n.text("打开"))
                    }
                    .settingsActionButton()
                    .accessibilityLabel(L10n.text("打开日志目录"))
                }
                .settingsRowLayout()
            }
        }
        .formStyle(SettingsFormStyle())
    }
}

/// Each game keeps its own preference even while the shared switch is off.
private struct GameBackgroundRetentionToggle: View {
    let game: GameType
    let settingsViewModel: SettingsViewModel
    @AppStorage private var retainForGame: Bool

    init(game: GameType, settingsViewModel: SettingsViewModel) {
        self.game = game
        self.settingsViewModel = settingsViewModel
        self._retainForGame = AppStorage(
            wrappedValue: BackgroundMediaService.retainOutdatedBackgroundsForGameDefault,
            BackgroundMediaService.retentionPreferenceKey(forGameID: game.rawValue)
        )
    }

    var body: some View {
        Toggle(isOn: $retainForGame) {
            Text(game.displayName)
        }
        .toggleStyle(CenteredSettingsToggleStyle())
        .settingsRowLayout()
        .accessibilityLabel(L10n.text("保留%@的过时背景素材", game.displayName))
        .settingsHelp(L10n.text("关闭后将在下次加载此游戏背景时清理过时素材"))
        .onChange(of: retainForGame) { _, _ in
            settingsViewModel.backgroundRetentionSettingDidChange(forGameID: game.rawValue)
        }
    }
}

/// 关于：版本信息 + 本机诊断信息（由「通用」移入）。
struct AboutView: View {
    let settingsViewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image("SettingsAboutController")
                        .resizable()
                        .frame(width: 40, height: 40)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "MiPlay")
                            .font(.system(size: 22, weight: .bold))
                        Text(L10n.text("版本 %@ (%@)", settingsViewModel.aboutInfo.appVersion, settingsViewModel.aboutInfo.buildNumber))
                            .foregroundStyle(SettingsPalette.secondary)
                    }
                    Spacer()
                }
                .frame(minHeight: 63)
                .settingsHelp(settingsViewModel.aboutInfo.license)
            }

            Section(L10n.text("此 Mac")) {
                LabeledContent(L10n.text("机型"), value: deviceValue(settingsViewModel.machineName)).settingsRowLayout()
                LabeledContent(L10n.text("芯片"), value: deviceValue(settingsViewModel.chipName)).settingsRowLayout()
                LabeledContent(L10n.text("内存"), value: deviceValue(settingsViewModel.physicalMemoryText)).settingsRowLayout()
                LabeledContent(L10n.text("macOS 版本"), value: deviceValue(settingsViewModel.systemVersion)).settingsRowLayout()
                LabeledContent(L10n.text("Wine 目标磁盘空间"), value: diskSpaceValue(settingsViewModel.diskSpaceText)).settingsRowLayout()
            }
        }
        .formStyle(SettingsFormStyle())
    }

    private func deviceValue(_ value: String) -> String {
        value.isEmpty ? L10n.text("未知") : value
    }

    private func diskSpaceValue(_ value: String) -> String {
        value.isEmpty ? L10n.text("无法读取目标磁盘空间") : value
    }
}

private struct WindowStyleChoices: View {
    @Binding var immersive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var revealButtons = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(L10n.text("窗口样式")).layoutPriority(1)
                Spacer(minLength: 0)
                Text(L10n.text("沉浸模式下，左上角悬停 1.5 秒显示窗口按钮"))
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsPalette.secondary)
                    .multilineTextAlignment(.trailing)
            }
            HStack(alignment: .top, spacing: 16) {
                choice(false, title: L10n.text("标准窗口"))
                choice(true, title: L10n.text("沉浸式窗口"))
                    .onHover { inside in
                        hovering = inside
                        if !inside { revealButtons = false }
                    }
                    .task(id: hovering) {
                        guard hovering else { return }
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        guard !Task.isCancelled else { return }
                        revealButtons = true
                    }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 10)
    }

    private func choice(_ mode: Bool, title: String) -> some View {
        let selected = immersive == mode
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            if !selected { immersive = mode }
        } label: {
            VStack(spacing: 7) {
                ZStack(alignment: .topLeading) {
                    SettingsGamePreview()
                    if !mode {
                        ZStack {
                            Rectangle().fill(SettingsPalette.canvas)
                            Text(L10n.text("游戏窗口"))
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .padding(.horizontal, 36)
                        }
                        .frame(height: 20)
                    }
                    if !mode || revealButtons {
                        HStack(spacing: 4) {
                            ForEach([Color.red, .yellow, .green], id: \.self) { color in
                                Circle().fill(color).frame(width: 7, height: 7)
                            }
                        }
                        .padding(.horizontal, 8).frame(height: 20)
                        .transition(.opacity)
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(shape)
                .overlay(shape.strokeBorder(selected ? Color.accentColor : SettingsPalette.divider,
                                            lineWidth: selected ? 2 : 1))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: revealButtons)
                HStack(spacing: 6) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : SettingsPalette.secondary)
                    Text(title).font(.system(size: 13, weight: selected ? .medium : .regular))
                }
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Frame the center of the original login screenshot, excluding window edges,
/// side controls and the version footer at both preview sizes.
private struct SettingsGamePreview: View {
    var body: some View {
        GeometryReader { proxy in
            Image("SettingsGamePreview")
                .resizable()
                .scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(1.25)
                .clipped()
        }
        .accessibilityHidden(true)
    }
}

private struct HUDPreview: View {
    let preset: MetalHUDPreset

    private var lines: Int {
        switch preset {
        case .fps: 0
        case .lite: 2
        case .standard: 3
        case .rich: 5
        case .full: 7
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(verbatim: "60 FPS")
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundStyle(.white)
            ForEach(0..<lines, id: \.self) { index in
                Capsule().fill(index.isMultiple(of: 3) ? Color.cyan : Color.white.opacity(0.8))
                    .frame(width: index.isMultiple(of: 2) ? 28 : 19, height: 1)
            }
        }
        .padding(2)
        .background(.black.opacity(0.8))
        .accessibilityHidden(true)
    }
}
