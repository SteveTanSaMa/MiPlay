//
//  BackgroundView.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import SwiftUI

// Source: Architecture Design → BackgroundScene 组件化重构

struct BackgroundView: View {
    let gameType: GameType?
    let media: [GameType: BackgroundMedia]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let gameType, let selectedMedia = media[gameType] {
                BackgroundScene(media: selectedMedia)
            }
        }
        .frame(width: 1280, height: 688)
        .allowsHitTesting(false)
    }
}

#Preview {
    BackgroundView(gameType: .genshinImpact, media: [:])
        .frame(width: 800, height: 500)
}
