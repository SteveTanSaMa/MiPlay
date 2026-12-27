import Foundation

/// YAAGL's per-game preparation, kept outside the renderer and game files.
enum GameLaunchPreparation {
    // The former XInput option only changed this standard DualSense subkey.
    nonisolated private static let dualSenseKey = "HKLM\\System\\CurrentControlSet\\Services\\WineBus\\Devices\\054c/0ce6"
    nonisolated private struct DualSenseOverrideBackup: Codable {
        let hidraw: UInt32?
    }

    /// Finish every Wine registry command before the final prefix drain. The
    /// utility server may use a different synchronization mode/bootstrap domain
    /// from the game launched by LaunchServices, so none may survive or restart
    /// between this boundary and the actual game launch.
    nonisolated static func prepareRegistryAndDrainPrefix(
        gameType: GameType,
        resolvedProfile: LaunchCompatibilityEnvironment.LaunchCompatibilityProfile? = nil,
        region: GameClientRegion = .unknown,
        wineBinary: String,
        prefix: String,
        enableVendorExtensions: Bool,
        processManager: ProcessManager,
        drainPrefix: @Sendable () async throws -> Void
    ) async throws {
        let profile = resolvedProfile ?? LaunchCompatibilityEnvironment.profile(for: gameType)
        if profile.cleansWebviewRegistry {
            try await fixWebview(gameType: gameType, region: region, wineBinary: wineBinary,
                                 prefix: prefix, processManager: processManager)
        }
        if profile.usesStarRailVendorRegistry, enableVendorExtensions {
            // Register the requested vendor interface before deployment. The
            // launch session still verifies its files after staging and refuses
            // to launch Star Rail if the required extensions are unavailable.
            try await prepareStarRailVendorRegistry(wineBinary: wineBinary, prefix: prefix, processManager: processManager)
        }
        let restoredBackup = try await restoreLegacyDualSenseHidraw(
            wineBinary: wineBinary, prefix: prefix, processManager: processManager
        )
        try Task.checkCancellation()
        try await drainPrefix()
        // wineserver persists the registry on shutdown. Keep the backup until
        // that shutdown has completed so an interrupted rollback can be retried.
        if let restoredBackup { try FileManager.default.removeItem(at: restoredBackup) }
    }

    nonisolated private static func restoreLegacyDualSenseHidraw(
        wineBinary: String, prefix: String, processManager: ProcessManager
    ) async throws -> URL? {
        let marker = URL(fileURLWithPath: prefix, isDirectory: true).appendingPathComponent(".miplay-dualsense-xinput.json")
        guard FileManager.default.fileExists(atPath: marker.path) else { return nil }
        let backup = try JSONDecoder().decode(DualSenseOverrideBackup.self, from: Data(contentsOf: marker))
        try Task.checkCancellation()

        let environment = ManagedWineLocale.environment(adding: ["WINEPREFIX": prefix, "WINEDLLOVERRIDES": "winemenubuilder.exe=d"])
        let arguments = [dualSenseKey, "/v", "Hidraw"]
        func reg(_ args: [String]) async throws -> String {
            try await processManager.launchAndWait(executablePath: wineBinary, arguments: ["reg"] + args,
                                                   environment: environment, timeout: 15)
        }

        let output: String?
        do {
            output = try await reg(["query"] + arguments)
        } catch ProcessManager.ProcessError.exitWithError(let code, let signal, _) where code == 1 && signal == nil {
            output = nil // The key or value has not been set in this prefix.
        }
        let fields = output?.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace) }
            .first { $0.first?.lowercased() == "hidraw" }
        let value = fields.flatMap { parts -> UInt32? in
            guard parts.count == 3, parts[1] == "REG_DWORD", parts[2].lowercased().hasPrefix("0x") else { return nil }
            return UInt32(parts[2].dropFirst(2), radix: 16)
        }

        // Only undo our own value. Preserve a change made outside MiPlay.
        if value == 0 {
            if let original = backup.hidraw {
                _ = try await reg(["add"] + arguments + ["/t", "REG_DWORD", "/d", String(original), "/f"])
            } else {
                _ = try await reg(["delete"] + arguments + ["/f"])
            }
        }
        return marker
    }

    nonisolated static func webviewRegistryKeys(for gameType: GameType, region: GameClientRegion = .unknown) -> [String] {
        let mainland: String
        let international: String
        switch gameType {
        case .genshinImpact: return []
        case .petitPlanet:
            // YAAGL hyg/program-launch-game.ts (c75ad3b).
            guard region != .unknown else { return [] }
            mainland = "HKCU\\Software\\miHoYo\\星布谷地"
            international = "HKCU\\Software\\miHoYo\\PetitPlanet"
        case .zenlessZoneZero:
            mainland = "HKCU\\Software\\miHoYo\\绝区零"
            international = "HKCU\\Software\\miHoYo\\ZenlessZoneZero"
        case .honkaiStarRail:
            mainland = "HKCU\\Software\\miHoYo\\崩坏：星穹铁道"
            international = "HKCU\\Software\\Cognosphere\\Star Rail"
        }
        switch region {
        case .cn, .channel: return [mainland]
        case .global: return [international]
        case .unknown: return [mainland, international]
        }
    }

    nonisolated private static let webviewMethod = "MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267"

    nonisolated static func webviewValues(in registryOutput: String) -> [String] {
        registryOutput.split(whereSeparator: \.isNewline).compactMap { line in
            guard let name = line.split(whereSeparator: \.isWhitespace).first.map(String.init),
                  name == webviewMethod || name.hasPrefix("HOYO_WEBVIEW_RENDER_METHOD_ABTEST_") else { return nil }
            return name
        }
    }

    nonisolated static func fixWebview(gameType: GameType, region: GameClientRegion = .unknown, wineBinary: String,
                                      prefix: String, processManager: ProcessManager) async throws {
        let environment = ManagedWineLocale.environment(adding: ["WINEPREFIX": prefix, "WINEDLLOVERRIDES": "winemenubuilder.exe=d", "WINEDEBUG": "fixme-all,err-unwind"])
        func reg(_ args: [String]) async throws -> String {
            try Task.checkCancellation()
            return try await processManager.launchAndWait(executablePath: wineBinary, arguments: ["reg"] + args,
                                                          environment: environment, timeout: 15)
        }
        for key in webviewRegistryKeys(for: gameType, region: region) {
            let output: String
            do {
                output = try await reg(["query", key])
            } catch ProcessManager.ProcessError.exitWithError(let code, let signal, _) where code == 1 && signal == nil {
                // Do not create a game's entire settings key before its first launch.
                continue
            }
            for value in webviewValues(in: output) {
                _ = try await reg(["delete", key, "/v", value, "/f"])
            }
        }
    }

    /// Star Rail can inspect NGX before creating its DXGI factory. Mirror
    /// YAAGL's early registration rather than relying on DXMT's later setup.
    nonisolated static func prepareStarRailVendorRegistry(wineBinary: String, prefix: String, processManager: ProcessManager) async throws {
        let identifier = "{41FCC608-8496-4DEF-B43E-7D9BD675A6FF}"
        let operations = [
            ["reg", "add", "HKLM\\SOFTWARE\\NVIDIA Corporation\\Global", "/v", identifier, "/t", "REG_BINARY", "/d", "01", "/f"],
            ["reg", "add", "HKLM\\SYSTEM\\ControlSet001\\Services\\nvlddmkm", "/v", identifier, "/t", "REG_BINARY", "/d", "01", "/f"],
            ["reg", "add", "HKLM\\SOFTWARE\\NVIDIA Corporation\\Global\\NGXCore", "/v", "FullPath", "/t", "REG_SZ", "/d", "C:\\Windows\\System32", "/f"],
        ]
        for arguments in operations {
            try Task.checkCancellation()
            _ = try await processManager.launchAndWait(executablePath: wineBinary, arguments: arguments, environment: ManagedWineLocale.environment(adding: ["WINEPREFIX": prefix, "WINEDLLOVERRIDES": "winemenubuilder.exe=d"]), timeout: 15)
        }
    }
}
