import AppKit
import SwiftUI

/// Shows the bundled artwork immediately while the downloaded icon is decoded.
struct GameIconImage: View {
    let gameType: GameType
    let cachedURL: URL?
    @State private var cachedImage: NSImage?

    @MainActor private static let bundledImages: [GameType: NSImage] = {
        var images: [GameType: NSImage] = [:]
        for type in GameType.allCases {
            if let url = GameIconAssets.bundledURL(for: type) {
                images[type] = NSImage(contentsOf: url)
            }
        }
        return images
    }()

    var body: some View {
        Group {
            if let image = cachedImage ?? Self.bundledImages[gameType] {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            }
        }
        .task(id: cachedURL) {
            guard let cachedURL else { cachedImage = nil; return }
            let data = await Task.detached(priority: .utility) { try? Data(contentsOf: cachedURL) }.value
            guard !Task.isCancelled else { return }
            cachedImage = data.flatMap { NSImage(data: $0) }
        }
    }
}
