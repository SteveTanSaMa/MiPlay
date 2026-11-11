import SwiftUI

struct GraphicsSettingsSection: View {
    let settingsViewModel: SettingsViewModel
    let gameID: String

    private var backend: GraphicsBackend { settingsViewModel.graphicsBackend(for: gameID) }

    var body: some View {
        Section {
            LabeledContent("图形后端") {
                Picker("图形后端", selection: Binding(
                    get: { settingsViewModel.graphicsBackend(for: gameID) },
                    set: { settingsViewModel.applyGraphicsBackend($0, for: gameID) }
                )) {
                    ForEach(GraphicsBackend.allCases) { backend in
                        Text(backend.displayName).tag(backend)
                    }
                }
                .settingsValuePicker()
            }

            if backend == .gptk {
                Text("LSFG 目前仅支持 DXMT；切回 DXMT 后恢复原设置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("图形转译")
        } footer: {
            Text("为此游戏选择图形后端，下次启动时生效。组件导入与版本选择位于“通用”设置")
        }
    }
}
