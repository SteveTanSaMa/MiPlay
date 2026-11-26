import ImageIO
import SwiftUI

nonisolated struct BackgroundArtwork: Sendable {
    let image: CGImage?
    let theme: CGImage?

    static func decode(_ media: BackgroundMedia) -> Self {
        let image = decodeImage(at: media.imagePath)
        let theme = media.themePath.flatMap { !Task.isCancelled ? decodeImage(at: $0) : nil }
        return Self(image: image, theme: theme)
    }

    private static func decodeImage(at path: String) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

@Observable
final class BackgroundTransition {
    struct Surface: Identifiable {
        let id = UUID()
        let media: BackgroundMedia
        let artwork: BackgroundArtwork
        let video: BackgroundVideoPlayback?
    }

    private(set) var current: Surface?
    private(set) var incoming: Surface?
    private var revealing = false
    private var request: BackgroundMedia?
    private var animated = false
    private var shouldPlay = false
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var videoDeadline: Task<Void, Never>?

    var layers: [Surface] { [current, incoming].compactMap { $0 } }

    func isVisible(_ id: UUID) -> Bool {
        id == current?.id || (revealing && id == incoming?.id)
    }

    func update(media: BackgroundMedia, animated: Bool, shouldPlay: Bool) {
        self.animated = animated
        let playbackChanged = shouldPlay != self.shouldPlay
        self.shouldPlay = shouldPlay
        if request != media {
            request = media
            if !revealing { prepareRequestedMedia() }
        }
        if playbackChanged { scheduleVideoDeadline() }
    }

    func firstFrameReady(for id: UUID) {
        guard let incoming, incoming.id == id, incoming.video != nil,
              incoming.media == request, !revealing else { return }
        reveal(incoming)
    }

    func stillMounted(for id: UUID) {
        guard let incoming, incoming.id == id, incoming.video == nil,
              incoming.media == request, !revealing else { return }
        reveal(incoming)
    }

    func reset() {
        preparation?.cancel()
        videoDeadline?.cancel()
        request = nil
        current = nil
        incoming = nil
        revealing = false
    }

    private func prepareRequestedMedia() {
        preparation?.cancel()
        videoDeadline?.cancel()
        incoming = nil
        guard let request, request != current?.media else { return }
        preparation = Task { [weak self] in
            let decoding = Task.detached(priority: .utility) { BackgroundArtwork.decode(request) }
            let artwork = await withTaskCancellationHandler { await decoding.value } onCancel: { decoding.cancel() }
            guard !Task.isCancelled, let self, self.request == request else { return }
            let video = request.videoPath.map { BackgroundVideoPlayback(videoPath: $0) }
            let surface = Surface(media: request, artwork: artwork, video: video)
            if video != nil {
                if current == nil, artwork.image != nil {
                    current = Surface(media: request.stillOnly, artwork: artwork, video: nil)
                }
                incoming = surface
                scheduleVideoDeadline()
            } else if artwork.image != nil {
                if current == nil { current = surface }
                else { incoming = surface }
            }
        }
    }

    private func scheduleVideoDeadline() {
        videoDeadline?.cancel()
        guard shouldPlay, !revealing, let incoming, incoming.video != nil else { return }
        let id = incoming.id
        videoDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, let incoming = self.incoming, incoming.id == id else { return }
            if incoming.artwork.image != nil {
                self.incoming = Surface(media: incoming.media, artwork: incoming.artwork, video: nil)
            } else {
                self.incoming = nil
            }
        }
    }

    private func reveal(_ surface: Surface) {
        videoDeadline?.cancel()
        if !animated || current == nil {
            finishReveal(id: surface.id)
            return
        }
        withAnimation(.easeInOut(duration: 0.22), completionCriteria: .removed) {
            revealing = true
        } completion: { [weak self] in
            self?.finishReveal(id: surface.id)
        }
    }

    private func finishReveal(id: UUID) {
        guard let incoming, incoming.id == id else { return }
        current = incoming
        self.incoming = nil
        revealing = false
        if request != current?.media { prepareRequestedMedia() }
    }
}
