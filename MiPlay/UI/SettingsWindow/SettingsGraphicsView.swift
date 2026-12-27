import SwiftUI

struct GraphicsSettingsSection: View {
    let settingsViewModel: SettingsViewModel
    let gameID: String
    let gameType: GameType
    @AppStorage(GameLaunchConfiguration.zzzLowLatencyKey) private var lowLatency = false

    @AppStorage(GameLaunchConfiguration.zzzSROnlyKey) private var srOnly = false
    @AppStorage(GameLaunchConfiguration.zzzFramePriorityKey) private var framePriority = true

    private var backend: GraphicsBackend { settingsViewModel.graphicsBackend(for: gameID) }
    private var directX12Enabled: Bool { settingsViewModel.directX12Enabled(for: gameID) }
    private var supportsDirectX12: Bool {
        LaunchCompatibilityEnvironment.profile(for: gameType).directX12LaunchArgument != nil
    }
    private var backendHelp: String {
        if directX12Enabled {
            return L10n.text("请先关闭 DirectX 12，再选择图形后端")
        }
        return backend == .gptk ? L10n.text("LSFG 仅支持 DXMT") : L10n.text("更改将在下次启动游戏时生效")
    }

    var body: some View {
        Section {
            LabeledContent(L10n.text("图形后端")) {
                Picker(L10n.text("图形后端"), selection: Binding(
                    get: { settingsViewModel.graphicsBackend(for: gameID) },
                    set: { settingsViewModel.applyGraphicsBackend($0, for: gameID) }
                )) {
                    ForEach(GraphicsBackend.allCases) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }
                .settingsValuePicker(width: 92, selectedTitle: backend.displayName)
                .disabled(directX12Enabled)
            }
            .settingsRowLayout()
            .settingsHelp(backendHelp)

            if supportsDirectX12 {
                Toggle(L10n.text("使用 DirectX 12（实验性）"), isOn: Binding(
                    get: { settingsViewModel.directX12Enabled(for: gameID) },
                    set: { settingsViewModel.applyDirectX12($0, for: gameID) }
                ))
                .toggleStyle(CenteredSettingsToggleStyle())
                .settingsRowLayout()
                .settingsHelp(L10n.text("开启后自动使用 GPTK"))
            }
            if gameType == .zenlessZoneZero && backend == .gptk && directX12Enabled
                && settingsViewModel.wineRuntimeVariant.usesCXPreview {
                Toggle(L10n.text("仅超分（实验性）"), isOn: $srOnly)
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("下次启动保留 DLSS 超分和 Reflex，禁用 DLSS 帧生成插件。测试原始帧率时请同时关闭游戏内的其他插帧。"))
                if !srOnly {
                    Toggle(L10n.text("帧生成优先（实验性）"), isOn: $framePriority)
                        .toggleStyle(CenteredSettingsToggleStyle())
                        .settingsRowLayout()
                        .settingsHelp(L10n.text("下次启动使用 GPTK 原生图形路径，保留系统默认缓冲。帧生成仍需在游戏内开启。"))
                }
                if srOnly || !framePriority {
                    Toggle(L10n.text("低延迟显示（实验性）"), isOn: $lowLatency)
                        .toggleStyle(CenteredSettingsToggleStyle())
                        .settingsRowLayout()
                        .settingsHelp(L10n.text("帧生成优先开启时暂停双缓冲。关闭优先模式后可使用双缓冲降低延迟，可能降低帧率。"))
                }
            }
        } header: {
            Text(L10n.text("图形转译"))
        }
    }
}
