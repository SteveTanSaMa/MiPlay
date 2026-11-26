//
//  SettingsWineView.swift
//  MiPlay
//

import SwiftUI

/// Selects the shared Wine version. Each game keeps an independent environment.
struct WineSettingsView: View {
    let settingsViewModel: SettingsViewModel

    private var variant: WineRuntimeVariant { settingsViewModel.wineRuntimeVariant }
    private var stableNeedsSetup: Bool {
        guard !variant.isExperimental, settingsViewModel.activeWineDownloadTag == nil else { return false }
        if settingsViewModel.wineRecoveryRequired != nil { return true }
        switch settingsViewModel.wineStatus {
        case .ready, .unknown: return false
        default: return true
        }
    }
    private var sourceURL: URL { variant.descriptor.source.repositoryURL }

    private var runtimeHelp: String {
        guard variant.isExperimental else {
            return L10n.text("基础环境会在打开 MiPlay 时自动准备。每款游戏首次启动时创建独立环境，沿用已有游戏设置；之后分别保存")
        }
        if variant.descriptor.supportsColdStorage {
            return L10n.text("切换到此版本时可从已有归档自动还原。闲置后可保留归档和游戏环境设置")
        }
        return L10n.text("首次启动游戏时自动准备此 Wine 版本")
    }

    var body: some View {
        Form {
            runtimeSection
        }
        .formStyle(SettingsFormStyle())
    }

    // MARK: - 运行时状态

    @ViewBuilder
    private var runtimeSection: some View {
        Section {
            LabeledContent(L10n.text("Wine 版本")) {
                Picker(L10n.text("Wine 版本"), selection: Binding(
                    get: { settingsViewModel.wineRuntimeVariant },
                    set: { settingsViewModel.applyWineRuntimeVariant($0) }
                )) {
                    ForEach(WineRuntimeVariant.selectableCases, id: \.self) { choice in
                        Text(choice.descriptor.displayName)
                            .tag(choice)
                            .disabled(!choice.isAvailable())
                    }
                }
                .settingsValuePicker()
            }
            .settingsRowLayout()
            .settingsHelp(L10n.text("所选 Wine 版本适用于所有游戏，下次启动游戏时生效。不同版本分别保存每款游戏的 Wine 环境"))

            LabeledContent(L10n.text("来源")) {
                Link(destination: sourceURL) {
                    Text(sourceURL.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(Color.accentColor)
                .help(L10n.text("在浏览器中打开 Wine 运行时仓库"))
                .focusEffectDisabled()
            }
            .settingsRowLayout()

            LabeledContent(L10n.text("运行状态")) {
                if !variant.isExperimental, let task = settingsViewModel.wineDownloadTask,
                   task.state == .running || task.state == .pending {
                    OperationProgressView(.init(task: task, transfer: settingsViewModel.downloadProgress?.transfer))
                        .foregroundStyle(.primary)
                } else {
                    let status = settingsViewModel.wineStatus(for: variant)
                    if case .preparing = status {
                        OperationProgressView(title: status.label, fraction: nil)
                            .foregroundStyle(.primary)
                    } else {
                        Text(status.label)
                            .accessibilityLabel(L10n.text("运行状态：%@", status.label))
                    }
                }
            }
            .settingsRowLayout()
            .settingsHelp(runtimeHelp)
            if !variant.isExperimental, let recovery = settingsViewModel.wineRecoveryRequired {
                Label(recovery, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if stableNeedsSetup {
                LabeledContent(L10n.text("环境准备")) {
                    Button {
                        Task { await settingsViewModel.setupWineRuntime() }
                    } label: {
                        Text(L10n.text(settingsViewModel.wineRecoveryRequired == nil ? "准备环境" : "重试"))
                    }
                    .settingsActionButton()
                }
                .settingsRowLayout()
            }
        } header: {
            Text(L10n.text("Wine 运行时"))
        }
    }

}
