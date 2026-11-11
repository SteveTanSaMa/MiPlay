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
    let action: () -> Void

    private var actionSymbol: String? {
        switch state.action {
        case .locate: return "folder.badge.plus"
        case .launch: return "play.fill"
        case .update, .resumeDownload: return "arrow.down.circle"
        case .recoverGame: return "arrow.counterclockwise.circle"
        case .none: return nil
        }
    }

    var body: some View {
        Button(action: action) {
            LauncherActionLabel(
                title: state.label,
                symbol: actionSymbol,
                isLoading: !state.isEnabled && state.label.hasSuffix("…")
            )
        }
        .buttonStyle(LauncherGlassButtonStyle())
        .focusEffectDisabled()
        .foregroundStyle(state.isEnabled ? .primary : .secondary)
        .disabled(!state.isEnabled)
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard state.isEnabled else { return .ignored }
            action()
            return .handled
        }
        .accessibilityLabel(state.label)
        .accessibilityValue(state.isEnabled ? "可执行" : "不可用，\(state.label)")
        .accessibilityHint(state.isEnabled ? "执行当前选中游戏的操作" : "当前操作不可用")
        .help(state.label)
    }
}

#Preview {
    HStack(spacing: 20) {
        PrimaryActionButton(state: .enabled(label: "启动游戏", action: .launch)) {}
        PrimaryActionButton(state: .disabled("启动中…")) {}
    }
    .padding()
}
