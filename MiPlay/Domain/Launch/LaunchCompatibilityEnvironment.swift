//
//  LaunchCompatibilityEnvironment.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/10/5.
//

import CryptoKit
import Darwin
import Foundation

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
/// 3. The game-bundled Vulkan runtime loader must be moved aside while the
///    DXMT renderer is active, and restored after the process exits.
/// 4. Genshin Impact and ZZZ use a staged Steam compatibility stub; Star Rail
///    uses Jadeite with its two payloads in the same directory.
///
/// Every step is idempotent and best-effort; missing runtime assets are
/// reported to the caller instead of blocking the launch.
enum LaunchCompatibilityEnvironment {
    /// Launch behavior is deliberately selected for each supported game.
    /// A new GameType must choose its route and preparation explicitly.
    nonisolated enum LaunchRoute: Sendable, Equatable {
        case steamStub
        case jadeite
    }

    nonisolated struct GameLaunchProfile: Sendable, Equatable {
        let route: LaunchRoute
        let stagesGameDriver: Bool
        let cleansWebviewRegistry: Bool
        let requiresVendorExtensions: Bool
        let usesStarRailVendorRegistry: Bool
        let supportsNativeDualSenseHaptics: Bool
        let requiresDInputCompatibility: Bool
        let directX12LaunchArgument: String?

        func directX12Argument(renderer: GameRenderer, requested: Bool) -> String? {
            guard requested, renderer == .gptk else { return nil }
            return directX12LaunchArgument
        }
    }

    nonisolated static func profile(for gameType: GameType) -> GameLaunchProfile {
        switch gameType {
        case .genshinImpact:
            return .init(route: .steamStub, stagesGameDriver: true, cleansWebviewRegistry: false,
                         requiresVendorExtensions: false, usesStarRailVendorRegistry: false,
                         supportsNativeDualSenseHaptics: true, requiresDInputCompatibility: false,
                         directX12LaunchArgument: nil)
        case .honkaiStarRail:
            // Keep Sony's native Bluetooth input while Star Rail's DirectInput
            // compatibility with the USB haptics bridge needs further sampling.
            return .init(route: .jadeite, stagesGameDriver: false, cleansWebviewRegistry: true,
                         requiresVendorExtensions: true, usesStarRailVendorRegistry: true,
                         supportsNativeDualSenseHaptics: false, requiresDInputCompatibility: true,
                         directX12LaunchArgument: nil)
        case .zenlessZoneZero:
            return .init(route: .steamStub, stagesGameDriver: true, cleansWebviewRegistry: true,
                         requiresVendorExtensions: false, usesStarRailVendorRegistry: false,
                         supportsNativeDualSenseHaptics: true, requiresDInputCompatibility: false,
                         directX12LaunchArgument: "-use-d3d12")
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
        gameDirectory: URL,
        prefixURL: URL,
        runtimeRootURL: URL,
        assetRootURL: URL = resolvedAssetSourceRootURL(),
        enableVendorExtensions: Bool = false,
        stageRenderer: Bool = true,
        gameFileLease: GameInstallationLease? = nil,
        fileManager: FileManager = .default
    ) -> StagingResult {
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
        if profile(for: gameType).stagesGameDriver {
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
        for relativePath in temporaryGameFilePaths(for: gameType) {
            let original = gameRoot.appendingPathComponent(relativePath)
            let backup = URL(fileURLWithPath: original.path + suffix)
            var attemptedMove = false
            do {
                let originalStamp = try LaunchFileStamp.read(at: original)
                let backupStamp = try LaunchFileStamp.read(at: backup)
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
                if attemptedMove, (try? LaunchFileStamp.read(at: original)) == nil,
                   (try? LaunchFileStamp.read(at: backup)) != nil {
                    stagedGameFiles.append(.init(originalURL: original, backupURL: backup, gameDirectoryURL: gameRoot))
                }
            }
        }

        // 6. Shared Steam compatibility stub for Genshin Impact and ZZZ.
        if usesSteamCompatibilityStub(for: gameType) {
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

        if profile(for: gameType).route == .jadeite {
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
                guard let backup = try LaunchFileStamp.read(at: file.backupURL) else {
                    if try LaunchFileStamp.read(at: file.originalURL) == nil { unresolved.append(file) }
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
        if gameType == .honkaiStarRail { return true }
        let root = gameDirectory.resolvingSymlinksInPath()
        return temporaryGameFilePaths(for: gameType).contains {
            let original = root.appendingPathComponent($0)
            return ["", ".miplay-launch-bak", ".bak"].contains { suffix in
                var info = stat()
                return lstat(original.path + suffix, &info) == 0
            }
        }
    }

    /// Only consult the old, non-namespaced Vulkan backup if this installation
    /// has neither its original file nor a newer MiPlay backup.
    nonisolated static func pendingGameFileRestorations(gameType: GameType, gameDirectory: URL) -> [StagedGameFile] {
        let root = gameDirectory.resolvingSymlinksInPath()
        return temporaryGameFilePaths(for: gameType).flatMap { relativePath -> [StagedGameFile] in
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
        let pending = pendingGameFileRestorations(gameType: gameType, gameDirectory: gameDirectory)
        guard !pending.isEmpty else { return [] }
        guard Set(pending.map(\.originalURL)).count == pending.count else { throw POSIXError(.EEXIST) }
        let root = gameDirectory.resolvingSymlinksInPath()
        let manifest = root.appendingPathComponent("pkg_version")
        guard let manifestStamp = try LaunchFileStamp.read(at: manifest) else { throw POSIXError(.ENOENT) }
        let entries = try VersionChecker.parsePkgVersion(Data(contentsOf: manifest))
        var verified: [(StagedGameFile, LaunchFileStamp, String)] = []
        for file in pending {
            let legacyVulkan = gameType != .honkaiStarRail && file.backupURL.pathExtension == "bak"
            guard try LaunchFileStamp.read(at: file.originalURL) == nil else {
                throw FileIntegrityVerifier.VerificationError.readFailed(file.originalURL.path)
            }
            // Older launchers used a generic .bak name. A stale, unrelated
            // backup stays in place so integrity verification can offer repair.
            if legacyVulkan {
                var info = stat()
                guard lstat(file.backupURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            }
            guard let stamp = try LaunchFileStamp.read(at: file.backupURL) else { throw POSIXError(.ENOENT) }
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
            guard try LaunchFileStamp.read(at: file.backupURL) == stamp else { throw POSIXError(.ESTALE) }
            guard hash.bytes == stamp.size, hash.digest == entry.md5.lowercased() else {
                if legacyVulkan { continue }
                throw FileIntegrityVerifier.VerificationError.readFailed(file.backupURL.path)
            }
            verified.append((file, stamp, relativePath))
        }
        guard try LaunchFileStamp.read(at: manifest) == manifestStamp else { throw POSIXError(.ESTALE) }
        for (file, stamp, _) in verified {
            try moveGameFile(from: file.backupURL, to: file.originalURL, expected: stamp, gameDirectory: root,
                             allowExFATRenameFallback: true)
        }
        return Set(verified.map { $0.2 })
    }

    // MARK: - Launch resolution

    /// The Wine program and following arguments for the staged environment.
    ///
    /// 原神与绝区零共用 YAAGL 推荐的 Steam 存根入口；崩铁使用 Jadeite。
    /// 启动器在调用前检查必需资产。下方直启分支只保留给诊断与旧路径测试。
    nonisolated static func launchInvocation(
        gameType: GameType,
        executablePath: String,
        prefixURL: URL,
        renderer: GameRenderer = .dxmt,
        useDirectX12: Bool = false,
        fileManager: FileManager = .default
    ) -> LaunchInvocation {
        // YAAGL nap/program-launch-game.ts (780ef1a, 2026-11-19): only
        // ZZZ advertises D3D12. Pass its flag to the game, after any wrapper.
        let graphicsArguments = profile(for: gameType)
            .directX12Argument(renderer: renderer, requested: useDirectX12)
            .map { [$0] } ?? []
        let steamStubURL = prefixURL.appendingPathComponent("drive_c/windows/system32/steam.exe")
        if usesSteamCompatibilityStub(for: gameType),
           fileManager.fileExists(atPath: steamStubURL.path) {
            return LaunchInvocation(
                program: "C:\\windows\\system32\\steam.exe",
                arguments: [windowsPath(for: executablePath)] + graphicsArguments
            )
        }
        if profile(for: gameType).route == .jadeite {
            let launcher = jadeiteDirectory(prefixURL: prefixURL).appendingPathComponent("jadeite.exe")
            return LaunchInvocation(
                program: windowsPath(for: launcher.path),
                arguments: [windowsPath(for: executablePath), "--", "-disable-gpu-skinning"] + graphicsArguments
            )
        }
        return LaunchInvocation(
            program: executablePath,
            arguments: cloudLaunchArguments(for: gameType) + graphicsArguments
        )
    }

    /// 选择原神是否经 Steam 兼容存根启动。
    /// `true`（当前）：存根路径，7.1.0 国服实测可启动；强制退出菜单多一个 "wine" 条目。
    /// `false`：直启 + 云平台参数；当前版本会被 HoYoKProtect 内核驱动加载失败挡住。
    /// 存根资产（`protonextras/`）只在 `true` 时 staging。
    nonisolated static let usesSteamCompatibilityStub = true

    nonisolated static func usesSteamCompatibilityStub(for gameType: GameType) -> Bool {
        usesSteamCompatibilityStub && profile(for: gameType).route == .steamStub
    }

    nonisolated static let jadeiteFileNames = ["jadeite.exe", "game_payload.dll", "launcher_payload.dll"]

    nonisolated static func jadeiteDirectory(prefixURL: URL) -> URL {
        prefixURL.appendingPathComponent("drive_c/MiPlay/Jadeite", isDirectory: true)
    }

    /// Production launches require the selected compatibility route; never silently
    /// switch to the direct route when one of its bundled components is missing.
    nonisolated static func missingRequiredLaunchAssets(for gameType: GameType, staging: StagingResult) -> [String] {
        let required: [String]
        switch profile(for: gameType).route {
        case .jadeite: required = jadeiteFileNames
        case .steamStub: required = ["steam64.exe", "steam32.exe", "lsteamclient64.dll", "lsteamclient32.dll"]
        }
        return staging.missingAssetNames.filter { required.contains($0) || temporaryGameFilePaths(for: gameType).contains($0) }
    }

    /// 直启需要的附加参数（目前只有原神使用；对照 YAAGL 的 `config.bat`）。
    nonisolated private static func cloudLaunchArguments(for gameType: GameType) -> [String] {
        switch gameType {
        case .genshinImpact: return ["-platform_type", "CLOUD_THIRD_PARTY_PC", "-is_cloud", "1"]
        case .honkaiStarRail, .zenlessZoneZero: return []
        }
    }

    /// Environment facts that belong to the launch compatibility boundary
    /// rather than to a user option.
    nonisolated static func additionalEnvironment(for gameType: GameType) -> [String: String] {
        let videoDecodeRank = "atdec:MAX,avdec_h264:MAX"
        switch gameType {
        case .genshinImpact:
            return [
                "WINEESYNC": "1",
                "WINEMSYNC": "0",
                "WINE_ENABLE_TIMEOUT_FIX": "1",
                "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
            ]
        case .zenlessZoneZero:
            return [
                "WINEMSYNC": "1",
                "WINEESYNC": "0",
                "WINE_ENABLE_TIMEOUT_FIX": "1",
                "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
            ]
        case .honkaiStarRail:
            return ["WINEMSYNC": "1", "WINEESYNC": "0", "WINE_ENABLE_TIMEOUT_FIX": "0", "GST_PLUGIN_FEATURE_RANK": videoDecodeRank,
                    "DXMT_CONFIG": "d3d11.preferredMaxFrameRate=60;dxgi.customVendorId=10de;dxgi.customDeviceId=2684;"]
        }
    }

    // MARK: - Private

    nonisolated private static func temporaryGameFilePaths(for gameType: GameType) -> [String] {
        bundledVulkanRelativePath(for: gameType).map { [$0] } ?? []
    }

    nonisolated private static func moveGameFile(from source: URL, to destination: URL,
                                                expected: LaunchFileStamp,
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
              try LaunchFileStamp(value) == expected else { throw POSIXError(.ESTALE) }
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
                  try LaunchFileStamp(value) == expected,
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

    nonisolated private static func bundledVulkanRelativePath(for gameType: GameType) -> String? {
        switch gameType {
        case .genshinImpact: return "YuanShen_Data/Plugins/vulkan-1.dll"
        case .honkaiStarRail: return "StarRail_Data/Plugins/x86_64/vulkan-1.dll"
        case .zenlessZoneZero: return "ZenlessZoneZero_Data/Plugins/x86_64/vulkan-1.dll"
        }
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
