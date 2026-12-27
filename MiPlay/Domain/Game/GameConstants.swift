//
//  GameConstants.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import Foundation

// Source: Architecture Design → Domain Model → Game
// Source: Product Definition → Feature List → Must: 游戏发现与添加

/// Developer-declared support for official game content operations.
/// Absence of an implementation must never be inferred from another game.
nonisolated public struct GameContentCapabilities: Sendable, Equatable {
    public let sophonInstall: Bool
    public let sophonUpdate: Bool
    public let sophonPredownload: Bool

    public init(sophonInstall: Bool, sophonUpdate: Bool, sophonPredownload: Bool) {
        self.sophonInstall = sophonInstall
        self.sophonUpdate = sophonUpdate
        self.sophonPredownload = sophonPredownload
    }
}

extension GameClientRegion {
    nonisolated func hoyoPlayBranchesURL(gameID: String? = nil, bilibiliLauncherID: String? = nil) -> URL? {
        let host: String
        let launcherID: String
        let language: String
        switch self {
        case .cn:
            (host, launcherID, language) = ("hyp-api.mihoyo.com", "jGHBHlcOq1", "zh-cn")
        case .global:
            (host, launcherID, language) = ("sg-hyp-api.hoyoverse.com", "VYTpXlbWo8", "en-us")
        case .channel:
            guard let bilibiliLauncherID, gameID != nil else { return nil }
            (host, launcherID, language) = ("hyp-api.mihoyo.com", bilibiliLauncherID, "zh-cn")
        case .unknown:
            return nil
        }
        var result = URLComponents()
        result.scheme = "https"
        result.host = host
        result.path = "/hyp/hyp-connect/api/getGameBranches"
        var query = [URLQueryItem(name: "launcher_id", value: launcherID), URLQueryItem(name: "language", value: language)]
        if let gameID { query.append(URLQueryItem(name: "game_ids[]", value: gameID)) }
        result.queryItems = query
        return result.url
    }
}

/// Static facts for one explicitly supported game. Runtime and launch
/// compatibility remain separate per-game policies, not inferred from this
/// catalog. Adding an entry does not enable unsupported game protocols.
nonisolated public struct BuiltInGameDefinition: Sendable {
    public let displayName: String
    public let englishName: String
    public let settingsSidebarTitle: String
    public let mainlandGameID: String
    public let mainlandBiz: String
    /// A launcher ID is declared once the international client is supported.
    public let globalGameID: String?
    public let globalBiz: String?
    /// Whether ambiguous local metadata requires explicit mainland confirmation.
    public let requiresMainlandIdentityConfirmation: Bool
    /// Each game must explicitly opt in to each content operation.
    public let contentCapabilities: GameContentCapabilities
    public let officialDownloadURL: URL?
    public let mainlandExecutableName: String
    public let executableNames: [String]
    public let executableRelativePaths: [String]
    public let screenshotDirectoryName: String
    public let versionFileRelativePath: String
    public let minimumDiskSpaceRequired: UInt64
}

/// Stable persisted identifiers for the games supported by this build.
public enum GameType: String, Codable, CaseIterable, Sendable {
    case genshinImpact = "GenshinImpact"
    case honkaiStarRail = "HonkaiStarRail"
    case zenlessZoneZero = "ZenlessZoneZero"
    case petitPlanet = "PetitPlanet"

    /// A new built-in game must declare its own facts in this exhaustive
    /// switch; this is not a user-extensible game registry.
    nonisolated public var definition: BuiltInGameDefinition {
        switch self {
        case .genshinImpact:
            return BuiltInGameDefinition(
                displayName: "原神", englishName: "Genshin Impact", settingsSidebarTitle: "原神",
                mainlandGameID: "1Z8W5NHUQb", mainlandBiz: "hk4e_cn", globalGameID: "gopR6Cufr3", globalBiz: "hk4e_global",
                requiresMainlandIdentityConfirmation: false,
                contentCapabilities: .init(sophonInstall: true, sophonUpdate: true, sophonPredownload: true),
                officialDownloadURL: URL(string: "https://sg-hk4e-api.hoyoverse.com/common/download"),
                mainlandExecutableName: "YuanShen.exe",
                executableNames: ["GenshinImpact.exe", "YuanShen.exe"],
                executableRelativePaths: ["Genshin Impact Game/GenshinImpact.exe", "Genshin Impact Game/YuanShen.exe", "YuanShen.exe", "GenshinImpact.exe"],
                screenshotDirectoryName: "ScreenShot",
                versionFileRelativePath: "config.ini", minimumDiskSpaceRequired: 150 * 1024 * 1024 * 1024
            )
        case .honkaiStarRail:
            return BuiltInGameDefinition(
                displayName: "崩坏：星穹铁道", englishName: "Honkai: Star Rail", settingsSidebarTitle: "星穹铁道",
                mainlandGameID: "64kMb5iAWu", mainlandBiz: "hkrpg_cn", globalGameID: "4ziysqXOQ8", globalBiz: "hkrpg_global",
                requiresMainlandIdentityConfirmation: true,
                contentCapabilities: .init(sophonInstall: true, sophonUpdate: true, sophonPredownload: true),
                officialDownloadURL: URL(string: "https://sg-hkrpg-api.hoyoverse.com/common/download"),
                mainlandExecutableName: "StarRail.exe",
                executableNames: ["StarRail.exe"], executableRelativePaths: ["StarRail.exe"],
                screenshotDirectoryName: "ScreenShot",
                versionFileRelativePath: "config.ini", minimumDiskSpaceRequired: 100 * 1024 * 1024 * 1024
            )
        case .zenlessZoneZero:
            return BuiltInGameDefinition(
                displayName: "绝区零", englishName: "Zenless Zone Zero", settingsSidebarTitle: "绝区零",
                mainlandGameID: "x6znKlJ0xK", mainlandBiz: "nap_cn", globalGameID: "U5hbdsT9W7", globalBiz: "nap_global",
                requiresMainlandIdentityConfirmation: false,
                contentCapabilities: .init(sophonInstall: true, sophonUpdate: true, sophonPredownload: true),
                officialDownloadURL: URL(string: "https://sg-nap-api.hoyoverse.com/common/download"),
                mainlandExecutableName: "ZenlessZoneZero.exe",
                executableNames: ["ZenlessZoneZero.exe"],
                executableRelativePaths: ["ZenlessZoneZero Game/ZenlessZoneZero.exe", "ZenlessZoneZero.exe"],
                screenshotDirectoryName: "ScreenShot",
                versionFileRelativePath: "config.ini", minimumDiskSpaceRequired: 120 * 1024 * 1024 * 1024
            )
        case .petitPlanet:
            return BuiltInGameDefinition(
                displayName: "星布谷地", englishName: "Petit Planet", settingsSidebarTitle: "星布谷地",
                mainlandGameID: "ERYDdvf0w8", mainlandBiz: "hyg_cn", globalGameID: nil, globalBiz: "hyg_global",
                requiresMainlandIdentityConfirmation: true,
                contentCapabilities: .init(sophonInstall: true, sophonUpdate: false, sophonPredownload: false),
                officialDownloadURL: nil,
                mainlandExecutableName: "PetitPlanet.exe",
                executableNames: ["PetitPlanet.exe"],
                executableRelativePaths: ["PetitPlanet Game/PetitPlanet.exe", "Petit Planet Game/PetitPlanet.exe", "PetitPlanet.exe"],
                screenshotDirectoryName: "PhotoAlbum",
                versionFileRelativePath: "config.ini", minimumDiskSpaceRequired: 0
            )
        }
    }

    nonisolated public var displayName: String { L10n.text(definition.displayName) }
    nonisolated public var englishName: String { definition.englishName }

    private nonisolated var bilibiliChannel: (launcherID: String, gameID: String, sdkPath: String)? {
        switch self {
        case .genshinImpact: return ("umfgRO5gh5", "T2S0Gz4Dr2", "YuanShen_Data/Plugins/PCGameSDK.dll")
        case .honkaiStarRail: return ("6P5gHMNyK3", "EdtUqXfCHh", "StarRail_Data/Plugins/x86_64/PCGameSDK.dll")
        case .zenlessZoneZero: return ("xV0f4r1GT0", "HXAFlmYa17", "ZenlessZoneZero_Data/Plugins/x86_64/PCGameSDK.dll")
        case .petitPlanet: return nil
        }
    }

    nonisolated var bilibiliLauncherID: String? { bilibiliChannel?.launcherID }
    nonisolated var bilibiliSDKRelativePath: String? { bilibiliChannel?.sdkPath }

    nonisolated func officialGameID(for region: GameClientRegion) -> String? {
        switch region {
        case .cn: return definition.mainlandGameID
        case .global: return definition.globalGameID
        case .channel: return bilibiliChannel?.gameID
        case .unknown: return nil
        }
    }

    nonisolated func hoyoPlayBranchesURL(for region: GameClientRegion) -> URL? {
        guard let gameID = officialGameID(for: region) else { return nil }
        return region.hoyoPlayBranchesURL(gameID: gameID, bilibiliLauncherID: bilibiliLauncherID)
    }

    nonisolated func contentCapabilities(for region: GameClientRegion) -> GameContentCapabilities {
        switch region {
        case .cn, .unknown:
            return definition.contentCapabilities
        case .global where definition.globalGameID != nil:
            return definition.contentCapabilities
        case .channel:
            return .init(sophonInstall: bilibiliLauncherID != nil, sophonUpdate: false, sophonPredownload: false)
        case .global:
            return .init(sophonInstall: false, sophonUpdate: false, sophonPredownload: false)
        }
    }

    nonisolated func canConvertClient(to region: GameClientRegion) -> Bool {
        region != .unknown && contentCapabilities(for: region).sophonInstall
    }

    /// 官方下载页面 URL
    public var officialDownloadURL: URL? { definition.officialDownloadURL }

    /// 游戏可执行文件名称（在安装目录中）。支持国际服/国服双命名。
    nonisolated public var executableNames: [String] { definition.executableNames }

    nonisolated func executableName(for region: GameClientRegion) -> String {
        if self == .genshinImpact, region == .global { return "GenshinImpact.exe" }
        return definition.mainlandExecutableName
    }

    /// 游戏在安装目录中的可识别子路径（多个候选项）。Genshin 国际服在子目录中。
    nonisolated public var executableRelativePaths: [String] { definition.executableRelativePaths }

    /// 游戏版本文件相对路径
    nonisolated public var versionFileRelativePath: String { definition.versionFileRelativePath }

    /// 在指定安装目录中查找第一个存在的可执行文件路径。
    /// 支持用户选择直接游戏目录或包含游戏子目录的安装根目录。
    /// - Parameter installPath: 游戏安装目录
    /// - Returns: 找到的第一个可执行文件完整路径，均不存在则返回 nil
    nonisolated internal func firstExistingExecutable(at installPath: String, named name: String? = nil) -> String? {
        let baseURL = URL(fileURLWithPath: installPath)
        let expectedNames = Set((name.map { [$0] } ?? executableNames).map { $0.lowercased() })
        for relativePath in executableRelativePaths {
            let candidate = baseURL.appendingPathComponent(relativePath)
            guard expectedNames.contains(candidate.lastPathComponent.lowercased()) else { continue }
            let fullPath = candidate.path
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                return fullPath
            }
        }
        guard FileManager.default.fileExists(atPath: baseURL.path) else { return nil }
        guard let enumerator = FileManager.default.enumerator(
            at: baseURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }
        let baseDepth = baseURL.pathComponents.count
        for case let candidate as URL in enumerator {
            let depth = candidate.pathComponents.count - baseDepth
            if depth > 3 {
                enumerator.skipDescendants()
                continue
            }
            let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true,
               candidate.pathExtension.caseInsensitiveCompare("exe") == .orderedSame,
               expectedNames.contains(candidate.lastPathComponent.lowercased()) {
                return candidate.path
            }
        }
        return nil
    }

    /// Normalizes either a selected executable or an installation root to the
    /// directory that directly contains the game executable.
    nonisolated internal func resolvedInstallationDirectory(at url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return nil
        }
        let baseURL = isDirectory.boolValue ? url : url.deletingLastPathComponent()
        guard let executablePath = firstExistingExecutable(at: baseURL.path) else {
            return nil
        }
        return URL(fileURLWithPath: executablePath, isDirectory: false)
            .deletingLastPathComponent()
            .standardizedFileURL
    }

    /// 最小磁盘空间要求（字节）- 估算值
    nonisolated public var minimumDiskSpaceRequired: UInt64 { definition.minimumDiskSpaceRequired }

    /// Launching an already-installed game does not require the free space
    /// needed to download or patch the game itself. This smaller guard covers
    /// Wine prefix growth, shader caches, logs and normal launcher writes.
    nonisolated public var launchDiskSpaceRequired: UInt64 {
        4 * 1024 * 1024 * 1024
    }
}

/// 游戏业务状态。遵循 Product/UX 定义的状态转换图。
public enum GameBusinessState: String, Codable, Sendable, CaseIterable {
    case notInstalled = "NotInstalled"
    case installed = "Installed"
    case updateAvailable = "UpdateAvailable"
    case gameUpdating = "GameUpdating"
    case launching = "Launching"
    case running = "Running"
    case launchFailed = "LaunchFailed"

    public var isUserActionable: Bool {
        switch self {
        case .notInstalled, .installed, .updateAvailable, .launchFailed:
            return true
        case .gameUpdating, .launching, .running:
            return false
        }
    }

    public var isTransitionState: Bool {
        switch self {
        case .gameUpdating, .launching:
            return true
        default:
            return false
        }
    }
}

/// 兼容方案状态
public enum SolutionApplicationState: String, Codable, Sendable {
    case applying = "Applying"
    case applied = "Applied"
    case failed = "Failed"
    case rolledBack = "RolledBack"
}

/// 兼容方案风险等级
public enum SolutionRiskLevel: String, Codable, Sendable, CaseIterable {
    case low = "Low"
    case medium = "Medium"
    case high = "High"

    public var displayName: String {
        switch self {
        case .low: return L10n.text("低风险")
        case .medium: return L10n.text("中风险")
        case .high: return L10n.text("高风险")
        }
    }
}

/// 性能选项类型
public enum PerformanceOptionType: String, Codable, Sendable, CaseIterable {
    case metalHUD = "MetalHUD"
    case metalFXUpscale = "MetalFXUpscale"

    public var displayName: String {
        switch self {
        case .metalHUD: return "Metal HUD"
        case .metalFXUpscale: return L10n.text("MetalFX 空间缩放")
        }
    }

    public var description: String {
        switch self {
        case .metalHUD: return L10n.text("在画面上显示帧率（纯 FPS、最小缩放）")
        case .metalFXUpscale: return L10n.text("以较低分辨率渲染并由 MetalFX 放大")
        }
    }
}
