//
//  SettingsWineView.swift
//  MiPlay
//

import SwiftUI

// Source: Architecture Design -> ADR 037-042 -> fixed runtime/shared prefix
// Source: 用户指令（2026-10-07）— 精简 Wine 设置页；下载/解压/配置由启动流程
// 自动完成（带全屏进度），此页只保留状态与 Wine "Mac Driver" 开关。

/// A shared Wine installation seeds independent per-game launch environments.
struct WineSettingsView: View {
    let settingsViewModel: SettingsViewModel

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
            LabeledContent("版本", value: settingsViewModel.fixedRuntimeTag)
                .settingsRowLayout()
            // 用户指令：来源显示为 GitHub 上该仓库的地址（可点击打开）。
            LabeledContent("来源") {
                Link(destination: settingsViewModel.wineSourceRepositoryURL) {
                    Text(settingsViewModel.wineSourceRepositoryURL.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(Color.accentColor)
                .help("在浏览器中打开 Wine 运行时仓库")
                .focusEffectDisabled()
            }
            .settingsRowLayout()
            LabeledContent("运行状态", value: settingsViewModel.wineStatus.label)
                .settingsRowLayout()
                .accessibilityRepresentation {
                    Text("运行状态：\(settingsViewModel.wineStatus.label)")
                }
            if let recovery = settingsViewModel.wineRecoveryRequired {
                Label(recovery, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)

                LabeledContent("环境准备") {
                    Button {
                        Task { await settingsViewModel.setupWineRuntime() }
                    } label: {
                        Text("重试")
                    }
                    .settingsActionButton()
                    .disabled(settingsViewModel.activeWineDownloadTag != nil)
                }
                .settingsRowLayout()
            }
        } header: {
            Text("Wine 运行时")
        } footer: {
            Text("基础环境会在打开 MiPlay 时自动准备。每款游戏首次启动时创建独立环境，沿用已有游戏设置；之后分别保存")
        }
    }

}
