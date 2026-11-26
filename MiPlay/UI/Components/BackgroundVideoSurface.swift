import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class BackgroundVideoPlayback {
    let player: AVQueuePlayer
    private let looper: AVPlayerLooper

    init(videoPath: String) {
        let player = AVQueuePlayer()
        player.isMuted = true
        self.player = player
        let item = AVPlayerItem(url: URL(fileURLWithPath: videoPath))
        looper = AVPlayerLooper(player: player, templateItem: item)
    }
}

struct BackgroundVideoSurface: NSViewRepresentable {
    let playback: BackgroundVideoPlayback
    let shouldPlay: Bool
    let onFirstFrame: () -> Void

    func makeNSView(context: Context) -> SurfaceView {
        SurfaceView()
    }

    func updateNSView(_ nsView: SurfaceView, context: Context) {
        nsView.update(playback: playback, shouldPlay: shouldPlay, onFirstFrame: onFirstFrame)
    }

    static func dismantleNSView(_ nsView: SurfaceView, coordinator: ()) {
        nsView.detachPlayback()
    }

    final class SurfaceView: NSView {
        private let videoLayer = AVPlayerLayer()
        private var playback: BackgroundVideoPlayback?
        private var readinessObservation: NSKeyValueObservation?
        private var attachmentID = UUID()
        private var firstFrameDelivered = false
        private var onFirstFrame: (() -> Void)?

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.masksToBounds = true
            videoLayer.videoGravity = .resizeAspectFill
            layer?.addSublayer(videoLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isOpaque: Bool { false }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.frame = bounds
            CATransaction.commit()
        }

        func update(playback: BackgroundVideoPlayback, shouldPlay: Bool, onFirstFrame: @escaping () -> Void) {
            if self.playback !== playback {
                detachPlayback()
                self.playback = playback
                videoLayer.player = playback.player
                let attachmentID = self.attachmentID
                readinessObservation = videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, change in
                    guard change.newValue == true else { return }
                    Task { @MainActor [weak self] in
                        self?.reportReadyFrame(attachmentID: attachmentID)
                    }
                }
            }
            self.onFirstFrame = onFirstFrame
            if shouldPlay {
                if playback.player.rate == 0 { playback.player.play() }
            } else {
                playback.player.pause()
            }
        }

        func detachPlayback() {
            attachmentID = UUID()
            readinessObservation?.invalidate()
            readinessObservation = nil
            onFirstFrame = nil
            firstFrameDelivered = false
            videoLayer.player = nil
            playback?.player.pause()
            playback = nil
        }

        private func reportReadyFrame(attachmentID: UUID) {
            guard self.attachmentID == attachmentID, !firstFrameDelivered,
                  playback != nil, videoLayer.isReadyForDisplay else { return }
            firstFrameDelivered = true
            onFirstFrame?()
        }
    }
}
