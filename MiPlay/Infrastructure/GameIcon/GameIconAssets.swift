import CryptoKit
import Foundation
import ImageIO

nonisolated enum GameIconAssets {
    /// Launcher-UI artwork: the official square image, kept as-is.
    static func cacheURL(
        for gameType: GameType,
        assetRootURL: URL = LaunchCompatibilityEnvironment.defaultAssetRootURL()
    ) -> URL {
        assetRootURL.appendingPathComponent("GameIcons/\(gameType.rawValue).icns")
    }

    /// Dock/Finder artwork: the same official image rendered into the macOS
    /// rounded app-icon grid. Kept in a separate cache so the launcher UI
    /// keeps the original square artwork.
    static func dockCacheURL(
        for gameType: GameType,
        assetRootURL: URL = LaunchCompatibilityEnvironment.defaultAssetRootURL()
    ) -> URL {
        assetRootURL.appendingPathComponent("GameIcons/Dock/v2/\(gameType.rawValue).icns")
    }

    static func bundledURL(for gameType: GameType) -> URL? {
        Bundle.main.url(
            forResource: gameType.rawValue, withExtension: "icns", subdirectory: "RuntimeAssets/GameIcons"
        )
    }

    static func bundledDockURL(for gameType: GameType) -> URL? {
        Bundle.main.url(
            forResource: gameType.rawValue, withExtension: "icns",
            subdirectory: "RuntimeAssets/GameIcons/Dock/v2"
        )
    }

    static func resolvedURL(for gameType: GameType, assetRootURL: URL) -> URL? {
        let cachedURL = cacheURL(for: gameType, assetRootURL: assetRootURL)
        return isUsable(cachedURL) ? cachedURL : bundledURL(for: gameType)
    }

    /// Dock/Finder icon: the rounded-grid cache, then the packaged rounded
    /// fallback, then the square artwork so a missing transform still shows
    /// something rather than no icon.
    static func dockResolvedURL(for gameType: GameType, assetRootURL: URL) -> URL? {
        let cachedURL = dockCacheURL(for: gameType, assetRootURL: assetRootURL)
        if isUsable(cachedURL) { return cachedURL }
        if let bundled = bundledDockURL(for: gameType), isUsable(bundled) { return bundled }
        return resolvedURL(for: gameType, assetRootURL: assetRootURL)
    }

    static func isUsable(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == "com.apple.icns",
              CGImageSourceGetStatus(source) == .statusComplete else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
    }

    /// LaunchServices build identity derived from the resolved artwork and the
    /// game name. The generated `.app` bundles keep a stable path and bundle
    /// identifier across launches, so `CFBundleVersion` is the only signal that
    /// makes Finder/Dock reload changed artwork instead of reusing the cached
    /// icon. Reading 1-2 MB of cached `.icns` once per launch is acceptable.
    static func bundleVersion(iconData: Data?, displayName: String) -> String {
        var hasher = SHA256()
        hasher.update(data: iconData ?? Data())
        hasher.update(data: Data(displayName.utf8))
        let digest = hasher.finalize()
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return "2.\(value)"
    }
}
