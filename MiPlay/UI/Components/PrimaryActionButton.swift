//
//  PrimaryActionButton.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import SwiftUI

// Source: UI Design → 组件树 → PrimaryActionButton
// Source: UI Design → 底部操作区状态映射

/// 主操作按钮组件。
/// 根据游戏状态显示不同的按钮样式和文字。
// Source: UI Design → UI-11/UI-12 — 材质按钮 + hover 效果
struct PrimaryActionButton: View {
    let state: LibraryViewModel.PrimaryButtonState
    let detail: String?
    let size: CGSize
    let action: () -> Void

    init(
        state: LibraryViewModel.PrimaryButtonState,
        detail: String? = nil,
        size: CGSize = LauncherControlMetrics.actionSize,
        action: @escaping () -> Void
    ) {
        self.state = state
        self.detail = detail
        self.size = size
        self.action = action
    }

    private var actionSymbol: String? {
        switch state.action {
        case .locate, .chooseInstallationDirectory: return "folder.badge.plus"
        case .reauthorizeDirectory: return "folder"
        case .launch: return "play.fill"
        case .update, .resumeDownload, .predownload: return "arrow.down.circle"
        case .recoverGame, .retryRecovery: return "arrow.counterclockwise.circle"
        case .none: return nil
        }
    }

    var body: some View {
        Button(action: action) {
            if case .inProgress = state {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    let phase = detail ?? ""
                    Text(verbatim: phase.isEmpty ? state.label : phase)
                        .font(.headline)
                        .monospacedDigit()
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 10)
            } else {
                LauncherActionLabel(title: state.label, symbol: actionSymbol)
            }
        }
        .buttonStyle(LauncherGlassButtonStyle(size: size, busy: state.isLoading))
        .focusEffectDisabled()
        .foregroundStyle(.primary)
        .disabled(!state.isEnabled)
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard state.isEnabled else { return .ignored }
            action()
            return .handled
        }
        .accessibilityLabel(state.label)
        .accessibilityHint(detail ?? (state.isEnabled ? L10n.text("执行当前选中游戏的操作") : ""))
        .help([state.label, detail].compactMap { $0 }.joined(separator: "\n"))
    }
}

#Preview {
    HStack(spacing: 20) {
        PrimaryActionButton(state: .enabled(label: L10n.text("启动游戏"), action: .launch)) {}
        PrimaryActionButton(state: .inProgress(L10n.text("启动中…"))) {}
    }
    .padding()
}
