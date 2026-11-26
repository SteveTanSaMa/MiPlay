import SwiftUI

struct GraphicsSettingsSection: View {
    let settingsViewModel: SettingsViewModel
    let gameID: String
    let gameType: GameType

    private var backend: GraphicsBackend { settingsViewModel.graphicsBackend(for: gameID) }
    private var directX12Enabled: Bool { settingsViewModel.directX12Enabled(for: gameID) }
    private var supportsDirectX12: Bool {
        LaunchCompatibilityEnvironment.profile(for: gameType).directX12LaunchArgument != nil
    }
    private var backendHelp: String {
        if directX12Enabled {
            return L10n.text("请先关闭 DirectX 12，再选择图形后端")
        }
        return L10n.text("为此游戏选择图形后端，下次启动时生效。组件导入与版本选择位于“图形组件”页")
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
                .settingsValuePicker()
                .disabled(directX12Enabled)
            }
            .settingsRowLayout()
            .settingsHelp(backendHelp)

            if backend == .gptk {
                Text("LSFG 目前仅支持 DXMT；切回 DXMT 后恢复原设置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if supportsDirectX12 {
                Toggle(L10n.text("使用 DirectX 12（实验性）"), isOn: Binding(
                    get: { settingsViewModel.directX12Enabled(for: gameID) },
                    set: { settingsViewModel.applyDirectX12($0, for: gameID) }
                ))
                .toggleStyle(CenteredSettingsToggleStyle())
                .settingsRowLayout()
                .settingsHelp(L10n.text("开启后使用 GPTK，下次启动游戏时生效；关闭后可重新选择图形后端"))
            }
        } header: {
            Text(L10n.text("图形转译"))
        }
    }
}
