//
//  StartupPreparationOverlay.swift
//  MiPlay
//

import SwiftUI

/// Keep network diagnostics in the task and logs, but avoid displaying raw
/// GitHub response bodies and shared public IP addresses in the startup UI.
enum WinePreparationFailurePresentation {
    static func message(_ detail: String) -> String {
        let normalized = detail.lowercased()
        if normalized.contains("api rate limit exceeded") || normalized.contains("ratelimitremaining=0") {
            return "GitHub 请求次数已达上限，请稍后重试。如果使用共享网络，同一公网地址的请求会共用额度。"
        }
        return detail
    }
}

// Source: 用户指令（2026-10-09）— 素材准备与 Wine 下载/配置并行，
// Wine 先完成时继续显示剩余素材进度。
//
// 全屏阻断触控：遮罩由 `LibraryViewModel.startupPhase` 驱动，从第一帧起覆盖主页，
// 直到 Wine 就绪与首张背景可显示；视频转码继续在后台完成。
// Wine 阶段失败时停在遮罩上并提供重试。

/// 启动准备全屏遮罩（并行准备，等待首张背景）。
struct StartupPreparationOverlay: View {
    let phase: LibraryViewModel.StartupPhase
    let detail: String?
    let progress: Double?
    /// 准备失败原因（非 nil 时展示重试入口）。
    let failure: String?
    let retry: () -> Void

    @AccessibilityFocusState private var isTitleFocused: Bool

    var body: some View {
        Rectangle()
            // Source: 用户反馈 — 遮罩背景改为不透明白色
            .fill(Color.white)
            .ignoresSafeArea()
            .overlay { content }
            .environment(\.colorScheme, .light)
            .foregroundStyle(.primary)
            .onAppear { isTitleFocused = true }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .accessibilityValue(accessibilityValue)
    }

    // MARK: - Content

    private var content: some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.title2.weight(.medium))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($isTitleFocused)

            if failure == nil {
                progressIndicator
            }

            if let message = messageText {
                messageView(message)
            }

            if failure != nil {
                Button("重试") { retry() }
                    .focusEffectDisabled()
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(32)
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if let value = clampedProgress {
            VStack(spacing: 6) {
                ProgressView(value: value)
                    .frame(width: 260)
                Text("\(Int(value * 100))%")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
        } else {
            ProgressView()
                .controlSize(.small)
        }
    }

    private func messageView(_ message: String) -> some View {
        Text(message)
            .font(.body)
            .foregroundStyle(failure == nil ? Color.secondary : Color.red)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)
    }

    // MARK: - Presentation facts

    private var title: String {
        switch phase {
        case .preparingWine:
            return failure == nil ? "正在准备 Wine 运行环境…" : "Wine 环境准备失败"
        case .preparingMedia:
            return failure == nil ? "正在准备背景图片…" : "背景素材准备失败"
        case .ready:
            return ""
        }
    }

    private var clampedProgress: Double? {
        progress.map { min(max($0, 0), 1) }
    }

    private var messageText: String? {
        guard let message = failure ?? detail, !message.isEmpty, message != title else { return nil }
        return failure != nil && phase == .preparingWine
            ? WinePreparationFailurePresentation.message(message)
            : message
    }

    private var accessibilityValue: String {
        if let failure {
            return phase == .preparingWine ? WinePreparationFailurePresentation.message(failure) : failure
        }
        if let value = clampedProgress {
            return "\(Int(value * 100))%，\(detail ?? "")"
        }
        return detail ?? "进行中"
    }
}
