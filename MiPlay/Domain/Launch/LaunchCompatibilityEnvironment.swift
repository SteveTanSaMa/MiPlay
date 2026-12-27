//
//  LaunchCompatibilityEnvironment.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/10/5.
//

import CryptoKit
import Darwin
import Foundation

nonisolated enum GameCompatibilityOption: String, CaseIterable, Sendable {
    case steam, timeoutFix, esync, videoDecode, networkWindow, fex
}

/// Missing keys inherit the current recommendation for this game.
nonisolated struct GameCompatibilityOverrides: Codable, Equatable, Sendable {
    private var values: [String: Bool] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        values = try container.decode([String: Bool].self, forKey: .values)
        // Retired switches must not override built-in fixes or mark the profile as customized.
        for key in ["dualSense", "webview", "passwordFallback", "directInput"] {
            values.removeValue(forKey: key)
        }
    }

    // The ARM translator is a runtime choice, independent of game fixes.
    var recommendedKeepingTranslator: Self {
        var result = Self()
        result[.fex] = self[.fex]
        return result
    }

    subscript(option: GameCompatibilityOption) -> Bool? {
        get { values[option.rawValue] }
        set { values[option.rawValue] = newValue }
    }
}

// Source: Architecture Design -> Service Contract -> LaunchOrchestrator
// Source: Docs/05-implementation/implementation-notes.md -> Launch Compatibility Environment

/// Launch-time compatibility staging for the fixed managed Wine runtime and
/// the shared prefix. The supported games require these staged facts before
/// the game process starts:
///
/// 1. The game-provided anti-cheat driver file must exist in the shared prefix
///    so the game's driver load attempt resolves against the prefix copy.
/// 2. The DXMT renderer layer must replace the managed runtime's D3D frontend;
///    pristine build files are preserved as `.bak` on the first patch.
/// 3. Per-game helper files that conflict with the selected launch route are
///    moved aside for the process and restored after it exits.
/// 4. Genshin Impact and ZZZ use a staged Steam compatibility stub; Star Rail
///    uses Jadeite with its two payloads. Petit Planet is temporarily direct
///    (see `usesSteamCompatibilityStub(for:)`) while the no-stub launch is tested.
///
/// Every step is idempotent and best-effort; missing runtime assets are
/// reported to the caller instead of blocking the launch.
enum LaunchCompatibilityEnvironment {
    /// Where the launcher hands the game to Wine. This is the single per-game
    /// route decision that drives staging, required assets and invocation.
    nonisolated enum LaunchRoute: Sendable, Equatable {
        /// Run the staged `C:\windows\system32\steam.exe` stub with the game exe.
        case steamStub
        /// Run the staged Jadeite launcher with the game exe.
        case jadeite
        /// Run the game exe directly.
        case direct
        /// The game has no supported launch route yet.
        case unavailable

        /// Stable identifier for launch logs.
        nonisolated var logName: String {
            switch self {
            case .steamStub: return "steamStub"
            case .jadeite: return "jadeite"
            case .direct: return "direct"
            case .unavailable: return "unavailable"
            }
        }

        /// Assets that must exist for this route. Direct launches need none.
        nonisolated var requiredAssetNames: [String] {
            switch self {
            case .steamStub: return ["steam64.exe", "steam32.exe", "lsteamclient64.dll", "lsteamclient32.dll"]
            case .jadeite: return LaunchCompatibilityEnvironment.jadeiteFileNames
            case .direct, .unavailable: return []
            }
        }
    }

    /// Game files that conflict with the selected route, moved aside for the
    /// session and restored after the process exits.
    nonisolated enum StagedGameFilePaths: Sendable, Equatable {
        case none
        case all([String])
        /// Mainland/channel use `mainland`; global uses `global`; `nil`
        /// (region not yet detected) covers both.
        case byRegion(mainland: [String], global: [String])

        nonisolated func paths(for region: GameClientRegion?) -> [String] {
            switch self {
            case .none:
                return []
            case .all(let paths):
                return paths
            case .byRegion(let mainland, let global):
                guard let region else { return mainland + global }
                return region == .global ? global : mainland
            }
        }

        /// Whether the paths depend on the detected client region.
        nonisolated var requiresRegionResolution: Bool {
            if case .byRegion = self { return true }
            return false
        }

        /// Every path this profile can ever stage, for lease/recovery checks.
        nonisolated var allPaths: [String] {
            switch self {
            case .none:
                return []
            case .all(let paths):
                return paths
            case .byRegion(let mainland, let global):
                return mainland + global
            }
        }
    }

    /// One complete, auditable description of a game's launch compatibility
    /// contract. Everything that differs per game lives here; the launch
    /// pipeline only reads these fields. To change or debug a game's launch
    /// behavior, edit its single case in `profile(for:)`.
    nonisolated struct LaunchCompatibilityProfile: Sendable, Equatable {
        fileprivate(set) var useFEX = false
        fileprivate(set) var route: LaunchRoute
        /// Jadeite always touches the installation; other routes only when a
        /// staged/backup file is actually present.
        let requiresGameFileWriteLease: Bool

        // Staging
        let stagesGameDriver: Bool
        let cleansWebviewRegistry: Bool
        let requiresVendorExtensions: Bool
        let usesStarRailVendorRegistry: Bool
        let stagedGameFilePaths: StagedGameFilePaths
        /// Paths left by earlier MiPlay versions that still need recovery even
        /// though the route no longer stages them.
        let legacyRestorationPaths: [String]

        // Launch behavior
        fileprivate(set) var networkWindow: GameLaunchNetworkWindow.Policy?
        let supportsNativeDualSenseHaptics: Bool
        let directX12LaunchArgument: String?
        /// Extra arguments for a direct launch (currently Genshin's cloud flags).
        let directLaunchArguments: [String]
        fileprivate(set) var additionalEnvironment: [String: String]
        let supportsCompatibilityDLLReplacement: Bool

        // Wine artifact policy
        let enablesDualSenseDeviceLookup: Bool
        let requiresDLSSAdapterDescriptionForD3D12: Bool

        /// nil means that this game lacks the required integration.
        func recommendation(_ option: GameCompatibilityOption) -> Bool? {
            switch option {
            case .fex: useFEX
            case .steam: route == .jadeite ? nil : usesSteamStub
            case .timeoutFix: additionalEnvironment["WINE_ENABLE_TIMEOUT_FIX"] == "1"
            case .esync: additionalEnvironment["WINEESYNC"] == "1"
            case .videoDecode: additionalEnvironment["GST_PLUGIN_FEATURE_RANK"] != nil
            case .networkWindow: networkWindow == nil ? nil : true
            }
        }

        var canLaunch: Bool { route != .unavailable }

        var usesSteamStub: Bool { route == .steamStub }

        /// Active staging paths plus paths left by earlier MiPlay versions.
        var gameFileRestorationPaths: [String] {
            stagedGameFilePaths.allPaths + legacyRestorationPaths
        }

        func temporaryGameFilePaths(region: GameClientRegion?) -> [String] {
            stagedGameFilePaths.paths(for: region)
        }

        func directX12Argument(renderer: GameRenderer, requested: Bool) -> String? {
            guard requested, renderer == .gptk else { return nil }
            return directX12LaunchArgument
        }
    }

    nonisolated static func profile(for gameType: GameType, overrides: GameCompatibilityOverrides) -> LaunchCompatibilityProfile {
        var result = profile(for: gameType)
        for option in GameCompatibilityOption.allCases {
            guard let enabled = overrides[option], result.recommendation(option) != nil else { continue }
            switch option {
            case .fex: result.useFEX = enabled
            case .steam: result.route = enabled ? .steamStub : .direct
            case .timeoutFix: result.additionalEnvironment["WINE_ENABLE_TIMEOUT_FIX"] = enabled ? "1" : "0"
            case .esync:
                result.additionalEnvironment["WINEESYNC"] = enabled ? "1" : "0"
                result.additionalEnvironment["WINEMSYNC"] = enabled ? "0" : "1"
            case .videoDecode:
                if !enabled { result.additionalEnvironment.removeValue(forKey: "GST_PLUGIN_FEATURE_RANK") }
            case .networkWindow:
                if !enabled { result.networkWindow = nil }
            }
        }
        return result
    }

    /// The single per-game compatibility table. Each case is the complete
    /// contract for that game; the rest of the launcher is game-agnostic.
    nonisolated static func profile(for gameType: GameType) -> LaunchCompatibilityProfile {
        let videoDecodeRank = "atdec:MAX,avdec_h264:MAX"
        switch gameType {
        case .genshinImpact:
            return LaunchCompatibilityProfile(
                route: .steamStub,
                requiresGameFileWriteLease: false,
                stagesGameDriver: true,
                cleansWebviewRegistry: false,
                requiresVendorExtensions: false,
                usesStarRailVendorRegistry: false,
                stagedGameFilePaths: .byRegion(
                    mainland: ["YuanShen_Data/Plugins/vulkan-1.dll"],
                    global: ["GenshinImpact_Data/Plugins/vulkan-1.dll"]
                ),
                legacyRestorationPaths: [],
                networkWindow: nil,
                supportsNativeDualSenseHaptics: true,
                directX12LaunchArgument: nil,
                directLaunchArguments: ["-platform_type", "CLOUD_THIRD_PARTY_PC", "-is_cloud", "1"],
                additionalEnvironment: [
                    "WINEESYNC": "1",
                    "WINEMSYNC": "0",
                    "WINE_ENABLE_TIMEOUT_FIX": "1",
                    "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
                ],
                supportsCompatibilityDLLReplacement: true,
                enablesDualSenseDeviceLookup: true,
                requiresDLSSAdapterDescriptionForD3D12: false
            )
        case .honkaiStarRail:
            // Keep Sony's native Bluetooth input while Star Rail's DirectInput
            // compatibility with the USB haptics bridge needs further sampling.
            return LaunchCompatibilityProfile(
                route: .jadeite,
                requiresGameFileWriteLease: true,
                stagesGameDriver: false,
                cleansWebviewRegistry: true,
                requiresVendorExtensions: true,
                usesStarRailVendorRegistry: true,
                stagedGameFilePaths: .all([
                    "StarRail_Data/Plugins/x86_64/vulkan-1.dll",
                    "StarRail_Data/Plugins/x86_64/crashreport.exe",
                ]),
                legacyRestorationPaths: [],
                networkWindow: .starRail,
                supportsNativeDualSenseHaptics: false,
                directX12LaunchArgument: nil,
                directLaunchArguments: [],
                additionalEnvironment: [
                    "WINEMSYNC": "1",
                    "WINEESYNC": "0",
                    "WINE_ENABLE_TIMEOUT_FIX": "0",
                    "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
                    "DXMT_CONFIG": "d3d11.preferredMaxFrameRate=60;dxgi.customVendorId=10de;dxgi.customDeviceId=2684;",
                ],
                supportsCompatibilityDLLReplacement: true,
                enablesDualSenseDeviceLookup: false,
                requiresDLSSAdapterDescriptionForD3D12: false
            )
        case .zenlessZoneZero:
            return LaunchCompatibilityProfile(
                route: .steamStub,
                requiresGameFileWriteLease: false,
                stagesGameDriver: true,
                cleansWebviewRegistry: true,
                requiresVendorExtensions: false,
                usesStarRailVendorRegistry: false,
                stagedGameFilePaths: .none,
                // The bundled Vulkan loader is no longer staged, but an
                // interrupted older session may still have moved it aside.
                legacyRestorationPaths: ["ZenlessZoneZero_Data/Plugins/x86_64/vulkan-1.dll"],
                networkWindow: nil,
                supportsNativeDualSenseHaptics: true,
                directX12LaunchArgument: "-use-d3d12",
                directLaunchArguments: [],
                additionalEnvironment: [
                    "WINEMSYNC": "1",
                    "WINEESYNC": "0",
                    "WINE_ENABLE_TIMEOUT_FIX": "1",
                    "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
                ],
                supportsCompatibilityDLLReplacement: true,
                enablesDualSenseDeviceLookup: false,
                requiresDLSSAdapterDescriptionForD3D12: true
            )
        case .petitPlanet:
            // 直启验证：临时 `.direct`，用于测试不挂 Steam 存根能否启动。
            // 恢复共用存根：把 route 改回 `.steamStub` 即可，无需改其它代码。
            return LaunchCompatibilityProfile(
                route: .direct,
                requiresGameFileWriteLease: false,
                stagesGameDriver: true,
                cleansWebviewRegistry: true,
                requiresVendorExtensions: false,
                usesStarRailVendorRegistry: false,
                stagedGameFilePaths: .all([
                    "PetitPlanet_Data/Plugins/x86_64/crashreport.exe",
                    "PetitPlanet_Data/Plugins/x86_64/vulkan-1.dll",
                ]),
                legacyRestorationPaths: [],
                networkWindow: nil,
                supportsNativeDualSenseHaptics: true,
                directX12LaunchArgument: nil,
                directLaunchArguments: [],
                additionalEnvironment: [
                    "WINEMSYNC": "1",
                    "WINEESYNC": "0",
                    "WINE_ENABLE_TIMEOUT_FIX": "1",
                    "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
                ],
                supportsCompatibilityDLLReplacement: true,
                enablesDualSenseDeviceLookup: false,
                requiresDLSSAdapterDescriptionForD3D12: false
            )
        }
    }

    /// Facts about one staging pass for structured launch diagnostics.
    struct StagingResult: Sendable, Equatable {
        var stagedFileCount: Int
        var missingAssetNames: [String]
        var stagedGameFiles: [StagedGameFile]
        /// 本次 staging 使用的资产来源标识（`bundledRuntimeAssets` / `appSupportRuntimeAssets`）。
        var assetSource: String
        var vendorExtensionsReady: Bool

        nonisolated init(
            stagedFileCount: Int,
            missingAssetNames: [String],
            stagedGameFiles: [StagedGameFile],
            assetSource: String,
            vendorExtensionsReady: Bool = false
        ) {
            self.stagedFileCount = stagedFileCount
            self.missingAssetNames = missingAssetNames
            self.stagedGameFiles = stagedGameFiles
            self.assetSource = assetSource
            self.vendorExtensionsReady = vendorExtensionsReady
        }
    }

    /// A game file that is moved aside for the launch and restored after the
    /// game process exits.
    struct StagedGameFile: Sendable, Equatable {
        var originalURL: URL
        var backupURL: URL
        var gameDirectoryURL: URL?

        nonisolated init(originalURL: URL, backupURL: URL, gameDirectoryURL: URL? = nil) {
            self.originalURL = originalURL
            self.backupURL = backupURL
            self.gameDirectoryURL = gameDirectoryURL
        }
    }

    /// The program the managed Wine binary executes for this game, with the
    /// arguments that follow the Wine binary itself.
    struct LaunchInvocation: Sendable, Equatable {
        var program: String
        var arguments: [String]

        nonisolated init(program: String, arguments: [String]) {
            self.program = program
            self.arguments = arguments
        }
    }

    nonisolated private static let rendererFileNames = ["d3d10core.dll", "d3d11.dll", "dxgi.dll"]

    // MARK: - Asset locations

    /// 运行期**可写**资源根目录（App Support）。图标缓存等生成物写在这里，
    /// 删除 App Support 后会被重新生成。
    nonisolated static func defaultAssetRootURL() -> URL {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("MiPlay/RuntimeAssets", isDirectory: true)
    }

    /// 随包资源根目录：项目根的 `RuntimeAssets/`（DXMT 渲染层、Steam 兼容存根；
    /// 以文件夹引用加入 app target，保留目录结构复制到
    /// `MiPlay.app/Contents/Resources/RuntimeAssets`）。
    /// 这些资产 MiPlay 目前不会自行下载，必须随包分发，删除 App Support 后仍能从零启动。
    nonisolated static func bundledAssetRootURL() -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent("RuntimeAssets", isDirectory: true)
    }

    /// staging 读取的资产来源：按顺序取第一个含 `dxmt/d3d11.dll` 的候选目录
    /// （随包资源优先，App Support 运行期目录作为历史位置/手工替换的回退）。
    nonisolated static func resolvedAssetSourceRootURL(fileManager: FileManager = .default) -> URL {
        let candidates = [bundledAssetRootURL(), defaultAssetRootURL()].compactMap { $0 }
        return resolveAssetSourceRoot(candidates: candidates, fileManager: fileManager)
            ?? defaultAssetRootURL()
    }

    /// 纯函数形式（可测试）：返回第一个含 `dxmt/d3d11.dll` 的候选目录。
    nonisolated static func resolveAssetSourceRoot(candidates: [URL], fileManager: FileManager) -> URL? {
        candidates.first { candidate in
            fileManager.fileExists(
                atPath: candidate.appendingPathComponent("dxmt/d3d11.dll").path
            )
        }
    }

    /// 资产来源标识（写进启动日志，用于确认干净安装走的是随包资源还是运行期资源）。
    nonisolated static func assetSourceIdentifier(for assetRootURL: URL) -> String {
        if let bundled = bundledAssetRootURL(), assetRootURL == bundled {
            return "bundledRuntimeAssets"
        }
        return "appSupportRuntimeAssets"
    }

    // MARK: - Staging

    nonisolated static func stage(
        gameType: GameType,
        resolvedProfile: LaunchCompatibilityProfile? = nil,
        gameDirectory: URL,
        clientRegion: GameClientRegion? = nil,
        prefixURL: URL,
        runtimeRootURL: URL,
        assetRootURL: URL = resolvedAssetSourceRootURL(),
        enableVendorExtensions: Bool = false,
        stageRenderer: Bool = true,
        stageGameExecutables: Bool = true,
        gameFileLease: GameInstallationLease? = nil,
        fileManager: FileManager = .default
    ) -> StagingResult {
        let compatibility = resolvedProfile ?? profile(for: gameType)
        var stagedFileCount = 0
        var missingAssetNames: [String] = []
        var stagedGameFiles: [StagedGameFile] = []

        let system32URL = prefixURL.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
        let syswow64URL = prefixURL.appendingPathComponent("drive_c/windows/syswow64", isDirectory: true)
        let windowsRuntimeLibURL = runtimeRootURL.appendingPathComponent("lib/wine/x86_64-windows", isDirectory: true)
        let unixRuntimeLibURL = runtimeRootURL.appendingPathComponent("lib/wine/x86_64-unix", isDirectory: true)
        let dxmtURL = assetRootURL.appendingPathComponent("dxmt", isDirectory: true)
        var vendorExtensionsReady = false

        // 1. Anti-cheat driver file provided by the game installation.
        let driverSourceURL = gameDirectory.appendingPathComponent("HoYoKProtect.sys")
        if compatibility.stagesGameDriver {
            switch copyOutcome(from: driverSourceURL, to: system32URL.appendingPathComponent("HoYoKProtect.sys"), fileManager: fileManager) {
            case .copied:
                stagedFileCount += 1
            case .unchanged:
                break
            case .sourceMissing:
                missingAssetNames.append("HoYoKProtect.sys")
            }
        }

        if stageRenderer {
            // 2. DXMT renderer frontend. The prefix keeps the pristine build copy
            // while the managed runtime receives the DXMT files.
            for name in rendererFileNames {
                let assetURL = dxmtURL.appendingPathComponent(name)
                guard fileManager.fileExists(atPath: assetURL.path) else {
                    missingAssetNames.append(name)
                    continue
                }
                let runtimeFileURL = windowsRuntimeLibURL.appendingPathComponent(name)
                let backupURL = URL(fileURLWithPath: runtimeFileURL.path + ".bak")
                if !fileManager.fileExists(atPath: backupURL.path),
                   fileManager.fileExists(atPath: runtimeFileURL.path) {
                    try? fileManager.copyItem(at: runtimeFileURL, to: backupURL)
                }
                if copyOutcome(from: backupURL, to: system32URL.appendingPathComponent(name), fileManager: fileManager) == .copied {
                    stagedFileCount += 1
                }
                if copyOutcome(from: assetURL, to: runtimeFileURL, fileManager: fileManager) == .copied {
                    stagedFileCount += 1
                }
            }

            // 3. winemetal bridge (PE side in the runtime and prefix, unix side in
            // the runtime lib directory).
            let winemetalFiles: [(assetName: String, destination: URL, backupOriginal: Bool)] = [
                ("winemetal.dll", windowsRuntimeLibURL.appendingPathComponent("winemetal.dll"), true),
                ("winemetal.dll", system32URL.appendingPathComponent("winemetal.dll"), false),
                ("winemetal.so", unixRuntimeLibURL.appendingPathComponent("winemetal.so"), true),
            ]
            for file in winemetalFiles {
                let assetURL = dxmtURL.appendingPathComponent(file.assetName)
                guard fileManager.fileExists(atPath: assetURL.path) else {
                    missingAssetNames.append(file.assetName)
                    continue
                }
                if file.backupOriginal {
                    let backupURL = URL(fileURLWithPath: file.destination.path + ".bak")
                    if !fileManager.fileExists(atPath: backupURL.path),
                       fileManager.fileExists(atPath: file.destination.path) {
                        try? fileManager.copyItem(at: file.destination, to: backupURL)
                    }
                }
                if copyOutcome(from: assetURL, to: file.destination, fileManager: fileManager) == .copied {
                    stagedFileCount += 1
                }
            }

            // 4. Prefix-level stubs that the verified runtime layout expects next
            // to the renderer frontend.
            for name in ["nvapi64.dll", "nvngx.dll"] {
                let destinationURL = system32URL.appendingPathComponent(name)
                guard !fileManager.fileExists(atPath: destinationURL.path) else { continue }
                if copyOutcome(from: windowsRuntimeLibURL.appendingPathComponent(name), to: destinationURL, fileManager: fileManager) == .copied {
                    stagedFileCount += 1
                }
            }

            // Opt-in NGX/NVAPI deployment. Use the bundled pair in BOTH locations;
            // stale prefix copies must not win over the selected renderer's assets.
            if enableVendorExtensions {
                let names = ["nvapi64.dll", "nvngx.dll"]
                let required = rendererFileNames + ["winemetal.dll", "winemetal.so"] + names
                let missing = required.filter { !fileManager.fileExists(atPath: dxmtURL.appendingPathComponent($0).path) }
                missingAssetNames.append(contentsOf: missing)
                if missing.isEmpty {
                    vendorExtensionsReady = true
                    for name in names {
                        let source = dxmtURL.appendingPathComponent(name)
                        let runtimeFile = windowsRuntimeLibURL.appendingPathComponent(name)
                        let backup = URL(fileURLWithPath: runtimeFile.path + ".bak")
                        if !fileManager.fileExists(atPath: backup.path), fileManager.fileExists(atPath: runtimeFile.path) {
                            try? fileManager.copyItem(at: runtimeFile, to: backup)
                        }
                        for destination in [runtimeFile, system32URL.appendingPathComponent(name)] {
                            switch copyOutcome(from: source, to: destination, fileManager: fileManager) {
                            case .copied: stagedFileCount += 1
                            case .unchanged: break
                            case .sourceMissing:
                                vendorExtensionsReady = false
                                missingAssetNames.append(name)
                            }
                        }
                    }
                    // Core staging errors must also prevent enabling the extension.
                    vendorExtensionsReady = vendorExtensionsReady && missingAssetNames.allSatisfy { !required.contains($0) }
                }
            }

        }

        // 5. Move conflicting game helpers aside for this session. A previous
        // backup must survive a failed or interrupted launch.
        let suffix = ".miplay-launch-bak"
        let gameRoot = gameDirectory.resolvingSymlinksInPath()
        let stagedRegion = clientRegion ?? (compatibility.stagedGameFilePaths.requiresRegionResolution
            ? GameClientRegion.resolve(gameType, at: gameRoot) : nil)
        for relativePath in compatibility.temporaryGameFilePaths(region: stagedRegion) {
            guard stageGameExecutables || relativePath.hasSuffix(".dll") else { continue }
            let original = gameRoot.appendingPathComponent(relativePath)
            let backup = URL(fileURLWithPath: original.path + suffix)
            var attemptedMove = false
            do {
                let originalStamp = try GameLaunchDLLReplacement.stamp(at: original)
                let backupStamp = try GameLaunchDLLReplacement.stamp(at: backup)
                if let originalStamp {
                    guard backupStamp == nil else { throw POSIXError(.EEXIST) }
                    if let gameFileLease {
                        guard gameFileLease.access == .install, gameFileLease.matches(gameRoot) else { throw POSIXError(.EACCES) }
                    }
                    attemptedMove = true
                    try moveGameFile(from: original, to: backup, expected: originalStamp, gameDirectory: gameRoot,
                                     allowExFATRenameFallback: gameFileLease?.access == .install)
                    stagedGameFiles.append(.init(originalURL: original, backupURL: backup, gameDirectoryURL: gameRoot))
                    stagedFileCount += 1
                } else if backupStamp != nil {
                    guard gameType == .honkaiStarRail else { throw POSIXError(.EEXIST) }
                    stagedGameFiles.append(.init(originalURL: original, backupURL: backup, gameDirectoryURL: gameRoot))
                }
            } catch {
                missingAssetNames.append(relativePath)
                // A rename can commit before the directory flush reports an
                // error. Keep that file in the session's rollback work.
                if attemptedMove, (try? GameLaunchDLLReplacement.stamp(at: original)) == nil,
                   (try? GameLaunchDLLReplacement.stamp(at: backup)) != nil {
                    stagedGameFiles.append(.init(originalURL: original, backupURL: backup, gameDirectoryURL: gameRoot))
                }
            }
        }

        // 6. Steam compatibility stub, staged only for the `.steamStub` route.
        if compatibility.usesSteamStub {
            let protonextrasURL = assetRootURL.appendingPathComponent("protonextras", isDirectory: true)
            let steamFiles: [(assetName: String, destination: URL)] = [
                ("steam64.exe", system32URL.appendingPathComponent("steam.exe")),
                ("steam32.exe", syswow64URL.appendingPathComponent("steam.exe")),
                ("lsteamclient64.dll", system32URL.appendingPathComponent("lsteamclient.dll")),
                ("lsteamclient32.dll", syswow64URL.appendingPathComponent("lsteamclient.dll")),
            ]
            for file in steamFiles {
                let assetURL = protonextrasURL.appendingPathComponent(file.assetName)
                guard fileManager.fileExists(atPath: assetURL.path) else {
                    missingAssetNames.append(file.assetName)
                    continue
                }
                switch copyOutcome(from: assetURL, to: file.destination, fileManager: fileManager) {
                case .copied: stagedFileCount += 1
                case .unchanged: break
                case .sourceMissing: missingAssetNames.append(file.assetName)
                }
            }
        }

        if compatibility.route == .jadeite {
            let destination = jadeiteDirectory(prefixURL: prefixURL)
            try? fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            for name in jadeiteFileNames {
                switch copyOutcome(from: assetRootURL.appendingPathComponent("jadeite/\(name)"), to: destination.appendingPathComponent(name), fileManager: fileManager) {
                case .copied: stagedFileCount += 1
                case .unchanged: break
                case .sourceMissing: missingAssetNames.append(name)
                }
            }
        }

        let uniqueMissingAssetNames = missingAssetNames.reduce(into: [String]()) { result, name in
            if !result.contains(name) { result.append(name) }
        }
        return StagingResult(
            stagedFileCount: stagedFileCount,
            missingAssetNames: uniqueMissingAssetNames,
            stagedGameFiles: stagedGameFiles,
            assetSource: assetSourceIdentifier(for: assetRootURL),
            vendorExtensionsReady: vendorExtensionsReady
        )
    }

    /// Return unfinished work so the session retains its recovery guard.
    @discardableResult
    nonisolated static func restore(
        _ stagedGameFiles: [StagedGameFile],
        fileManager: FileManager = .default
    ) -> [StagedGameFile] {
        var unresolved: [StagedGameFile] = []
        for file in stagedGameFiles {
            do {
                guard let backup = try GameLaunchDLLReplacement.stamp(at: file.backupURL) else {
                    if try GameLaunchDLLReplacement.stamp(at: file.originalURL) == nil { unresolved.append(file) }
                    continue
                }
                try moveGameFile(from: file.backupURL, to: file.originalURL, expected: backup,
                                 gameDirectory: file.gameDirectoryURL)
            } catch {
                unresolved.append(file)
            }
        }
        return unresolved
    }

    /// The same installation lease covers verification, staging and rollback.
    nonisolated static func requiresGameFileWriteLease(gameType: GameType, gameDirectory: URL) -> Bool {
        if profile(for: gameType).requiresGameFileWriteLease { return true }
        let root = gameDirectory.resolvingSymlinksInPath()
        let activePaths = temporaryGameFilePaths(for: gameType)
        if activePaths.contains(where: { relativePath in
            let original = root.appendingPathComponent(relativePath)
            return ["", ".miplay-launch-bak", ".bak"].contains { suffix in
                var info = stat()
                return lstat(original.path + suffix, &info) == 0
            }
        }) { return true }

        // ZZZ previously staged its bundled Vulkan loader. Keep acquiring a
        // write lease for interrupted old sessions, without requiring write
        // access just because the now-untouched original file exists.
        let active = Set(activePaths)
        return gameFileRestorationPaths(for: gameType).contains { relativePath in
            guard !active.contains(relativePath) else { return false }
            let original = root.appendingPathComponent(relativePath)
            if [".miplay-launch-bak", ".yaagl-cx-bak"].contains(where: { suffix in
                var info = stat()
                return lstat(original.path + suffix, &info) == 0
            }) { return true }
            var originalInfo = stat()
            guard lstat(original.path, &originalInfo) != 0, errno == ENOENT else { return false }
            var legacyInfo = stat()
            return lstat(original.path + ".bak", &legacyInfo) == 0
        }
    }

    /// Only consult the old, non-namespaced Vulkan backup if this installation
    /// has neither its original file nor a newer MiPlay backup.
    nonisolated static func pendingGameFileRestorations(gameType: GameType, gameDirectory: URL) -> [StagedGameFile] {
        let root = gameDirectory.resolvingSymlinksInPath()
        return gameFileRestorationPaths(for: gameType).flatMap { relativePath -> [StagedGameFile] in
            let original = root.appendingPathComponent(relativePath)
            func candidate(_ suffix: String) -> StagedGameFile? {
                let backup = URL(fileURLWithPath: original.path + suffix)
                var info = stat()
                guard lstat(backup.path, &info) == 0 else { return nil }
                return StagedGameFile(originalURL: original, backupURL: backup, gameDirectoryURL: root)
            }
            if gameType == .honkaiStarRail {
                var suffixes = [".miplay-launch-bak", ".yaagl-cx-bak"]
                if relativePath.hasSuffix("vulkan-1.dll") { suffixes.append(".bak") }
                return suffixes.compactMap(candidate)
            }
            if let managed = candidate(".miplay-launch-bak") { return [managed] }
            var info = stat()
            guard lstat(original.path, &info) != 0, errno == ENOENT,
                  let legacy = candidate(".bak") else { return [] }
            return [legacy]
        }
    }

    nonisolated static func restoreGameFilesBeforeVerification(gameType: GameType, gameDirectory: URL) throws -> Bool {
        try !restoreGameFilePathsBeforeVerification(gameType: gameType, gameDirectory: gameDirectory).isEmpty
    }

    /// A caller holding the exclusive installation lease can omit these exact
    /// verified files from a subsequent official repair download.
    nonisolated static func restoreGameFilePathsBeforeVerification(gameType: GameType, gameDirectory: URL) throws -> Set<String> {
        if gameType == .zenlessZoneZero { try OptiScalerDeployment.recover(gameDirectory) }
        let pending = pendingGameFileRestorations(gameType: gameType, gameDirectory: gameDirectory)
        guard !pending.isEmpty else { return [] }
        guard Set(pending.map(\.originalURL)).count == pending.count else { throw POSIXError(.EEXIST) }
        let root = gameDirectory.resolvingSymlinksInPath()
        let manifest = root.appendingPathComponent("pkg_version")
        guard let manifestStamp = try GameLaunchDLLReplacement.stamp(at: manifest) else { throw POSIXError(.ENOENT) }
        let entries = try VersionChecker.parsePkgVersion(Data(contentsOf: manifest))
        var verified: [(StagedGameFile, GameLaunchDLLReplacement.Stamp, String)] = []
        for file in pending {
            let legacyVulkan = gameType != .honkaiStarRail && file.backupURL.pathExtension == "bak"
            guard try GameLaunchDLLReplacement.stamp(at: file.originalURL) == nil else {
                throw FileIntegrityVerifier.VerificationError.readFailed(file.originalURL.path)
            }
            // Older launchers used a generic .bak name. A stale, unrelated
            // backup stays in place so integrity verification can offer repair.
            if legacyVulkan {
                var info = stat()
                guard lstat(file.backupURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            }
            guard let stamp = try GameLaunchDLLReplacement.stamp(at: file.backupURL) else { throw POSIXError(.ENOENT) }
            let relativePath = String(file.originalURL.path.dropFirst(root.path.count + 1))
            let matches = entries.filter { $0.remoteName == relativePath }
            guard matches.count == 1, let entry = matches.first, entry.fileSize > 0,
                  stamp.size == UInt64(entry.fileSize) else {
                if legacyVulkan { continue }
                throw FileIntegrityVerifier.VerificationError.readFailed(file.backupURL.path)
            }
            let hasher = try StreamingFileHasher<Insecure.MD5>(path: file.backupURL.path)
            defer { hasher.close() }
            let hash = try hasher.hash(length: stamp.size + 1)
            guard try GameLaunchDLLReplacement.stamp(at: file.backupURL) == stamp else { throw POSIXError(.ESTALE) }
            guard hash.bytes == stamp.size, hash.digest == entry.md5.lowercased() else {
                if legacyVulkan { continue }
                throw FileIntegrityVerifier.VerificationError.readFailed(file.backupURL.path)
            }
            verified.append((file, stamp, relativePath))
        }
        guard try GameLaunchDLLReplacement.stamp(at: manifest) == manifestStamp else { throw POSIXError(.ESTALE) }
        for (file, stamp, _) in verified {
            try moveGameFile(from: file.backupURL, to: file.originalURL, expected: stamp, gameDirectory: root,
                             allowExFATRenameFallback: true)
        }
        return Set(verified.map { $0.2 })
    }

    // MARK: - Launch resolution

    /// The Wine program and following arguments for the staged environment.
    ///
    /// The route is the only per-game decision here: `.steamStub` runs the
    /// staged `steam.exe` stub, `.jadeite` runs Jadeite, `.direct` runs the game
    /// exe. 启动器在调用前检查必需资产；存根缺失时回退直启，由
    /// `missingRequiredLaunchAssets` 报告真正原因。
    nonisolated static func launchInvocation(
        gameType: GameType,
        resolvedProfile: LaunchCompatibilityProfile? = nil,
        executablePath: String,
        prefixURL: URL,
        renderer: GameRenderer = .dxmt,
        useDirectX12: Bool = false,
        fileManager: FileManager = .default
    ) -> LaunchInvocation {
        let compatibility = resolvedProfile ?? profile(for: gameType)
        // YAAGL nap/program-launch-game.ts (780ef1a, 2026-11-19): only
        // ZZZ advertises D3D12. Pass its flag to the game, after any wrapper.
        let graphicsArguments = compatibility
            .directX12Argument(renderer: renderer, requested: useDirectX12)
            .map { [$0] } ?? []

        switch compatibility.route {
        case .steamStub:
            let steamStubURL = prefixURL.appendingPathComponent("drive_c/windows/system32/steam.exe")
            if fileManager.fileExists(atPath: steamStubURL.path) {
                // 7.2.0 的 HoYoKProtect 即使经 Steam 存根也会尝试加载内核驱动。
                // 云端参数保留用于 Steam 环境识别；WineForge 路径的真正兜底是
                // 兼容 mhypbase.dll 或占位 WDFLDR.SYS。ZZZ 的 directLaunchArguments 为空。
                return LaunchInvocation(
                    program: "C:\\windows\\system32\\steam.exe",
                    arguments: [windowsPath(for: executablePath)]
                        + compatibility.directLaunchArguments
                        + graphicsArguments
                )
            }
            // The route requires the stub; a missing one (older prefix) falls
            // back to a direct invocation so the caller reports the real cause.
            return directInvocation(compatibility, executablePath: executablePath,
                                    graphicsArguments: graphicsArguments)
        case .jadeite:
            let launcher = jadeiteDirectory(prefixURL: prefixURL).appendingPathComponent("jadeite.exe")
            return LaunchInvocation(
                program: windowsPath(for: launcher.path),
                arguments: [windowsPath(for: executablePath), "--", "-disable-gpu-skinning"] + graphicsArguments
            )
        case .direct, .unavailable:
            return directInvocation(compatibility, executablePath: executablePath,
                                    graphicsArguments: graphicsArguments)
        }
    }

    nonisolated private static func directInvocation(
        _ compatibility: LaunchCompatibilityProfile,
        executablePath: String,
        graphicsArguments: [String]
    ) -> LaunchInvocation {
        LaunchInvocation(
            program: executablePath,
            arguments: compatibility.directLaunchArguments + graphicsArguments
        )
    }

    /// Whether this game's route currently hands off through the Steam stub.
    nonisolated static func usesSteamCompatibilityStub(for gameType: GameType) -> Bool {
        profile(for: gameType).usesSteamStub
    }

    /// Every supported game can opt in to applying its imported replacement.
    nonisolated static func hasCompatibilityDLLReplacementToggle(for gameType: GameType) -> Bool {
        profile(for: gameType).supportsCompatibilityDLLReplacement
    }

    nonisolated static func usesCompatibilityDLLReplacement(for gameType: GameType, enabled: Bool) -> Bool {
        enabled && profile(for: gameType).supportsCompatibilityDLLReplacement
    }

    nonisolated static let jadeiteFileNames = ["jadeite.exe", "game_payload.dll", "launcher_payload.dll"]

    nonisolated static func jadeiteDirectory(prefixURL: URL) -> URL {
        prefixURL.appendingPathComponent("drive_c/MiPlay/Jadeite", isDirectory: true)
    }

    /// Production launches require the selected compatibility route; never
    /// silently switch to the direct route when one of its bundled components
    /// is missing.
    nonisolated static func missingRequiredLaunchAssets(for gameType: GameType,
                                                        resolvedProfile: LaunchCompatibilityProfile? = nil,
                                                        staging: StagingResult) -> [String] {
        let compatibility = resolvedProfile ?? profile(for: gameType)
        let required = compatibility.route.requiredAssetNames
        let staged = compatibility.stagedGameFilePaths.allPaths
        return staging.missingAssetNames.filter { required.contains($0) || staged.contains($0) }
    }

    nonisolated static func additionalEnvironment(for gameType: GameType,
                                                    resolvedProfile: LaunchCompatibilityProfile? = nil,
                                                    immersiveWindow: Bool = true) -> [String: String] {
        var environment = (resolvedProfile ?? profile(for: gameType)).additionalEnvironment
        environment["MIPLAY_HIDDEN_TITLEBAR"] = immersiveWindow ? "1" : "0"
        return environment
    }

    // MARK: - Private

    nonisolated private static func temporaryGameFilePaths(for gameType: GameType) -> [String] {
        profile(for: gameType).stagedGameFilePaths.allPaths
    }

    /// Active staging paths plus paths left by earlier MiPlay versions that
    /// still need recovery. ZZZ's Vulkan loader is recovery-only now.
    nonisolated private static func gameFileRestorationPaths(for gameType: GameType) -> [String] {
        profile(for: gameType).gameFileRestorationPaths
    }

    nonisolated private static func moveGameFile(from source: URL, to destination: URL,
                                                expected: GameLaunchDLLReplacement.Stamp,
                                                gameDirectory: URL? = nil,
                                                allowExFATRenameFallback: Bool = false) throws {
        let parent = source.deletingLastPathComponent()
        guard destination.deletingLastPathComponent() == parent else { throw POSIXError(.EINVAL) }
        let root = gameDirectory ?? parent
        guard parent.path == root.path || parent.path.hasPrefix(root.path + "/"),
              let canonical = realpath(root.path, nil) else { throw POSIXError(.EINVAL) }
        defer { free(canonical) }
        // Foundation preserves the system /var alias. Canonicalize only the
        // authorized root, then refuse symlinked directories within the game.
        var directory = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let components = parent.path.dropFirst(root.path.count).split(separator: "/")
        for component in components {
            guard component != ".", component != ".." else { throw POSIXError(.EINVAL) }
            let child = openat(directory, String(component), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard child >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            close(directory)
            directory = child
        }
        var ownedParent = stat(), currentParent = stat()
        guard fstat(directory, &ownedParent) == 0, stat(parent.path, &currentParent) == 0,
              ownedParent.st_dev == currentParent.st_dev, ownedParent.st_ino == currentParent.st_ino else {
            throw POSIXError(.ESTALE)
        }
        var value = stat()
        guard fstatat(directory, source.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW) == 0,
              try GameLaunchDLLReplacement.Stamp(value) == expected else { throw POSIXError(.ESTALE) }
        if renameatx_np(directory, source.lastPathComponent, directory, destination.lastPathComponent, UInt32(RENAME_EXCL)) != 0 {
            let renameError = errno
            var volume = statfs()
            guard allowExFATRenameFallback, renameError == ENOTSUP, fstatfs(directory, &volume) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: renameError) ?? .EIO)
            }
            let fileSystem = withUnsafeBytes(of: &volume.f_fstypename) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard fileSystem == "exfat" else { throw POSIXError(.ENOTSUP) }
            // exFAT cannot perform RENAME_EXCL. Callers hold the exclusive
            // installation lease through both staging and restoration, so
            // cooperating game writers cannot create the target between checks.
            guard fstatat(directory, destination.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW) != 0 else {
                throw POSIXError(.EEXIST)
            }
            guard errno == ENOENT,
                  fstatat(directory, source.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW) == 0,
                  try GameLaunchDLLReplacement.Stamp(value) == expected,
                  stat(parent.path, &currentParent) == 0,
                  ownedParent.st_dev == currentParent.st_dev, ownedParent.st_ino == currentParent.st_ino else {
                throw POSIXError(.ESTALE)
            }
            guard renameat(directory, source.lastPathComponent, directory, destination.lastPathComponent) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        guard fsync(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    nonisolated static func windowsPath(for unixPath: String) -> String {
        "Z:" + unixPath.replacingOccurrences(of: "/", with: "\\")
    }

    /// 一次 staging 拷贝的结果。区分"源缺失"与"目标已是最新"，调用方才能既
    /// 正确统计缺失资产、又跳过没有变化的重复拷贝。
    ///
    /// `nonisolated`：本类型只在 `nonisolated` 的 static 辅助函数里使用，
    /// 必须连同 `Equatable` 一致性一起脱离 MainActor 隔离，否则 Swift 6 语言模式下
    /// 会报 "main actor-isolated conformance ... cannot be used in nonisolated context"。
    nonisolated private enum CopyOutcome: Equatable {
        case copied
        case unchanged
        case sourceMissing
    }

    /// 覆盖拷贝，但目标与源内容一致（大小 + 修改时间相同，`copyItem` 会保留
    /// 源修改时间）时跳过。DXMT/存根资产在每次启动都会被 staging 一次，跳过
    /// 未变化的拷贝可省下整段磁盘写入。
    nonisolated private static func copyOutcome(from sourceURL: URL, to destinationURL: URL, fileManager: FileManager) -> CopyOutcome {
        guard fileManager.fileExists(atPath: sourceURL.path) else { return .sourceMissing }
        if isSameFileIdentity(sourceURL, destinationURL, fileManager: fileManager) { return .unchanged }
        try? fileManager.removeItem(at: destinationURL)
        do {
            try fileManager.copyItem(at: sourceURL, to: destinationURL)
            return .copied
        } catch {
            return .sourceMissing
        }
    }

    /// 源与目标的（大小 + 修改时间）一致即视为同一版本文件。
    nonisolated static func isSameFileIdentity(_ firstURL: URL, _ secondURL: URL, fileManager: FileManager) -> Bool {
        guard let first = try? fileManager.attributesOfItem(atPath: firstURL.path),
              let second = try? fileManager.attributesOfItem(atPath: secondURL.path),
              let firstSize = first[.size] as? UInt64,
              let secondSize = second[.size] as? UInt64,
              let firstDate = first[.modificationDate] as? Date,
              let secondDate = second[.modificationDate] as? Date else { return false }
        return firstSize == secondSize && abs(firstDate.timeIntervalSince(secondDate)) < 1
    }
}
