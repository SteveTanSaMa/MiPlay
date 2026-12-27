//
//  TaskScheduler.swift
//  MiPlay
//

import Foundation

// Source: Architecture Design -> Task Queue -> TaskScheduler
// Source: Architecture Design -> ADR 008 -> task facts are separate from business outcome
// Task contracts are kept in TaskSchedulerModels.swift; this file owns the actor.

/// Actor-owned task catalog with per-game launches and exclusive foreground maintenance.
public actor TaskScheduler {
    public enum SchedulerError: Error, LocalizedError, Sendable {
        case taskNotFound(ScheduledTaskID)
        case conflict(taskId: ScheduledTaskID, conflictingTaskId: ScheduledTaskID, reason: String)
        case notCancellable(ScheduledTaskID)
        case unsupported(ScheduledTaskType)
        case invalidRequest(String)
        case wineAssetHTTPFailure(statusCode: Int, detail: String)
        case persistenceFailed(String)
        case recoveryRequired(String)

        public var errorDescription: String? {
            switch self {
            case .taskNotFound(let id): return L10n.text("任务未找到: %@", String(describing: id.id))
            case .conflict(_, let other, let reason): return L10n.text("任务冲突: %@ (%@)", String(describing: reason), String(describing: other.id))
            case .notCancellable(let id): return L10n.text("任务不可取消: %@", String(describing: id.id))
            case .unsupported(let type): return L10n.text("任务类型当前未实现: %@", String(describing: type.rawValue))
            case .invalidRequest(let detail): return L10n.text("任务参数无效: %@", String(describing: detail))
            case .wineAssetHTTPFailure(let statusCode, let detail):
                return L10n.text("Wine 下载资源 HTTP 错误 %@: %@", String(describing: statusCode), String(describing: detail))
            case .persistenceFailed(let detail): return L10n.text("任务持久化失败: %@", String(describing: detail))
            case .recoveryRequired(let detail): return L10n.text("任务需要恢复: %@", String(describing: detail))
            }
        }
    }

    public let progressStream: AsyncStream<TaskProgress>
    public let eventStream: AsyncStream<TaskEvent>

    internal var progressContinuation: AsyncStream<TaskProgress>.Continuation?
    internal var eventContinuation: AsyncStream<TaskEvent>.Continuation?
    internal var progressSubscribers: [UUID: AsyncStream<TaskProgress>.Continuation] = [:]
    internal var eventSubscribers: [UUID: AsyncStream<TaskEvent>.Continuation] = [:]
    internal var tasks: [ScheduledTaskID: ScheduledTask] = [:]
    /// 进度 tick 的落盘节流时间戳（见 `phase(_:_:progress:downloadProgress:)`）。
    internal var lastProgressPersistAt: [ScheduledTaskID: ContinuousClock.Instant] = [:]
    internal var queue: [ScheduledTaskID] = []
    internal var activeForeground: Set<ScheduledTaskID> = []
    internal var activeBackground: Set<ScheduledTaskID> = []
    internal var activeResources: Set<String> = []
    internal var applyingUpdates: Set<ScheduledTaskID> = []
    internal var launchFileRecoveryTasks: Set<ScheduledTaskID> = []
    internal var launchCancellationRequests: Set<ScheduledTaskID> = []
    /// Resources remain held after a terminal fact failed to persist. This is
    /// deliberately separate from active execution so unrelated work may run,
    /// while conflicting side effects remain blocked until recovery succeeds.
    internal var recoveryHeldTasks: Set<ScheduledTaskID> = []
    internal var executionTasks: [ScheduledTaskID: Task<Void, Never>] = [:]
    internal var wineSessionIDs: [ScheduledTaskID: UUID] = [:]
    internal var logExportResults: [ScheduledTaskID: String] = [:]
    internal var sequence: UInt64 = 0
    internal var initialized = false

    internal let launchOrchestrator: LaunchOrchestrator
    internal let solutionEngine: SolutionEngine
    internal let gameRegistry: GameRegistry
    internal let integrityVerifier: FileIntegrityVerifier
    internal let versionChecker: VersionChecker?
    internal let wineVersionManager: WineVersionManager?
    internal let sophonSession: URLSession
    internal let sophonAvailableBytes: (@Sendable (URL) throws -> UInt64)?
    internal let backgroundMediaService: BackgroundMediaService?
    internal let persistenceStore: PersistenceStore
    internal let logWriter: LogWriter

    public init(
        launchOrchestrator: LaunchOrchestrator,
        solutionEngine: SolutionEngine,
        gameRegistry: GameRegistry,
        integrityVerifier: FileIntegrityVerifier,
        versionChecker: VersionChecker? = nil,
        persistenceStore: PersistenceStore? = nil,
        logWriter: LogWriter,
        wineVersionManager: WineVersionManager? = nil,
        backgroundMediaService: BackgroundMediaService? = nil,
        sophonSession: URLSession = .shared,
        sophonAvailableBytes: (@Sendable (URL) throws -> UInt64)? = nil
    ) {
        self.launchOrchestrator = launchOrchestrator
        self.solutionEngine = solutionEngine
        self.gameRegistry = gameRegistry
        self.integrityVerifier = integrityVerifier
        self.versionChecker = versionChecker
        self.wineVersionManager = wineVersionManager
        self.sophonSession = sophonSession
        self.sophonAvailableBytes = sophonAvailableBytes
        self.backgroundMediaService = backgroundMediaService
        self.persistenceStore = persistenceStore ?? PersistenceStore()
        self.logWriter = logWriter

        var progress: AsyncStream<TaskProgress>.Continuation!
        self.progressStream = AsyncStream { progress = $0 }
        self.progressContinuation = progress
        var events: AsyncStream<TaskEvent>.Continuation!
        self.eventStream = AsyncStream { events = $0 }
        self.eventContinuation = events
    }

    /// Creates an independent event subscription. Task events are domain facts
    /// and must be delivered to every ViewModel that has an open projection.
    public func makeEventStream() -> AsyncStream<TaskEvent> {
        let subscriptionID = UUID()
        var continuation: AsyncStream<TaskEvent>.Continuation!
        let stream = AsyncStream<TaskEvent> { continuation = $0 }
        continuation.onTermination = { @Sendable [weak self] _ in
            Task { await self?.removeEventSubscriber(subscriptionID) }
        }
        eventSubscribers[subscriptionID] = continuation
        return stream
    }

    /// Creates an independent progress subscription for one ViewModel.
    public func makeProgressStream() -> AsyncStream<TaskProgress> {
        let subscriptionID = UUID()
        var continuation: AsyncStream<TaskProgress>.Continuation!
        let stream = AsyncStream<TaskProgress> { continuation = $0 }
        continuation.onTermination = { @Sendable [weak self] _ in
            Task { await self?.removeProgressSubscriber(subscriptionID) }
        }
        progressSubscribers[subscriptionID] = continuation
        return stream
    }

    public func initialize() async {
        guard !initialized else { return }
        initialized = true
        do {
            var data = try await persistenceStore.readAppData()
            var interruptedTasks: [ScheduledTask] = []
            var historyChanged = false
            let history = data.taskHistory
            for record in history {
                guard let type = ScheduledTaskType(rawValue: record.type) else { continue }
                var task = ScheduledTask(
                    id: ScheduledTaskID(record.id),
                    intentID: record.intentID ?? UUID(),
                    type: type,
                    gameId: record.gameID,
                    context: record.context,
                    createdAt: record.createdAt
                )
                let wasInterrupted = record.status == ScheduledTaskState.pending.rawValue || record.status == ScheduledTaskState.running.rawValue
                task.state = wasInterrupted ? .failed : (ScheduledTaskState(rawValue: record.status) ?? .failed)
                let isGameDownload = type == .gameInstall || type == .gameUpdate || type == .gamePredownload
                let isGameRecovery = type == .gameUpdate && record.context["recoveryOnly"] == "true"
                let isPredownload = type == .gamePredownload
                let interruptedPhase: String
                if task.isClientConversion { interruptedPhase = "客户端转换中断，可在设置中继续" }
                else if isGameRecovery { interruptedPhase = "更新恢复中断，可继续更新" }
                else if isPredownload { interruptedPhase = "预下载中断，可继续下载" }
                else if type == .gameUpdate { interruptedPhase = "更新中断，可继续更新" }
                else if type == .gameInstall { interruptedPhase = "安装中断，可继续安装" }
                else { interruptedPhase = "应用退出时任务被中断" }
                let resumeDescription = task.isClientConversion ? L10n.text("继续转换")
                    : (type == .gameUpdate ? L10n.text("继续更新") : (type == .gameInstall ? L10n.text("继续安装") : L10n.text("继续下载")))
                task.phaseDescription = wasInterrupted ? interruptedPhase : record.phase
                task.progress = wasInterrupted ? nil : record.progress
                task.outcome = wasInterrupted ? nil : record.outcome
                task.error = wasInterrupted ? (record.error ?? L10n.text("应用退出时任务被中断")) : record.error
                task.recovery = wasInterrupted ? (record.recovery ?? (isGameDownload ? resumeDescription : L10n.text("请检查状态后手动重试"))) : record.recovery
                task.startedAt = record.startedAt
                task.endedAt = wasInterrupted ? (record.endedAt ?? Date()) : record.endedAt
                tasks[task.id] = task
                if wasInterrupted {
                    historyChanged = true
                    var repaired = record
                    repaired.status = ScheduledTaskState.failed.rawValue
                    repaired.phase = task.phaseDescription
                    repaired.progress = nil
                    repaired.outcome = nil
                    repaired.error = task.error
                    repaired.recovery = task.recovery
                    repaired.endedAt = task.endedAt
                    if let index = data.taskHistory.firstIndex(where: { $0.id == record.id }) {
                        data.taskHistory[index] = repaired
                    }
                    if type == .wineRuntimeSetup {
                        let interruptedTag = record.context["runtimeIdentity"] ?? WineVersionManager.fixedRuntimeTag
                        data.recoveryRecords.append(RecoveryRecord(
                            kind: "wineRuntimeSetup",
                            taskID: record.id,
                            target: interruptedTag,
                            phase: "interrupted",
                            detail: L10n.text("应用退出时 Wine runtime setup 未完成，未自动重试"),
                            payload: [
                                "runtimeIdentity": interruptedTag,
                                "prefixIdentity": WineVersionManager.sharedPrefixIdentity,
                                "stagingPath": record.context["stagingPath"] ?? ""
                            ]
                        ))
                    }
                    interruptedTasks.append(task)
                }
            }
            if historyChanged {
                do {
                    try await persistenceStore.writeAppData(data)
                    for task in interruptedTasks { emit(task, persistence: .committed) }
                } catch {
                    await logWriter.error("中断任务结果无法持久化: \(error.localizedDescription)", module: "TaskScheduler")
                    for task in interruptedTasks { emit(task, persistence: .recoveryRequired) }
                }
            }
        } catch {
            await logWriter.error("任务历史恢复失败: \(error.localizedDescription)", module: "TaskScheduler")
        }
    }

    @discardableResult
    public func enqueue(
        type: ScheduledTaskType,
        gameId: String?,
        context: [String: String] = [:],
        intentID: UUID = UUID()
    ) async throws -> ScheduledTaskID {
        return (try await enqueueReceipt(type: type, gameId: gameId, context: context, intentID: intentID)).taskID
    }

    @discardableResult
    public func enqueueReceipt(
        type: ScheduledTaskType,
        gameId: String?,
        context: [String: String] = [:],
        intentID: UUID = UUID()
    ) async throws -> TaskReceipt {
        var context = context
        await initialize()
        if type != .gameUpdate,
           context[ScheduledTask.clientConversionSourceKey] != nil || context[ScheduledTask.clientConversionTargetKey] != nil {
            throw SchedulerError.invalidRequest(L10n.text("无法识别客户端转换任务"))
        }
        guard type == .gameRepair || type == .gameLaunch || type == .gameInstall || type == .gameUpdate || type == .gamePredownload || type == .solutionApply || type == .solutionRevert || type == .versionCheck || type == .integrityVerification || type == .wineRuntimeSetup || type == .backgroundMediaLoad || type == .logExport else {
            throw SchedulerError.unsupported(type)
        }
        if type == .gameRepair {
            guard let gameId, let game = await gameRegistry.getGame(by: gameId), let evidence = game.lastIntegrity,
                  !evidence.repairPaths(for: game).isEmpty, let version = game.version, let digest = evidence.locationDigest else {
                throw SchedulerError.invalidRequest(L10n.text("游戏版本或目录已变化，请重新校验"))
            }
            guard game.state == .installed || game.state == .updateAvailable || game.state == .launchFailed else {
                throw SchedulerError.invalidRequest(L10n.text("请退出游戏后再修复文件"))
            }
            if let active = tasks.values.first(where: { $0.type == .gameRepair && $0.gameId == gameId && ($0.state == .pending || $0.state == .running) }) {
                return makeReceipt(active)
            }
            context["repairVersion"] = version
            context["repairTarget"] = digest
            try bindSophonRegion(in: &context, game: game, isInstall: false)
        }
        if type == .gameInstall {
            guard let encoded = context["installBookmark"], Data(base64Encoded: encoded) != nil else {
                throw SchedulerError.invalidRequest(L10n.text("安装目录缺少授权"))
            }
        }
        if type == .wineRuntimeSetup || type == .logExport {
            guard gameId == nil else {
                throw SchedulerError.invalidRequest(L10n.text("全局任务不应包含 Game ID"))
            }
        } else {
            guard gameId != nil else {
                throw SchedulerError.invalidRequest(L10n.text("任务缺少 Game ID"))
            }
        }
        if type == .gameInstall || type == .gameUpdate || type == .gamePredownload {
            guard let gameId, let game = await gameRegistry.getGame(by: gameId) else {
                throw SchedulerError.invalidRequest(L10n.text("游戏不存在"))
            }
            if let conversion = try requestedClientConversion(context, game: game.type) {
                try validateClientConversion(conversion, game: game, context: context)
            } else {
                try bindSophonRegion(in: &context, game: game, isInstall: type == .gameInstall)
                let region = context[ScheduledTask.sophonRegionContextKey].flatMap(GameClientRegion.init(rawValue:)) ?? .cn
                guard Self.allowsContentTask(type, context: context, capabilities: game.type.contentCapabilities(for: region)) else {
                    throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持该下载操作"))
                }
            }
            if type == .gameUpdate, context["recoveryOnly"] != "true", context["updateLocationBookmark"] == nil,
               let bookmark = game.location?.bookmarkData {
                context["updateLocationBookmark"] = bookmark.base64EncodedString()
            }
        }
        if type == .gameLaunch, let gameId {
            if let game = await gameRegistry.getGame(by: gameId),
               !LaunchCompatibilityEnvironment.profile(for: game.type).canLaunch {
                throw SchedulerError.invalidRequest(L10n.text("启动支持准备中"))
            }
            let pendingRecovery = await gameRegistry.pendingRecoveryRecords()
            if let recovery = pendingRecovery.first(where: {
                $0.gameID == gameId || LaunchOrchestrator.recoveryBlocksLaunch($0, gameID: gameId)
            }) {
                throw SchedulerError.recoveryRequired(
                    L10n.text("游戏存在未完成恢复事实: %@", String(describing: recovery.detail))
                )
            }
        }
        if type == .gameLaunch {
            if let existing = tasks.values.first(where: {
                ($0.state == .pending || $0.state == .running)
                    && resourceKeys(for: $0).contains("sharedWinePrefix")
            }) {
                throw SchedulerError.conflict(
                    taskId: ScheduledTaskID(),
                    conflictingTaskId: existing.id,
                    reason: L10n.text("sharedWinePrefix 正在被占用")
                )
            }
        }
        if type == .wineRuntimeSetup {
            guard let wineVersionManager else { throw SchedulerError.invalidRequest(L10n.text("Wine 版本管理器未配置")) }
            let requestedTag = context["runtimeIdentity"] ?? WineVersionManager.fixedRuntimeTag
            guard WineRuntimeDescriptor.approved(tag: requestedTag)?.variant.isSelectable == true else {
                throw SchedulerError.invalidRequest(L10n.text("Wine runtime 不在批准版本列表内"))
            }
            if let existing = tasks.values.first(where: {
                $0.type == .wineRuntimeSetup &&
                ($0.state == .pending || $0.state == .running)
            }) {
                if (existing.context["runtimeIdentity"] ?? WineVersionManager.fixedRuntimeTag) == requestedTag {
                    return makeReceipt(existing)
                }
                throw SchedulerError.conflict(
                    taskId: ScheduledTaskID(),
                    conflictingTaskId: existing.id,
                    reason: L10n.text("wineRuntime/sharedWinePrefix 正在准备其他版本")
                )
            }
            do {
                _ = try await wineVersionManager.validateSetupRecoveryState(retrying: requestedTag)
            } catch {
                throw SchedulerError.recoveryRequired(error.localizedDescription)
            }
        }
        if type == .solutionApply || type == .solutionRevert, context["solutionId"] == nil && context["applicationId"] == nil {
            throw SchedulerError.invalidRequest(L10n.text("方案任务缺少方案 ID"))
        }
        if type == .solutionApply,
           let solutionID = context["solutionId"],
           await solutionEngine.getSolution(id: solutionID) == nil {
            throw SchedulerError.invalidRequest(L10n.text("方案当前为 Deferred 或不在发布清单中"))
        }

        if let existing = tasks.values.first(where: {
            $0.intentID == intentID && ($0.state == .pending || $0.state == .running)
        }) {
            return makeReceipt(existing)
        }

        let task = ScheduledTask(id: ScheduledTaskID(), intentID: intentID, type: type, gameId: gameId, context: context)
        try await persist(task)
        tasks[task.id] = task
        queue.append(task.id)
        emit(task, persistence: .committed)
        await recordTaskEvent(
            task,
            eventName: "task.accepted",
            phase: "queued",
            result: "accepted",
            messageCode: "task.accepted"
        )
        schedule()
        return makeReceipt(task)
    }

    /// A recovery-only update is intentionally independent of current
    /// download capabilities: an older transaction must remain recoverable.
    nonisolated internal static func allowsContentTask(
        _ type: ScheduledTaskType,
        context: [String: String],
        capabilities: GameContentCapabilities
    ) -> Bool {
        switch type {
        case .gameInstall: return capabilities.sophonInstall
        case .gameUpdate: return context["recoveryOnly"] == "true" || capabilities.sophonUpdate
        case .gamePredownload: return capabilities.sophonPredownload
        default: return true
        }
    }

    public func logExportResult(for taskID: ScheduledTaskID) -> String? {
        logExportResults[taskID]
    }

    public func cancel(taskId: ScheduledTaskID) async throws {
        await initialize()
        guard var task = tasks[taskId] else { throw SchedulerError.taskNotFound(taskId) }
        guard task.state == .pending || task.state == .running else { throw SchedulerError.taskNotFound(taskId) }
        guard task.cancellationPolicy != .notCancellable else { throw SchedulerError.notCancellable(taskId) }

        let isGameDownload = task.type == .gameInstall || task.type == .gameUpdate || task.type == .gamePredownload
        if task.state == .pending, executionTasks[taskId] == nil || (!isGameDownload && task.type != .gameRepair && task.type != .integrityVerification) {
            queue.removeAll { $0 == taskId }
            task.state = .cancelled
            task.endedAt = Date()
            task.outcome = "cancelledBeforeStart"
            if task.isClientConversion { task.phaseDescription = "客户端转换已暂停" }
            else { task.phaseDescription = task.type == .gamePredownload ? "预下载已暂停" : "已取消，未产生副作用" }
            try await commit(task)
            await recordTaskEvent(
                task,
                eventName: "task.cancelled",
                phase: "queued",
                result: "cancelled",
                errorCategory: "userCancelled",
                messageCode: "task.cancelled"
            )
            schedule()
            return
        }

        if task.type == .gameLaunch {
            launchCancellationRequests.insert(taskId)
            // Let LaunchOrchestrator return its concrete cancellation/recovery
            // result so cleanup failure cannot be reported as cancelled.
            if launchFileRecoveryTasks.contains(taskId) {
                executionTasks[taskId]?.cancel()
            } else if let gameID = task.gameId {
                await launchOrchestrator.cancelLaunch(gameID: gameID)
                guard let latest = tasks[taskId], latest.state == .running else { return }
                task = latest
            }
        } else if task.type == .wineRuntimeSetup {
            if let sessionID = wineSessionIDs[taskId] {
                await wineVersionManager?.cancelDownload(taskID: sessionID)
            }
            // The setup task can still be fetching catalog metadata before its
            // downloader session is registered. Cancel the scheduler execution
            // as well so cancellation covers the complete setup lifecycle.
            executionTasks[taskId]?.cancel()
        } else {
            executionTasks[taskId]?.cancel()
        }
        task.phaseDescription = isGameDownload ? "正在暂停…" : "正在清理"
        if isGameDownload { task.downloadProgress = nil }
        task.revision += 1
        tasks[taskId] = task
        emit(task, persistence: .memoryOnly)
        await recordTaskEvent(
            task,
            eventName: "task.cancel.requested",
            phase: "cancelling",
            result: "inProgress",
            messageCode: "task.cancel.requested"
        )
    }

    /// Commits a previously in-memory terminal result after a persistence
    /// outage. It never replays the side effect; only the durable task fact is
    /// retried. Conflicting resource keys are released after write/read-back
    /// verification succeeds.
    @discardableResult
    public func retryPersistence(taskId: ScheduledTaskID) async throws -> ScheduledTask {
        await initialize()
        guard recoveryHeldTasks.contains(taskId), var task = tasks[taskId] else {
            throw SchedulerError.recoveryRequired(L10n.text("没有可重试的任务持久化恢复事实"))
        }
        guard task.state == .failed else {
            throw SchedulerError.recoveryRequired(L10n.text("任务当前不是待恢复的失败状态"))
        }

        task.recovery = nil
        task.phaseDescription = "结果恢复已提交"
        task.revision += 1
        do {
            try await commit(task)
        } catch {
            task.recovery = L10n.text("结果持久化仍然失败: %@", String(describing: error.localizedDescription))
            tasks[taskId] = task
            emit(task, persistence: .recoveryRequired)
            throw error
        }

        recoveryHeldTasks.remove(taskId)
        unlockResources(for: task)
        schedule()
        return task
    }

    public func taskSnapshot(id: ScheduledTaskID) async throws -> ScheduledTask {
        await initialize()
        guard let task = tasks[id] else { throw SchedulerError.taskNotFound(id) }
        return task
    }

    public func allTaskSnapshots() async -> [ScheduledTask] {
        await initialize()
        return tasks.values.sorted { $0.createdAt < $1.createdAt }
    }

}
