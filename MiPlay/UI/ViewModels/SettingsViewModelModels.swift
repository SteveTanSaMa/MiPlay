//
//  SettingsViewModelModels.swift
//  MiPlay
//

import Foundation

// Source: Architecture Design -> ViewModel Layer -> SettingsViewModel

/// 下载入口只消费已读取的版本证据；实际写入前由调度器重新验证目录和区服。
enum GameDownloadPresentation {
    enum MainlandEligibility: Equatable {
        case confirmed
        case requiresConfirmation
        case unsupported
    }

    static func isActive(_ task: ScheduledTask?) -> Bool {
        task?.state == .pending || task?.state == .running
    }

    static func isStopping(_ task: ScheduledTask) -> Bool {
        task.phaseDescription == "正在暂停…" || task.phaseDescription == "正在清理"
    }

    static func canPause(_ task: ScheduledTask) -> Bool {
        isActive(task) && task.cancellationPolicy != .notCancellable && !isStopping(task)
    }

    static func hasUnfinishedClientConversion(_ task: ScheduledTask?) -> Bool {
        guard let task, task.isClientConversion else { return false }
        return task.state != .completed
    }

    static func pauseButtonLabel(for task: ScheduledTask) -> String {
        switch task.type {
        case .gameInstall, .gameUpdate, .gamePredownload: return L10n.text("暂停")
        default: return L10n.text("取消")
        }
    }

    static func resumeButtonLabel(for task: ScheduledTask) -> String {
        switch task.type {
        case .gameInstall: return L10n.text("继续安装")
        case .gameUpdate: return L10n.text("继续更新")
        case .gamePredownload: return L10n.text("继续预下载")
        default: return L10n.text("继续")
        }
    }

    static func pausedMessage(for task: ScheduledTask, game: Game? = nil) -> String {
        switch task.type {
        case .gameInstall: return L10n.text("安装已暂停，已下载的资源会在继续时重新校验。")
        case .gameUpdate:
            return game?.state == .gameUpdating
                ? L10n.text("更新已暂停，已完成的安装进度会在继续时重新校验。更新完成前无法启动游戏。")
                : L10n.text("更新下载已暂停")
        case .gamePredownload: return L10n.text("预下载已暂停")
        default: return L10n.text("任务已取消。")
        }
    }

    static func shouldProject(_ task: ScheduledTask, replacing previous: ScheduledTask?) -> Bool {
        guard let previous else { return true }
        if previous.id == task.id { return task.revision >= previous.revision }
        return task.createdAt >= previous.createdAt
    }

    static func mainlandEligibility(for game: Game) -> MainlandEligibility {
        guard game.location?.bookmarkData != nil,
              game.clientRegion == .cn || game.clientRegion == .unknown else { return .unsupported }
        let recovering = game.state == .gameUpdating
        if let metadata = game.lastMetadata,
           !metadata.conflictDetails.isEmpty || metadata.outcome == .versionEvidenceConflict { return .unsupported }
        let expectedBiz = game.type.definition.mainlandBiz
        let evidence = game.lastMetadata?.localEvidence
        var identityConfirmed = false
        if let raw = evidence?.configFields.last(where: { $0.section == "General" && $0.key == "uapc" })?.value,
           !raw.isEmpty {
            guard let data = raw.data(using: .utf8),
                  let identity = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  identity[expectedBiz] != nil,
                  !identity.keys.contains(where: { $0.hasSuffix("_global") }) else { return .unsupported }
            identityConfirmed = true
        }
        if let channel = evidence?.channel, !channel.isEmpty, channel != "1" { return .unsupported }
        if let subChannel = evidence?.subChannel, !subChannel.isEmpty, subChannel != "1" { return .unsupported }
        if let cps = evidence?.cps, !cps.isEmpty, cps.lowercased() != "mihoyo" { return .unsupported }
        guard game.metadataFailure == nil, evidence?.channel == "1", evidence?.subChannel == "1",
              evidence?.cps?.lowercased() == "mihoyo" else {
            // 核心验证中断事务与磁盘证据；UI只允许用户明确确认后提交。
            return recovering ? .requiresConfirmation : .unsupported
        }
        if identityConfirmed { return .confirmed }
        // 星穹铁道双区服可使用相同数字渠道，缺少身份时必须由用户明确确认。
        return game.type.definition.requiresMainlandIdentityConfirmation ? .requiresConfirmation : .confirmed
    }

    static func contentRegion(for game: Game) -> GameClientRegion? {
        guard game.location?.bookmarkData != nil else { return nil }
        if let metadata = game.lastMetadata,
           !metadata.conflictDetails.isEmpty || metadata.outcome == .versionEvidenceConflict { return nil }
        switch game.clientRegion {
        case .global:
            guard game.type.definition.globalGameID != nil,
                  game.metadataFailure == nil || game.state == .gameUpdating else { return nil }
            return .global
        case .cn, .unknown: return mainlandEligibility(for: game) == .unsupported ? nil : .cn
        case .channel: return nil
        }
    }

    static func installRegion(in task: ScheduledTask?) -> GameClientRegion? {
        guard let task, task.type == .gameInstall else { return nil }
        guard let raw = task.context[ScheduledTask.sophonRegionContextKey] else { return .cn }
        return GameClientRegion(rawValue: raw)
    }

    static func downloadRegions(for type: GameType) -> [GameClientRegion] {
        GameClientRegion.allCases.filter { $0 != .unknown && type.contentCapabilities(for: $0).sophonInstall }
    }

    static func clientRegionLabel(_ region: GameClientRegion) -> String {
        switch region {
        case .cn: return L10n.text("国服")
        case .global: return L10n.text("国际服")
        case .channel: return L10n.text("B 服")
        case .unknown: return L10n.text("未知")
        }
    }

    static func downloadRegionLabel(_ region: GameClientRegion) -> String {
        switch region {
        case .cn: return L10n.text("下载国服…")
        case .global: return L10n.text("下载国际服…")
        case .channel: return L10n.text("下载 B 服…")
        case .unknown: return L10n.text("下载游戏")
        }
    }

    private static func matchesContentRegion(_ task: ScheduledTask, for game: Game) -> Bool {
        guard let region = contentRegion(for: game) else { return false }
        return (task.context[ScheduledTask.sophonRegionContextKey] ?? GameClientRegion.cn.rawValue) == region.rawValue
    }

    static func hasAvailableUpdate(_ game: Game) -> Bool {
        if game.state == .updateAvailable { return true }
        guard [.installed, .launching, .running, .launchFailed].contains(game.state),
              let metadata = game.lastMetadata, metadata.gameID == game.id,
              metadata.outcome == .updateAvailable, game.metadataFailure == nil,
              metadata.conflictDetails.isEmpty,
              let current = game.version, current == metadata.localEvidence.gameVersion,
              let latest = metadata.latestVersion else { return false }
        if let revision = metadata.locationRevision, revision != game.location?.bookmarkVersion { return false }
        return (try? SophonMetadataClient.compareVersions(latest, current)) == .orderedDescending
    }

    static func canSubmitUpdate(for game: Game, task: ScheduledTask? = nil) -> Bool {
        [.installed, .updateAvailable, .launchFailed, .gameUpdating, .launching, .running].contains(game.state)
            && !isActive(task) && !(game.state == .gameUpdating && hasUnfinishedClientConversion(task))
            && game.type.definition.contentCapabilities.sophonUpdate && contentRegion(for: game) != nil
    }

    static func canResume(_ task: ScheduledTask?, for game: Game, using repository: GameFileSystemRepository? = nil) -> Bool {
        guard let task, !task.isClientConversion, task.context["recoveryOnly"] != "true", task.gameId == game.id,
              task.state == .failed || task.state == .cancelled else { return false }
        switch task.type {
        case .gameInstall:
            guard game.state == .notInstalled, let region = installRegion(in: task), region != .unknown,
                  game.type.contentCapabilities(for: region).sophonInstall,
                  let encoded = task.context["installBookmark"],
                  let data = Data(base64Encoded: encoded), !data.isEmpty else { return false }
            return true
        case .gameUpdate:
            guard let location = game.location, canSubmitUpdate(for: game, task: task),
                  matchesContentRegion(task, for: game) else { return false }
            return GameFileSystemRepository.matchesUpdateDownloadTarget(task.context, location: location, using: repository)
        case .gamePredownload:
            return canPredownload(game, task: task) && task.context["predownloadVersion"]?.isEmpty == false
                && matchesContentRegion(task, for: game)
                && task.context["predownloadLocationBookmark"] == game.location?.bookmarkData?.base64EncodedString()
        default:
            return false
        }
    }

    static func canPredownload(_ game: Game, task: ScheduledTask? = nil) -> Bool {
        [.installed, .updateAvailable, .launchFailed, .launching, .running].contains(game.state)
            && !isActive(task) && game.type.definition.contentCapabilities.sophonPredownload
            && game.location?.scope == .readWrite
            && contentRegion(for: game) != nil
    }

    static func canReauthorizeDirectory(for game: Game, task: ScheduledTask? = nil) -> Bool {
        game.state == .gameUpdating && !isActive(task)
            && game.location?.lastKnownPath?.isEmpty == false
    }

    static func updateDownloadContext(for game: Game, confirmedMainland: Bool, confirmationBookmark: Data?) throws -> [String: String] {
        guard let bookmark = game.location?.bookmarkData, !bookmark.isEmpty else {
            throw GameRegistry.RegistrationError.permissionRequired(L10n.text("游戏目录没有写入授权"))
        }
        guard let region = contentRegion(for: game) else {
            throw GameRegistry.RegistrationError.permissionRequired(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        var context = confirmedMainland ? try mainlandConfirmationContext(for: game, bookmark: confirmationBookmark) : [:]
        context["updateLocationBookmark"] = bookmark.base64EncodedString()
        context[ScheduledTask.sophonRegionContextKey] = region.rawValue
        return context
    }

    static func mainlandConfirmationContext(for game: Game, bookmark: Data?) throws -> [String: String] {
        guard let bookmark, !bookmark.isEmpty, game.location?.bookmarkData == bookmark,
              mainlandEligibility(for: game) != .unsupported else {
            throw GameRegistry.RegistrationError.permissionRequired(L10n.text("游戏目录已变化，请重新确认当前目录的国服身份。"))
        }
        return ["confirmedMainland": "true", "confirmedLocationBookmark": bookmark.base64EncodedString()]
    }

    static func resumedUpdateContext(from task: ScheduledTask, game: Game, confirmedMainland: Bool,
                                     confirmationBookmark: Data?, repository: GameFileSystemRepository) throws -> [String: String] {
        var context = task.context
        context.removeValue(forKey: "confirmedMainland")
        context.removeValue(forKey: "confirmedLocationBookmark")
        if confirmedMainland {
            context.merge(try mainlandConfirmationContext(for: game, bookmark: confirmationBookmark)) { _, fresh in fresh }
        }
        guard canResume(task, for: game, using: repository) else {
            throw GameRegistry.RegistrationError.permissionRequired(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        // Upgrade legacy updates and refreshed grants when creating the new task.
        if task.type == .gameUpdate, let bookmark = game.location?.bookmarkData {
            context["updateLocationBookmark"] = bookmark.base64EncodedString()
        }
        return context
    }

    /// 历史路径只供显示；续传必须重新打开原授权书签并把刷新后的凭据写入新任务。
    static func refreshedInstallContext(
        from task: ScheduledTask,
        game: Game,
        repository: GameFileSystemRepository
    ) throws -> [String: String] {
        guard task.type == .gameInstall, canResume(task, for: game),
              let encoded = task.context["installBookmark"], let bookmark = Data(base64Encoded: encoded) else {
            throw GameRegistry.RegistrationError.permissionRequired(L10n.text("没有可继续的安装目录授权，请重新选择安装目录。"))
        }
        let location = GameLocation(gameID: game.id, bookmarkData: bookmark,
                                    lastKnownPath: task.context["installPath"], scope: .readWrite,
                                    resolutionState: .resolvable)
        let access = try repository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: access.url.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let refreshed = access.resolvedLocation.bookmarkData else {
            throw GameRegistry.RegistrationError.permissionRequired(L10n.text("原安装目录不可用，请重新选择安装目录。"))
        }
        var context = task.context
        context["installBookmark"] = refreshed.base64EncodedString()
        context["installPath"] = access.url.path
        return context
    }

    static func resultConfirmed(for task: ScheduledTask, game: Game?, using repository: GameFileSystemRepository? = nil) -> Bool {
        guard task.type == .gameInstall || task.type == .gameUpdate || task.type == .gamePredownload else { return false }
        if task.isClientConversion {
            guard let game, let target = task.clientConversionTarget, let location = game.location,
                  task.context["updateLocationBookmark"] != nil else { return false }
            return task.state == .completed && task.outcome == "clientConverted" && task.gameId == game.id
                && game.state == .installed && game.clientRegion == target && game.version?.isEmpty == false
                && GameFileSystemRepository.matchesUpdateDownloadTarget(task.context, location: location, using: repository)
        }
        if task.type == .gamePredownload {
            guard let game, matchesContentRegion(task, for: game) else { return false }
            return task.state == .completed && task.outcome == "gamePredownloaded"
                && task.gameId == game.id && game.location?.bookmarkData != nil
                && task.context["predownloadLocationPath"]?.isEmpty == false
                && task.context["predownloadLocationPath"] == game.location?.lastKnownPath
        }
        if task.context["recoveryOnly"] == "true" {
            return task.state == .completed && task.outcome == "gameRecovered"
                && task.gameId == game?.id && game?.state != .gameUpdating
                && game?.location?.bookmarkData != nil
        }
        let expected = task.type == .gameInstall ? "gameInstalled" : "gameUpdated"
        guard task.state == .completed, task.outcome == expected,
              let game, task.gameId == game.id else { return false }
        guard game.state != .notInstalled, game.state != .gameUpdating,
              game.location?.bookmarkData != nil,
              let version = game.version, !version.isEmpty else { return false }
        let region = task.context[ScheduledTask.sophonRegionContextKey] ?? GameClientRegion.cn.rawValue
        return game.clientRegion == .unknown ? region == GameClientRegion.cn.rawValue : region == game.clientRegion.rawValue
    }
}

extension SettingsViewModel {
    /// Wine 下载进度
    public struct WineDownloadProgress: Sendable {
        private let phaseKey: String
        public var phase: String { L10n.text(phaseKey) }
        public let progress: Double?
        public let bytesReceived: Int64?
        public let totalBytes: Int64?
        public let speed: Double?

        var transfer: OperationProgressPresentation.Transfer? {
            guard phaseKey == "正在下载 Wine" else { return nil }
            return .init(.init(bytesReceived: bytesReceived ?? 0, totalBytes: totalBytes ?? 0, speed: speed ?? 0))
        }

        public init(
            phase: String,
            progress: Double?,
            bytesReceived: Int64? = nil,
            totalBytes: Int64? = nil,
            speed: Double? = nil
        ) {
            self.phaseKey = phase
            self.progress = progress
            self.bytesReceived = bytesReceived
            self.totalBytes = totalBytes
            self.speed = speed
        }
    }

    /// Wine 状态文本
    public enum WineStatusText: Sendable {
        case ready(version: String)
        case notSelected
        case notDownloaded
        case preparing
        case prefixNotReady(gameID: String?)
        case error(String)
        case unknown

        public var label: String {
            switch self {
            case .ready(let version): return L10n.text("已就绪 (%@)", version)
            case .notSelected: return L10n.text("未选择托管 Wine")
            case .notDownloaded: return L10n.text("未下载托管 Wine")
            case .preparing: return L10n.text("正在准备 Wine 运行时…")
            case .prefixNotReady(let gameID):
                if let gameID { return L10n.text("游戏前缀未就绪 (%@)", gameID) }
                return L10n.text("游戏前缀未就绪")
            case .error(let detail): return L10n.text("运行环境错误: %@", detail)
            case .unknown: return L10n.text("检测中…")
            }
        }
    }

    /// 关于信息
    public struct AboutInfo: Sendable {
        public let appVersion: String
        public let buildNumber: String
        public let license: String

        public init() {
            self.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            self.buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
            self.license = "MIT License"
        }
    }
}
