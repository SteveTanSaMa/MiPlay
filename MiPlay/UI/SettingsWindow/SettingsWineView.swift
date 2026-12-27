//
//  SettingsWineView.swift
//  MiPlay
//

import SwiftUI

/// Global Wine version management: one list of approved catalog entries with
/// install state, download and delete actions. Selection applies to all games.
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
            return L10n.text("每款游戏首次启动时创建独立环境")
        }
        if variant.usesCXPreview { return L10n.text("CrossArch + GPTK · 默认模拟 RTX 5090 · 支持沉浸式窗口和 DualSense 原生触觉") }
        if variant.usesMetalSharp { return L10n.text("支持沉浸式窗口和 DualSense 原生触觉") }
        return L10n.text("ARM Wine 暂不支持原生手柄触觉")
    }

    var body: some View {
        Form {
            versionListSection
            runtimeSection
        }
        .formStyle(SettingsFormStyle())
        .task { await settingsViewModel.refreshWineVersionList() }
    }

    // MARK: - 版本列表

    @ViewBuilder
    private var versionListSection: some View {
        Section {
            if settingsViewModel.wineVersionRows.isEmpty {
                Text(L10n.text("暂无可用 Wine 版本"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(settingsViewModel.wineVersionRows) { version in
                    versionRow(version)
                }
            }
        } header: {
            Text(L10n.text("Wine 版本"))
        } footer: {
            Text(L10n.text("所选版本适用于所有游戏，下次启动游戏时生效。卸载后该版本会回到可下载状态。"))
        }
    }

    @ViewBuilder
    private func versionRow(_ version: WineVersionInfo) -> some View {
        let choice = WineRuntimeDescriptor.approved(tag: version.tagName)?.variant
        HStack(spacing: 10) {
            if version.isDownloaded {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(L10n.text("已安装"))
            } else if choice?.usesCXPreview == true {
                Text(L10n.text("需本机构建"))
            } else {
                Button {
                    Task { await settingsViewModel.downloadWineVersion(version.tagName) }
                } label: {
                    Image(systemName: "icloud.and.arrow.down")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L10n.text("下载"))
                .help(L10n.text("下载该 Wine 版本"))
                .disabled(choice?.isAvailable() != true || settingsViewModel.activeWineDownloadTag != nil)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(version.name)
                Text(versionSubtitle(version))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if choice?.isAvailable() == false && choice?.usesARM64Graphics == true {
                Text(L10n.text("需要 Apple 芯片和 macOS 26.4 或更高版本"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else if version.isSelected, version.isDownloaded {
                Text(L10n.text("使用中"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            if version.isDownloaded && choice?.usesCXPreview != true {
                Button(role: .destructive) {
                    Task { await settingsViewModel.deleteWineVersion(version.tagName) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L10n.text("删除"))
                .help(L10n.text("删除该 Wine 版本"))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard let choice, choice.isAvailable(), version.isDownloaded, !version.isSelected else { return }
            settingsViewModel.applyWineRuntimeVariant(choice)
        }
    }

    private func versionSubtitle(_ version: WineVersionInfo) -> String {
        if WineRuntimeDescriptor.approved(tag: version.tagName)?.variant.usesCXPreview == true {
            return L10n.text("本机构建 · ARM64 · macOS 27+")
        }
        var parts: [String] = []
        if let architecture = WineRuntimeDescriptor.approved(tag: version.tagName)?.variant.nativeArchitecture {
            parts.append(architecture)
        }
        if version.fileSize > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: version.fileSize, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 运行时状态

    @ViewBuilder
    private var runtimeSection: some View {
        Section {
            LabeledContent(L10n.text("来源")) {
                Link(destination: sourceURL) {
                    Text(sourceURL.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .foregroundStyle(SettingsPalette.link)
                .help(L10n.text("在浏览器中打开 Wine 运行时仓库"))
                .focusEffectDisabled()
            }
            .settingsRowLayout()

            LabeledContent(L10n.text("运行状态")) {
                if let task = settingsViewModel.wineDownloadTask,
                   task.state == .running || task.state == .pending {
                    OperationProgressView(.init(task: task, transfer: settingsViewModel.downloadProgress?.transfer))
                        .foregroundStyle(.primary)
                } else {
                    let status = settingsViewModel.wineStatus(for: variant)
                    if case .preparing = status {
                        OperationProgressView(title: status.label, fraction: nil)
                            .foregroundStyle(.primary)
                    } else {
                        let label = statusLabel(status)
                        Text(label)
                            .accessibilityLabel(L10n.text("运行状态：%@", label))
                    }
                }
            }
            .settingsRowLayout()
            .settingsHelp(runtimeHelp)
            if !variant.isExperimental, let recovery = settingsViewModel.wineRecoveryRequired {
                Label(recovery, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if stableNeedsSetup {
                LabeledContent(L10n.text("环境准备")) {
                    Button {
                        Task { await settingsViewModel.setupWineRuntime(tagName: variant.runtimeTag) }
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

    private func statusLabel(_ status: SettingsViewModel.WineStatusText) -> String {
        if case .ready = status {
            return L10n.text("已就绪 (%@)", variant.descriptor.displayName)
        }
        return status.label
    }
}
