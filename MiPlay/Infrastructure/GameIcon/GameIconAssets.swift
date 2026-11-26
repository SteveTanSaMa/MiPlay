import Foundation
import ImageIO

nonisolated enum GameIconAssets {
    static func cacheURL(
        for gameType: GameType,
        assetRootURL: URL = LaunchCompatibilityEnvironment.defaultAssetRootURL()
    ) -> URL {
        assetRootURL.appendingPathComponent("GameIcons/\(gameType.rawValue).icns")
    }

    static func bundledURL(for gameType: GameType) -> URL? {
        Bundle.main.url(
            forResource: gameType.rawValue, withExtension: "icns", subdirectory: "RuntimeAssets/GameIcons"
        )
    }

    static func resolvedURL(for gameType: GameType, assetRootURL: URL) -> URL? {
        let cachedURL = cacheURL(for: gameType, assetRootURL: assetRootURL)
        return isUsable(cachedURL) ? cachedURL : bundledURL(for: gameType)
    }

    static func isUsable(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == "com.apple.icns",
              CGImageSourceGetStatus(source) == .statusComplete else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
    }
}
