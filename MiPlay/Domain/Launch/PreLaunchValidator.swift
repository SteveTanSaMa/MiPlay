//
//  PreLaunchValidator.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import Darwin
import Foundation

nonisolated struct GameLaunchTarget: Equatable, Sendable {
    let executablePath: String
    let region: GameClientRegion
}

// Source: Architecture Design → Service Contract → PreLaunchValidator
// Source: UX Design → UX Principle 1 → 启动就绪前置校验

/// 启动前校验器。在启动请求执行前，全面检查所有前置条件是否满足。
public actor PreLaunchValidator {
    public enum ValidationError: Error, LocalizedError, Sendable {
        case gameFileMissing(gameName: String, path: String)
        case executableNotFound(gameName: String, path: String)
        case wineNotReady(gameName: String)
        case unsupportedWineRuntime(gameName: String, detail: String)
        case diskSpaceInsufficient(gameName: String, needed: UInt64, available: UInt64)
        case systemVersionIncompatible(required: String, current: String)
        case invalidFileState(gameName: String, detail: String, detectedDamage: Bool = false)
        case pendingGameUpdate(gameName: String, detail: String)
        case permissionDenied(gameName: String, detail: String)
        case integrityUnsupported(gameName: String, detail: String)
        case preparationFailed(String)

        nonisolated var recoveryKind: LaunchRecoveryKind {
            switch self {
            case .gameFileMissing, .executableNotFound, .invalidFileState, .integrityUnsupported: return .gameFiles
            case .wineNotReady, .unsupportedWineRuntime: return .wineEnvironment
            case .diskSpaceInsufficient: return .diskSpace
            case .systemVersionIncompatible: return .systemCompatibility
            case .pendingGameUpdate: return .pendingUpdate
            case .permissionDenied: return .directoryAuthorization
            case .preparationFailed: return .process
            }
        }

        nonisolated var confirmsFileDamage: Bool {
            switch self {
            case .gameFileMissing, .executableNotFound: return true
            case .invalidFileState(_, _, let detectedDamage): return detectedDamage
            default: return false
            }
        }

        public var errorDescription: String? {
            switch self {
            case .gameFileMissing(let name, let path):
                return L10n.text("%@ 文件缺失: %@", String(describing: name), String(describing: path))
            case .executableNotFound(let name, let path):
                return L10n.text("%@ 可执行文件未找到: %@", String(describing: name), String(describing: path))
            case .wineNotReady(let name):
                return L10n.text("Wine 未就绪，无法启动 %@", String(describing: name))
            case .diskSpaceInsufficient(let name, let needed, let available):
                let neededStr = ByteCountFormatter.string(fromByteCount: Int64(needed), countStyle: .file)
                let availableStr = ByteCountFormatter.string(fromByteCount: Int64(available), countStyle: .file)
                return L10n.text("磁盘空间不足: %@需要 %@，可用 %@", String(describing: name), String(describing: neededStr), String(describing: availableStr))
            case .systemVersionIncompatible(let required, let current):
                return L10n.text("系统版本不兼容: 需要 %@, 当前为 %@", String(describing: required), String(describing: current))
            case .invalidFileState(let name, let detail, _), .pendingGameUpdate(let name, let detail),
                 .unsupportedWineRuntime(let name, let detail):
                return L10n.text("%@ 文件状态异常: %@", String(describing: name), String(describing: detail))
            case .permissionDenied(let name, let detail):
                return L10n.text("%@ 权限未确认: %@", String(describing: name), String(describing: detail))
            case .integrityUnsupported(let name, let detail):
                return L10n.text("%@ 无法确认完整性: %@", String(describing: name), String(describing: detail))
            case .preparationFailed(let detail):
                return detail
            }
        }
    }

    /// 校验结果
    public enum ValidationResult: Sendable {
        case passed(warnings: [ValidationError] = [])
        case failed(errors: [ValidationError])

        public var isPassed: Bool {
            if case .passed = self { return true }
            return false
        }

        public var errors: [ValidationError] {
            if case .failed(let errs) = self { return errs }
            return []
        }

        /// Non-blocking facts that the caller should surface without treating
        /// the validation as a positive integrity assertion.
        public var warnings: [ValidationError] {
            if case .passed(let warnings) = self { return warnings }
            return []
        }
    }

    private let fileSystemRepository: GameFileSystemRepository
    private let systemDetector: SystemEnvironmentDetector
    private let wineRuntimeProvider: WineRuntimeProvider
    private let wineVersionManager: WineVersionManager
    private let integrityVerifier: FileIntegrityVerifier?
    private let gameRegistry: GameRegistry?
    private let logWriter: LogWriter?

    public init(
        fileSystemRepository: GameFileSystemRepository,
        systemDetector: SystemEnvironmentDetector,
        wineRuntimeProvider: WineRuntimeProvider,
        wineVersionManager: WineVersionManager,
        integrityVerifier: FileIntegrityVerifier? = nil,
        gameRegistry: GameRegistry? = nil,
        logWriter: LogWriter? = nil
    ) {
        self.fileSystemRepository = fileSystemRepository
        self.systemDetector = systemDetector
        self.wineRuntimeProvider = wineRuntimeProvider
        self.wineVersionManager = wineVersionManager
        self.integrityVerifier = integrityVerifier
        self.gameRegistry = gameRegistry
        self.logWriter = logWriter
    }

    // MARK: - Validation

    /// 执行启动前校验
    /// - Parameter game: 要启动的游戏
    /// - Returns: 校验结果
    public func validate(game: Game) async -> ValidationResult {
        await validateForLaunch(game: game).result
    }

    internal func validateForLaunch(game: Game, progress: (@Sendable (Double?) async -> Void)? = nil,
                                   graphicsSettings: GraphicsLaunchSettings? = nil) async
        -> (result: ValidationResult, lease: GameInstallationLease?, replacement: GameLaunchDLLReplacement.Prepared?, target: GameLaunchTarget?) {
        var errors: [ValidationError] = []
        let displayName = game.type.displayName
        let operationID = UUID()
        await logWriter?.record(.init(
            level: .info,
            module: "PreLaunchValidator",
            eventName: "launch.preflight",
            operationID: operationID,
            gameID: game.id,
            phase: "started",
            result: "inProgress",
            messageCode: "launch.preflight_started"
        ))
        let minimumDiskSpaceRequired = game.type.launchDiskSpaceRequired

        // 1. 系统版本校验
        if !systemDetector.meetsMinimumRequirement() {
            errors.append(.systemVersionIncompatible(
                required: "macOS 26+",
                current: systemDetector.getOSVersion()
            ))
        }

        // 2. 游戏文件存在性校验。 All path checks and disk checks remain
        // inside the same security-scoped lease.
        guard let location = game.location, location.bookmarkData != nil else {
            errors.append(.permissionDenied(gameName: displayName, detail: L10n.text("没有有效 security-scoped bookmark")))
            return (.failed(errors: errors), nil, nil, nil)
        }

        let scopedValidation: (integrity: FileIntegrityVerifier.VerificationResult?, lease: GameInstallationLease,
                               replacement: GameLaunchDLLReplacement?, location: GameLocation, target: GameLaunchTarget)
        do {
            scopedValidation = try await fileSystemRepository.withSecurityScopedAccess(location) { resolvedURL, resolvedLocation in
                let support = await fileSystemRepository.appSupportDirectory()
                let replacementStore = GameDLLReplacementStore(support: support)
                let usesCompatibilityDLL = LaunchCompatibilityEnvironment.usesCompatibilityDLLReplacement(
                    for: game.type, enabled: graphicsSettings?.compatibilityDLLReplacementEnabled ?? true
                )
                let hasReplacementWork = try replacementStore.hasWork(for: game, root: resolvedURL)
                let hasPendingGameRestoration = !LaunchCompatibilityEnvironment.pendingGameFileRestorations(
                    gameType: game.type, gameDirectory: resolvedURL
                ).isEmpty
                let stagesGameFiles = LaunchCompatibilityEnvironment.requiresGameFileWriteLease(
                    gameType: game.type, gameDirectory: resolvedURL
                )
                let needsOptiScaler = OptiScalerDeployment.enabled(game.type, graphicsSettings)
                    || (game.type == .zenlessZoneZero && OptiScalerDeployment.pending(resolvedURL))
                let needsWriteAccess = needsOptiScaler || hasReplacementWork || hasPendingGameRestoration || stagesGameFiles
                guard let lease = try GameInstallationLease.acquireIfAvailable(at: resolvedURL, access: needsWriteAccess ? .install : .play) else {
                    throw ValidationError.preparationFailed(L10n.text("正在安装游戏文件（此阶段无法取消）"))
                }
                if FileManager.default.fileExists(atPath: resolvedURL.appendingPathComponent(SophonInstaller.transactionDirectoryName).path) {
                    throw ValidationError.pendingGameUpdate(gameName: displayName, detail: L10n.text("游戏存在未完成的下载事务，请先恢复更新"))
                }
                if resolvedLocation.requiresPersistenceUpdate(from: location) {
                    guard let gameRegistry else {
                        throw ValidationError.preparationFailed(L10n.text("stale bookmark 刷新后缺少持久化边界"))
                    }
                    do {
                        try await gameRegistry.updateResolvedLocation(id: game.id, location: resolvedLocation, replacing: location)
                    } catch {
                        throw ValidationError.preparationFailed(L10n.text("stale bookmark 写回失败: %@", error.localizedDescription))
                    }
                }
                let target = try Self.launchTarget(for: game, at: resolvedURL)
                // Check launch headroom on the bookmarked volume before
                // reading the package payloads, which can take minutes.
                let (free, _) = try systemDetector.getDiskSpace(at: resolvedURL.path)
                guard free >= minimumDiskSpaceRequired else {
                    throw ValidationError.diskSpaceInsufficient(gameName: displayName, needed: minimumDiskSpaceRequired, available: free)
                }
                if needsWriteAccess {
                    guard resolvedLocation.scope == .readWrite else {
                        throw ValidationError.permissionDenied(gameName: displayName, detail: L10n.text("游戏目录没有写入授权"))
                    }
                    try await wineRuntimeProvider.confirmGameStoppedForUpdate(gameID: game.id)
                    _ = try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(
                        gameType: game.type, gameDirectory: resolvedURL
                    )
                    if let pending = try replacementStore.pendingRestoration(for: game, root: resolvedURL),
                       try await pending.restoreOfficial(root: resolvedURL) {
                        await logWriter?.record(.init(
                            level: .info, module: "PreLaunchValidator", eventName: "launch.compatibility_dll",
                            operationID: operationID, gameID: game.id, phase: "restore", result: "completed",
                            messageCode: "launch.compatibility_dll_restored"
                        ))
                    }
                }
                let integrity: FileIntegrityVerifier.VerificationResult?
                if let integrityVerifier {
                    integrity = try await integrityVerifier.verify(
                        gameType: game.type,
                        installPath: resolvedURL.path,
                        expectedVersion: game.version, expectedExecutable: target.executablePath, progress: progress
                    )
                    if let integrity {
                        let foundDamage = integrity.status == .failed && (!integrity.missingFiles.isEmpty || !integrity.corruptedFiles.isEmpty)
                        let clearedDamage = integrity.status == .passed && game.lastIntegrity?.repairPaths(for: game).isEmpty == false
                        if foundDamage || clearedDamage {
                            try await gameRegistry?.updateIntegrity(id: game.id, result: integrity, version: game.version, location: resolvedLocation)
                        }
                    }
                } else {
                    integrity = nil
                }
                // Bind the selected DLL to this installation's current official
                // manifest only after validation succeeds. Missing or damaged
                // official files still reach the normal repair flow first.
                let replacement = if usesCompatibilityDLL && hasReplacementWork && integrity?.status == .passed {
                    try replacementStore.configured(for: game, root: resolvedURL)
                } else {
                    nil as GameLaunchDLLReplacement?
                }
                return (integrity, lease, replacement, resolvedLocation, target)
            }
        } catch let error as ValidationError {
            errors.append(error)
            return (.failed(errors: errors), nil, nil, nil)
        } catch let error as GameFileSystemRepository.FileError {
            switch error {
            case .bookmarkMissing, .bookmarkResolutionFailed, .securityScopeDenied:
                errors.append(.permissionDenied(gameName: displayName, detail: error.localizedDescription))
            default:
                errors.append(.preparationFailed(error.localizedDescription))
            }
            return (.failed(errors: errors), nil, nil, nil)
        } catch {
            errors.append(.preparationFailed(error.localizedDescription))
            return (.failed(errors: errors), nil, nil, nil)
        }

        if let integrity = scopedValidation.integrity {
            switch integrity.status {
            case .passed:
                break
            case .unsupported:
                errors.append(.integrityUnsupported(
                    gameName: displayName,
                    detail: integrity.errors.joined(separator: "; ")
                ))
            case .failed, .cancelled:
                var details = integrity.errors
                let paths = (integrity.missingFiles + integrity.corruptedFiles).prefix(3)
                if !paths.isEmpty { details.append(L10n.text("校验失败：%@", paths.joined(separator: ", "))) }
                errors.append(.invalidFileState(
                    gameName: displayName,
                    detail: details.isEmpty ? L10n.text("完整性校验未通过") : details.joined(separator: "\n"),
                    detectedDamage: integrity.status == .failed && !paths.isEmpty
                ))
            }
        } else {
            errors.append(.integrityUnsupported(
                gameName: displayName,
                detail: L10n.text("完整性校验器未配置")
            ))
        }

        // Validate the managed seed without mutating it. Launch later creates
        // or leases this game's isolated runtime and prefix before deployment.
        do {
            let settings: GraphicsLaunchSettings
            if let graphicsSettings { settings = graphicsSettings }
            else { settings = try await wineVersionManager.graphicsLaunchSettings(for: game.id) }
            if !settings.runtimeVariant.isAvailable() {
                errors.append(.unsupportedWineRuntime(
                    gameName: displayName, detail: L10n.text("所选实验版 Wine 不支持当前游戏或 macOS 版本")
                ))
            } else if !settings.runtimeVariant.isExperimental, await wineVersionManager.validatedManagedRuntime(for: settings.runtimeVariant) == nil {
                errors.append(.wineNotReady(gameName: displayName))
            }
        } catch {
            errors.append(.wineNotReady(gameName: displayName))
        }

        if errors.isEmpty {
            await logWriter?.record(.init(
                level: .info,
                module: "PreLaunchValidator",
                eventName: "launch.preflight",
                operationID: operationID,
                gameID: game.id,
                phase: "completed",
                result: "completed",
                messageCode: "launch.preflight_passed"
            ))
            // The launch session owns staging and exit cleanup. Retain the
            // exclusive lease until it restores the verified official DLL.
            let replacement = scopedValidation.replacement.map {
                GameLaunchDLLReplacement.Prepared(policy: $0, location: scopedValidation.location)
            }
            return (.passed(), scopedValidation.lease, replacement, scopedValidation.target)
        }
        await logWriter?.record(.init(
            level: .error,
            module: "PreLaunchValidator",
            eventName: "launch.preflight",
            operationID: operationID,
            gameID: game.id,
            phase: "completed",
            result: "failed",
            errorCategory: errors.contains { error in
                if case .permissionDenied = error { return true }
                return false
            } ? "permissionDenied" : "integrityUnsupported",
            messageCode: "launch.preflight_failed"
        ))
        return (.failed(errors: errors), nil, nil, nil)
    }

    nonisolated static func launchTarget(for game: Game, at root: URL) throws -> GameLaunchTarget {
        let directory = root.resolvingSymlinksInPath()
        let observed = GameClientRegion.resolve(game.type, at: directory)
        let mismatch = ValidationError.invalidFileState(gameName: game.type.displayName,
            detail: L10n.text("该安装目录的区服已变化，请重新定位"))
        guard game.clientRegion == .unknown || observed == .unknown || game.clientRegion == observed else {
            throw mismatch
        }
        try validateChannelClient(game: game, directory: directory, observed: observed)

        let region = observed == .unknown ? game.clientRegion : observed
        let expectedName = region == .unknown ? nil : game.type.executableName(for: region)
        let rootExecutables = game.type.executableNames.filter {
            regularFile(at: directory.appendingPathComponent($0).path)
        }
        guard rootExecutables.count <= 1 else { throw mismatch }
        let directPath = rootExecutables.first.flatMap { name -> String? in
            guard expectedName == nil || expectedName == name else { return nil }
            return directory.appendingPathComponent(name).path
        }
        let executable = directPath ?? game.type.firstExistingExecutable(at: directory.path, named: expectedName)
        guard let executable, regularFile(at: executable) else {
            if !rootExecutables.isEmpty { throw mismatch }
            let missing = directory.appendingPathComponent(expectedName ?? game.type.executableRelativePaths[0]).path
            throw ValidationError.executableNotFound(gameName: game.type.displayName, path: missing)
        }
        let resolvedRegion: GameClientRegion
        if region == .unknown, game.type == .genshinImpact,
           URL(fileURLWithPath: executable).lastPathComponent.caseInsensitiveCompare(game.type.executableName(for: .global)) == .orderedSame {
            resolvedRegion = .global
        } else {
            resolvedRegion = region
        }
        return GameLaunchTarget(executablePath: executable, region: resolvedRegion)
    }

    private nonisolated static func regularFile(at path: String) -> Bool {
        var information = stat()
        return lstat(path, &information) == 0 && information.st_mode & S_IFMT == S_IFREG
    }

    nonisolated static func validateChannelClient(game: Game, at root: URL) throws {
        let directory = root.resolvingSymlinksInPath()
        try validateChannelClient(game: game, directory: directory, observed: GameClientRegion.resolve(game.type, at: directory))
    }

    private nonisolated static func validateChannelClient(game: Game, directory: URL, observed: GameClientRegion) throws {
        guard game.clientRegion == .channel || observed == .channel else { return }
        guard observed == .channel else {
            throw ValidationError.invalidFileState(gameName: game.type.displayName,
                                                   detail: L10n.text("该安装目录的区服已变化，请重新定位"))
        }
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        defer { if descriptor >= 0 { close(descriptor) } }
        guard descriptor >= 0, let sdk = game.type.bilibiliSDKRelativePath,
              regularNonemptyFile(sdk, in: descriptor),
              regularNonemptyFile("sdk_pkg_version", in: descriptor) else {
            throw ValidationError.invalidFileState(gameName: game.type.displayName,
                                                   detail: L10n.text("B服登录组件缺失，请使用 B 服启动器修复此目录"))
        }
    }

    private nonisolated static func regularNonemptyFile(_ path: String, in directory: Int32) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last else { return false }
        var parent = dup(directory)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        for component in components.dropLast() {
            let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard next >= 0 else { return false }
            close(parent)
            parent = next
        }
        let descriptor = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var status = stat()
        return fstat(descriptor, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG && status.st_size > 0
    }
}
