import SwiftUI

public struct BackgroundMedia: Equatable, Sendable {
    public let imagePath: String
    public let videoPath: String?
    public let themePath: String?

    public init(imagePath: String, videoPath: String? = nil, themePath: String? = nil) {
        self.imagePath = imagePath
        self.videoPath = videoPath
        self.themePath = themePath
    }

    var stillOnly: BackgroundMedia {
        .init(imagePath: imagePath, themePath: themePath)
    }
}

struct BackgroundScene: View {
    let media: BackgroundMedia

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var transition = BackgroundTransition()

    private struct Configuration: Equatable {
        let media: BackgroundMedia
        let animated: Bool
        let shouldPlay: Bool
    }

    private var configuration: Configuration {
        Configuration(media: reduceMotion ? media.stillOnly : media,
                      animated: !reduceMotion, shouldPlay: !reduceMotion && scenePhase == .active)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ForEach(transition.layers) { surface in
                    BackgroundSurfaceView(
                        surface: surface,
                        size: geometry.size,
                        shouldPlay: configuration.shouldPlay,
                        onFirstFrame: { transition.firstFrameReady(for: surface.id) }
                    )
                    .opacity(transition.isVisible(surface.id) ? 1 : 0)
                    .task {
                        if surface.video == nil { transition.stillMounted(for: surface.id) }
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea(.container, edges: .vertical)
        .onChange(of: configuration, initial: true) { _, config in
            transition.update(media: config.media, animated: config.animated, shouldPlay: config.shouldPlay)
        }
        .onDisappear { transition.reset() }
    }
}

private struct BackgroundSurfaceView: View {
    let surface: BackgroundTransition.Surface
    let size: CGSize
    let shouldPlay: Bool
    let onFirstFrame: () -> Void

    var body: some View {
        ZStack {
            artwork(surface.artwork.image)
            if let video = surface.video {
                BackgroundVideoSurface(playback: video, shouldPlay: shouldPlay, onFirstFrame: onFirstFrame)
                    .frame(width: size.width, height: size.height)
            }
            artwork(surface.artwork.theme)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .compositingGroup()
    }

    private func artwork(_ image: CGImage?) -> some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
            }
        }
    }
}
