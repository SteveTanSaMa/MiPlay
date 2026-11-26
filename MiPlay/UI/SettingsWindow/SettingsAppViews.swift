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

    var body: some View {
        let appliesOnLaunch = L10n.text("更改将在下次启动游戏时生效")
        Form {
            // 用户指令：把影响游戏运行的设置（Metal HUD、Retina、按键映射）
            // 统一放在通用设置里（原先分散在每款游戏与 Wine 页），并置顶；
            // 「语言」「更新」下移到其后。
            Section {
                Toggle("Metal HUD", isOn: Binding(
                    get: { settingsViewModel.gameEnvironmentSettings.metalHUD },
                    set: { settingsViewModel.applyMetalHUD($0) }
                ))
                .toggleStyle(CenteredSettingsToggleStyle())
                .controlSize(.small)
                .settingsRowLayout()
                .settingsHelp(L10n.text("显示帧率、GPU 时间与渲染分辨率"), appliesOnLaunch)

                Toggle(L10n.text("DLSS 兼容（实验性）"), isOn: Binding(
                    get: { settingsViewModel.gameEnvironmentSettings.dlssCompatibility },
                    set: { settingsViewModel.applyDLSSCompatibility($0) }
                ))
                .toggleStyle(CenteredSettingsToggleStyle())
                .controlSize(.small)
                .settingsRowLayout()
                .settingsHelp(
                    L10n.text("《绝区零》请使用 GPTK 和 DirectX 12，并在游戏内“画面 → 高级”设置超分辨率"),
                    L10n.text("需要游戏原生支持 DLSS。在游戏内选择质量档位，可能影响兼容性。下次启动生效")
                )

                Toggle(L10n.text("Retina 模式"), isOn: Binding(
                    get: { settingsViewModel.gameEnvironmentSettings.retinaMode },
                    set: { settingsViewModel.applyRetinaMode($0) }
                ))
                .toggleStyle(CenteredSettingsToggleStyle())
                .controlSize(.small)
                .settingsRowLayout()
                .settingsHelp(
                    settingsViewModel.gameEnvironmentSettings.retinaMode
                        ? L10n.text("以 Retina 模式渲染")
                        : L10n.text("以 macOS 逻辑分辨率渲染"),
                    appliesOnLaunch
                )

                Toggle(L10n.text("左 Command 键用作 Control"), isOn: Binding(
                    get: { settingsViewModel.gameEnvironmentSettings.leftCommandIsCtrl },
                    set: { settingsViewModel.applyLeftCommandIsCtrl($0) }
                ))
                .toggleStyle(CenteredSettingsToggleStyle())
                .controlSize(.small)
                .settingsRowLayout()
                .settingsHelp(L10n.text("使用左 Command 执行游戏内 Control 快捷键"), appliesOnLaunch)
            } header: {
                Text(L10n.text("游戏运行"))
            }

            Section(L10n.text("主窗口")) {
                Toggle(L10n.text("游戏新闻"), isOn: $showGameNews)
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .controlSize(.small)
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("在主窗口显示当前游戏的新闻"))
            }

            Section(L10n.text("背景缓存")) {
                Toggle(L10n.text("保留过时背景素材"), isOn: $retainOutdatedBackgrounds)
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .controlSize(.small)
                    .settingsRowLayout()
                    .settingsHelp(
                        L10n.text("开启后可为每款游戏选择是否缓存全部背景并保留过时素材"),
                        L10n.text("关闭后将在下次加载背景时自动清理旧背景")
                    )
                    .onChange(of: retainOutdatedBackgrounds) { _, _ in
                        settingsViewModel.backgroundRetentionSettingDidChange()
                    }

                ForEach(GameType.allCases, id: \.rawValue) { game in
                    GameBackgroundRetentionToggle(
                        game: game,
                        isAvailable: retainOutdatedBackgrounds,
                        settingsViewModel: settingsViewModel
                    )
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
                    .settingsValuePicker()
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
    let isAvailable: Bool
    let settingsViewModel: SettingsViewModel
    @AppStorage private var retainForGame: Bool

    init(game: GameType, isAvailable: Bool, settingsViewModel: SettingsViewModel) {
        self.game = game
        self.isAvailable = isAvailable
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
        .controlSize(.small)
        .settingsRowLayout()
        .disabled(!isAvailable)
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
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("MiPlay")
                            .font(.title2)
                            .fontWeight(.bold)
                        Text(L10n.text("版本 %@ (%@)", settingsViewModel.aboutInfo.appVersion, settingsViewModel.aboutInfo.buildNumber))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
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
