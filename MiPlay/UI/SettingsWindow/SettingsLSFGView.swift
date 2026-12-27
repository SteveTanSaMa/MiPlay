import SwiftUI

/// Per-game launch preferences. Shared resources are managed in Graphics Components.
struct LSFGSettingsSection: View {
    let settingsViewModel: SettingsViewModel
    let gameID: String

    private var settings: LSFGSettings { settingsViewModel.lsfgSettings(for: gameID) }
    private var resourcesAvailable: Bool {
        settingsViewModel.lsfgComponentInstalled && settingsViewModel.lsfgShaderImported
    }
    private var supported: Bool {
        WineCompatibilityCatalog.supportsLSFG(
            runtimeTag: settingsViewModel.wineRuntimeVariant.runtimeTag,
            backend: settingsViewModel.graphicsBackend(for: gameID)
        )
    }

    var body: some View {
        Section {
            Toggle(L10n.text("启用 LSFG 插帧"), isOn: binding(\.enabled))
                .toggleStyle(CenteredSettingsToggleStyle())
                // A missing component must never prevent switching an existing request off.
                .disabled(!supported || (!settings.enabled && !resourcesAvailable))
                .settingsRowLayout()
                .settingsHelp(supported
                    ? L10n.text("为当前游戏生成中间帧，下次启动游戏时生效")
                    : L10n.text("LSFG 需要兼容的 Wine 和图形后端"))

            if !settingsViewModel.lsfgShaderImported {
                LabeledContent(L10n.text("LSFG 版本"), value: L10n.text("尚未导入"))
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("在“图形组件”中导入 lsfg-vk.dll"))
            }

            if settings.enabled {
                LabeledContent(L10n.text("插帧倍率上限")) {
                    LSFGMultiplierPicker(multiplier: binding(\.multiplier))
                        .frame(width: 160, height: 22)
                        .disabled(!supported)
                }
                .settingsRowLayout()
                .settingsHelp(L10n.text("设置插帧倍率上限，建议从 2× 开始"))

                LabeledContent(L10n.text("插帧目标帧率")) {
                    Picker(L10n.text("插帧目标帧率"), selection: binding(\.targetFPS)) {
                        Text(L10n.text("自动")).tag(Int?.none)
                        ForEach([60, 90, 120, 144, 165, 240], id: \.self) {
                            Text("\($0) FPS").tag(Optional($0))
                        }
                        if let target = settings.targetFPS, ![60, 90, 120, 144, 165, 240].contains(target) {
                            Text("\(target) FPS").tag(Optional(target))
                        }
                    }
                    .settingsValuePicker(width: settings.targetFPS == nil ? 82 : 104,
                                         selectedTitle: settings.targetFPS.map { "\($0) FPS" } ?? L10n.text("自动"))
                    .disabled(!supported)
                }
                .settingsRowLayout()
                .settingsHelp(L10n.text("自动模式按主屏最高刷新率估算插帧数量"))

                Toggle(L10n.text("性能模式"), isOn: binding(\.performanceMode))
                    .toggleStyle(CenteredSettingsToggleStyle())
                    .disabled(!supported)
                    .settingsRowLayout()
                    .settingsHelp(L10n.text("减少插帧计算量，可能影响运动画面的细节"))

                LabeledContent(L10n.text("光流分辨率")) {
                    Picker(L10n.text("光流分辨率"), selection: binding(\.flowScale)) {
                        ForEach(flowScales, id: \.self) { scale in
                            Text(flowScaleTitle(scale)).tag(scale)
                        }
                    }
                    .settingsValuePicker(width: 146, selectedTitle: flowScaleTitle(settings.flowScale))
                    .disabled(!supported)
                }
            }
        } header: {
            HStack {
                Text(L10n.text("LSFG 插帧（实验性）"))
                if !settingsViewModel.lsfgComponentInstalled {
                    Spacer()
                    Text(L10n.text("尚未安装"))
                        .settingsHelp(L10n.text("此版本缺少 LSFG 运行组件，暂时无法启用插帧"))
                }
            }
        }
    }

    private var flowScales: [Double] {
        let standard = [1.0, 0.75, 0.5, 0.25]
        return standard.contains(settings.flowScale) ? standard : standard + [settings.flowScale]
    }

    private func flowScaleTitle(_ scale: Double) -> String {
        switch scale {
        case 1: L10n.text("100%（质量优先）")
        case 0.25: L10n.text("25%（速度优先）")
        default: scale.formatted(.percent.precision(.fractionLength(0)).locale(L10n.locale))
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<LSFGSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settingsViewModel.lsfgSettings(for: gameID)[keyPath: keyPath] },
            set: { value in settingsViewModel.applyLSFGSettingsChange(for: gameID) { $0[keyPath: keyPath] = value } }
        )
    }
}

/// SwiftUI's segmented picker hugs the three short titles even when its frame is wider.
private struct LSFGMultiplierPicker: NSViewRepresentable {
    @Binding var multiplier: Int

    func makeCoordinator() -> Coordinator { Coordinator($multiplier) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: ["2×", "3×", "4×"], trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.selectMultiplier(_:)))
        control.segmentDistribution = .fillEqually
        control.segmentStyle = .rounded
        control.controlSize = .small
        control.font = .systemFont(ofSize: 12)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.multiplier = $multiplier
        control.selectedSegment = multiplier - 2
        control.isEnabled = context.environment.isEnabled
        control.setAccessibilityLabel(L10n.text("插帧倍率上限"))
    }

    final class Coordinator: NSObject {
        var multiplier: Binding<Int>

        init(_ multiplier: Binding<Int>) { self.multiplier = multiplier }

        @objc func selectMultiplier(_ control: NSSegmentedControl) {
            guard control.selectedSegment >= 0 else { return }
            multiplier.wrappedValue = control.selectedSegment + 2
        }
    }
}
