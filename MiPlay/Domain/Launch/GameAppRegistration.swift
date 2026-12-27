import Darwin
import Foundation

/// Builds the supervisor and the native window app for a game launch.
/// The caller owns the per-game launch lease while preparing either bundle.
nonisolated enum GameAppRegistration {
    /// A background `.app` bundle launched through LaunchServices. The Wine
    /// process that owns the game window supplies the visible Dock entry.
    /// GameLauncher writes the game's output and exit status here.
    struct LaunchAppBundle: Sendable, Equatable {
        var bundleURL: URL
        var logURL: URL
        var statusURL: URL
    }

    /// Stable LaunchServices identifier for the signed per-game window bundle.
    /// The window driver, the loader and the runtime identity probe all match
    /// on this identifier, so it must be defined in one place.
    static func windowBundleIdentifier(for gameType: GameType) -> String {
        "dev.miplay.game.\(gameType.rawValue).window"
    }

    static func gameWindowEnvironment(
        for gameType: GameType,
        executablePath: String,
        assetRootURL: URL,
        usesCrossOverLoaderPaths: Bool = true,
        providesGameIdentity: Bool = true
    ) -> [String: String] {
        // The executable path is the loader's process filter and is always
        // required. Name and icon are only consumed by the branded window
        // driver; loader-only drivers take both from the signed bundle.
        var environment = [
            "MIPLAY_GUI_GAME_EXECUTABLE": LaunchCompatibilityEnvironment.windowsPath(for: executablePath),
        ]
        if providesGameIdentity {
            environment["MIPLAY_GUI_GAME_NAME"] = gameType.displayName
            if let icon = GameIconAssets.resolvedURL(for: gameType, assetRootURL: assetRootURL) {
                environment["MIPLAY_GUI_GAME_ICON"] = icon.path
            }
        }
        if usesCrossOverLoaderPaths {
            // An empty value enables guest-named links in the CrossOver
            // loader without adding DLL search directories.
            environment["WINEDLLPATH"] = ""
        }
        return environment
    }

    // MARK: - Background launch bundle

    /// Creates or refreshes the per-game `.app` bundle used for the
    /// LaunchServices launch. The bundle carries the game's display name and a
    /// GameLauncher entry (shipped in Resources) that execs the managed Wine
    /// runtime. Every write is idempotent; a missing launcher resource or a
    /// failed write returns nil and the caller falls back to the direct spawn.
    static func prepareAppBundle(
        gameType: GameType,
        assetRootURL: URL = LaunchCompatibilityEnvironment.defaultAssetRootURL(),
        launcherResourceURL: URL? = Bundle.main.url(forResource: "GameLauncher", withExtension: nil),
        fileManager: FileManager = .default
    ) -> LaunchAppBundle? {
        guard let launcherResourceURL,
              fileManager.fileExists(atPath: launcherResourceURL.path) else { return nil }

        let executableName = gameType.rawValue
        let launchRootURL = assetRootURL.deletingLastPathComponent()
            .appendingPathComponent("LaunchApps", isDirectory: true)
        let bundleURL = launchRootURL.appendingPathComponent("\(executableName).app", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)

        do {
            try fileManager.createDirectory(at: macOSURL, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

            let executableURL = macOSURL.appendingPathComponent(executableName)
            // 每次启动都会重建 bundle；入口程序没变（大小 + 修改时间一致）时不重复拷贝。
            if !LaunchCompatibilityEnvironment.isSameFileIdentity(launcherResourceURL, executableURL, fileManager: fileManager) {
                try? fileManager.removeItem(at: executableURL)
                try fileManager.copyItem(at: launcherResourceURL, to: executableURL)
            }
            try fileManager.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: executableURL.path
            )

            let infoPlist: [String: Any] = [
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": gameType.displayName,
                "CFBundleDisplayName": gameType.displayName,
                "CFBundleExecutable": executableName,
                "CFBundleIdentifier": "dev.miplay.game.\(executableName)",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "2",
                "LSUIElement": true,
                "LSApplicationCategoryType": "public.app-category.games",
            ]
            var plist = infoPlist
            let iconName = "AppIcon"
            let bundleIconURL = resourcesURL.appendingPathComponent("\(iconName).icns")
            var iconData: Data?
            if let icon = GameIconAssets.dockResolvedURL(for: gameType, assetRootURL: assetRootURL) {
                let data = try Data(contentsOf: icon)
                iconData = data
                plist["CFBundleIconFile"] = iconName
                if (try? Data(contentsOf: bundleIconURL)) != data {
                    try data.write(to: bundleIconURL, options: .atomic)
                }
            }
            // The bundle path and identifier are stable; the version is what
            // tells LaunchServices/Dock that the artwork changed.
            let version = GameIconAssets.bundleVersion(iconData: iconData, displayName: gameType.displayName)
            plist["CFBundleVersion"] = version
            plist["CFBundleShortVersionString"] = version
            let plistData = try PropertyListSerialization.data(
                fromPropertyList: plist,
                format: .xml,
                options: 0
            )
            let plistURL = contentsURL.appendingPathComponent("Info.plist")
            if (try? Data(contentsOf: plistURL)) != plistData {
                try plistData.write(to: plistURL, options: .atomic)
            }

            return LaunchAppBundle(
                bundleURL: bundleURL,
                logURL: resourcesURL.appendingPathComponent("launch.log"),
                statusURL: resourcesURL.appendingPathComponent("launch.status")
            )
        } catch {
            return nil
        }
    }

    /// Give the native Wine process that owns the game window a LaunchServices
    /// identity. Keep the loader's inode so the launcher can still supervise it.
    static func prepareGameWindowBundle(
        gameType: GameType,
        executablePath: String,
        runtimeRootURL: URL,
        launchApp: LaunchAppBundle,
        assetRootURL: URL,
        fileManager: FileManager = .default
    ) -> (executableURL: URL, runtimeNTDLLURL: URL)? {
        let runtime = runtimeRootURL.appendingPathComponent("lib/wine/x86_64-unix")
        let loader = runtime.appendingPathComponent("wine")
        let ntdll = runtime.appendingPathComponent("ntdll.so")
        guard let icon = GameIconAssets.dockResolvedURL(for: gameType, assetRootURL: assetRootURL),
              fileManager.isExecutableFile(atPath: loader.path),
              fileManager.fileExists(atPath: ntdll.path) else { return nil }

        let name = URL(fileURLWithPath: executablePath).lastPathComponent
        guard name.lowercased().hasSuffix(".exe") else { return nil }
        let parent = launchApp.bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        let bundle = parent.appendingPathComponent("GameWindow.app", isDirectory: true)
        let temporaryBundle = parent.appendingPathComponent(".miplay-window-\(UUID().uuidString).app", isDirectory: true)
        let contents = temporaryBundle.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let temporaryLoader = runtime.appendingPathComponent(".miplay-window-\(UUID().uuidString)")
        defer {
            try? fileManager.removeItem(at: temporaryBundle)
            try? fileManager.removeItem(at: temporaryLoader)
        }
        do {
            try fileManager.createDirectory(at: macOS, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: resources, withIntermediateDirectories: true)
            try fileManager.copyItem(at: loader, to: macOS.appendingPathComponent(name))
            let iconData = try Data(contentsOf: icon)
            try iconData.write(to: resources.appendingPathComponent("AppIcon.icns"), options: .atomic)
            let version = GameIconAssets.bundleVersion(iconData: iconData, displayName: gameType.displayName)

            let info: [String: String] = [
                "CFBundleExecutable": name,
                "CFBundleIdentifier": windowBundleIdentifier(for: gameType),
                "CFBundleName": gameType.displayName,
                "CFBundleDisplayName": gameType.displayName,
                "CFBundleIconFile": "AppIcon",
                "CFBundlePackageType": "APPL",
                "CFBundleVersion": version,
                "CFBundleShortVersionString": version,
            ]
            let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try infoData.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)

            let signing = Process()
            signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signing.arguments = ["--force", "--sign", "-", temporaryBundle.path]
            signing.standardOutput = FileHandle.nullDevice
            signing.standardError = FileHandle.nullDevice
            try signing.run()
            signing.waitUntilExit()
            guard signing.terminationStatus == 0 else { return nil }

            if fileManager.fileExists(atPath: bundle.path) { try fileManager.removeItem(at: bundle) }
            try fileManager.moveItem(at: temporaryBundle, to: bundle)

            // The supervisor matches the runtime loader by inode. The graphics deployment journal
            // owns this slot, and will restore the original loader when the game session ends.
            let executable = bundle.appendingPathComponent("Contents/MacOS/\(name)")
            try fileManager.linkItem(at: executable, to: temporaryLoader)
            guard rename(temporaryLoader.path, loader.path) == 0 else { return nil }
            return (executable, ntdll)
        } catch {
            return nil
        }
    }
}
