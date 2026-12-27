import Foundation

extension GameAppRegistration {
    nonisolated struct PreparedLaunch: Sendable {
        let helper: LaunchAppBundle?
        let environment: [String: String]
        let windowBundlePrepared: Bool
    }

    /// Prepares both LaunchServices identities while the caller owns the
    /// runtime and graphics deployment journal. The journal owns the loader
    /// slot even if the signed window app now provides the loader's inode.
    nonisolated static func prepare(
        gameType: GameType, executablePath: String, runtimeRootURL: URL, assetRootURL: URL,
        profile: WineCompatibilityCatalog.Profile?, driverApplied: Bool, loaderApplied: Bool
    ) -> PreparedLaunch {
        let helper = prepareAppBundle(gameType: gameType, assetRootURL: assetRootURL)
        guard let registration = profile?.windowRegistration,
              registration.entryPoint == .driver ? driverApplied : loaderApplied else {
            return PreparedLaunch(helper: helper, environment: [:], windowBundlePrepared: false)
        }
        var environment = gameWindowEnvironment(
            for: gameType, executablePath: executablePath, assetRootURL: assetRootURL,
            usesCrossOverLoaderPaths: registration.usesCrossOverLoaderPaths,
            providesGameIdentity: registration.usesGameIdentityEnvironment
        )
        let window: (executableURL: URL, runtimeNTDLLURL: URL)?
        if loaderApplied, let helper {
            window = prepareGameWindowBundle(
                gameType: gameType, executablePath: executablePath, runtimeRootURL: runtimeRootURL,
                launchApp: helper, assetRootURL: assetRootURL
            )
        } else {
            window = nil
        }
        if let window {
            environment["MIPLAY_GUI_GAME_BUNDLE_EXECUTABLE"] = window.executableURL.path
            environment["MIPLAY_GUI_GAME_RUNTIME_NTDLL"] = window.runtimeNTDLLURL.path
        }
        return PreparedLaunch(helper: helper, environment: environment, windowBundlePrepared: window != nil)
    }
}
