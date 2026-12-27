// TaskSchedulerScheduling.swift
// MiPlay

import Foundation

// Source: Architecture Design -> Task Queue -> Scheduling and execution
extension TaskScheduler {
    // MARK: - Scheduling

    internal func schedule() {
        while let index = queue.firstIndex(where: { id in
            guard let task = tasks[id], !task.type.isBackground else { return false }
            return resourcesAvailable(for: task)
        }), let task = tasks[queue[index]] {
            // Different games have separate Wine sessions. A slow preflight
            // may overlap another launch, but never a foreground maintenance
            // operation. Keep the first eligible maintenance task's place.
            guard activeForeground.isEmpty || (task.type == .gameLaunch &&
                activeForeground.allSatisfy { tasks[$0]?.type == .gameLaunch }) else { break }
            let id = queue.remove(at: index)
            activeForeground.insert(id)
            lockResources(for: task)
            executionTasks[id] = Task { [weak self] in
                guard let self else { return }
                await self.run(taskID: id)
            }
        }

        let backgroundIDs = queue.compactMap { id -> ScheduledTaskID? in
            guard let task = tasks[id], task.type.isBackground, resourcesAvailable(for: task) else { return nil }
            return id
        }
        for id in backgroundIDs {
            // Earlier tasks in this batch may have acquired an overlapping
            // game lock since the initial queue scan.
            guard let task = tasks[id], resourcesAvailable(for: task) else { continue }
            // Do not let a long background download take resources needed by
            // a waiting foreground task while another foreground task runs.
            // Unrelated background work remains free to proceed.
            let keys = resourceKeys(for: task)
            let conflictsWithWaitingForeground = queue.contains { queuedID in
                guard let queued = tasks[queuedID], !queued.type.isBackground else { return false }
                return !keys.isDisjoint(with: resourceKeys(for: queued))
            }
            guard !conflictsWithWaitingForeground else { continue }
            queue.removeAll { $0 == id }
            activeBackground.insert(id)
            lockResources(for: task)
            let execution = Task { [weak self] in
                guard let self else { return }
                await self.run(taskID: id)
            }
            executionTasks[id] = execution
        }
    }

    internal func run(taskID: ScheduledTaskID) async {
        guard let task = tasks[taskID] else { return }
        let logContext = await gameLogContext(for: task)
        await GameLogContext.$current.withValue(logContext) {
            await runWithLogContext(taskID: taskID)
        }
    }

    private func runWithLogContext(taskID: ScheduledTaskID) async {
        guard var task = tasks[taskID] else { return }
        defer {
            if let finished = tasks[taskID], !recoveryHeldTasks.contains(taskID) {
                unlockResources(for: finished)
            }
            activeForeground.remove(taskID)
            activeBackground.remove(taskID)
            executionTasks.removeValue(forKey: taskID)
            wineSessionIDs.removeValue(forKey: taskID)
            launchCancellationRequests.remove(taskID)
            schedule()
        }
        guard task.state == .pending else { return }
        do {
            try Task.checkCancellation()
            task.state = .running
            task.startedAt = Date()
            task.phaseDescription = "开始执行"
            task.revision += 1
            try await commit(task)
            await recordTaskEvent(
                task,
                eventName: "task.running",
                phase: "running",
                result: "started",
                messageCode: "task.running"
            )

            switch task.type {
            case .gameInstall, .gameUpdate:
                try await runSophon(taskID: taskID, task: task)
            case .gamePredownload:
                try await runSophonPredownload(taskID: taskID, task: task)
            case .gameLaunch:
                try await phase(taskID, "正在检查游戏文件和权限", progress: nil)
                guard let gameID = task.gameId, let game = await gameRegistry.getGame(by: gameID) else { throw SchedulerError.invalidRequest(L10n.text("游戏不存在")) }
                guard let configuration = GameLaunchConfiguration(taskContext: task.context) else {
                    throw SchedulerError.invalidRequest(L10n.text("无法识别游戏启动配置"))
                }
                let launchResult = await launchOrchestrator.launch(game: game, configuration: configuration) { [weak self] fraction in
                    await self?.reportLaunchVerification(taskID, fraction: fraction)
                }
                switch launchResult {
                case .success: try await finish(taskID, state: .completed, outcome: "runningConfirmed", error: nil, recovery: nil, phase: "已确认游戏正在运行")
                case .failure(let error):
                    try await finishLaunchFailure(taskID: taskID, game: game, error: error)
                }

            case .integrityVerification, .gameRepair:
                try await runIntegrityTask(taskID: taskID, task: task)

            case .versionCheck:
                // context["fileVerification"] = "true" 时执行逐文件 MD5 校验
                //（设置页的"校验文件完整性"手动入口）。
                let deepVerification = task.context["fileVerification"] == "true"
                try await phase(taskID, deepVerification ? "正在校验游戏文件" : "正在检测版本", progress: nil)
                guard let gameID = task.gameId, let game = await gameRegistry.getGame(by: gameID), let versionChecker else { throw SchedulerError.invalidRequest(L10n.text("版本检查器未配置")) }
                let verificationProgress: (@Sendable (Double) async throws -> Void)?
                if deepVerification {
                    verificationProgress = { @Sendable [weak self] progress in
                        guard let self else { throw CancellationError() }
                        try await self.phase(taskID, "正在校验游戏文件", progress: progress)
                    }
                } else {
                    verificationProgress = nil
                }
                let result = try await versionChecker.checkVersion(
                    for: game, fileVerification: deepVerification, verificationProgress: verificationProgress
                )
                if deepVerification {
                    try await phase(taskID, "正在确认版本信息", progress: nil)
                }
                switch result.outcome {
                case .unknown:
                    let detail = result.conflictDetails.joined(separator: "\n")
                    try await finish(
                        taskID,
                        state: .failed,
                        outcome: result.outcome.rawValue,
                        error: detail.isEmpty ? L10n.text("无法确定游戏客户端的官方更新渠道，请重新定位游戏目录") : detail,
                        recovery: nil,
                        phase: "无法确定游戏客户端渠道"
                    )
                case .versionEvidenceConflict:
                    try await gameRegistry.recordMetadataFailure(
                        id: gameID,
                        detail: result.conflictDetails.joined(separator: "; "),
                        checkedLocation: result.checkedLocation
                    )
                    try await finish(
                        taskID,
                        state: .failed,
                        outcome: "versionEvidenceConflict",
                        error: result.conflictDetails.joined(separator: "; "),
                        recovery: L10n.text("确认同一游戏、渠道和 manifest 后重试"),
                        phase: "版本证据冲突，未改变游戏状态"
                    )
                case .current, .updateAvailable:
                    try await gameRegistry.commitVersionCheck(id: gameID, result: result)
                    try await finish(
                        taskID,
                        state: .completed,
                        outcome: result.updateAvailable ? "updateAvailable" : "upToDate",
                        error: nil,
                        recovery: nil,
                        phase: "版本检测完成"
                    )
                }

            case .solutionApply:
                try await phase(taskID, "正在检查兼容方案能力", progress: nil)
                guard let gameID = task.gameId, let solutionID = task.context["solutionId"], let game = await gameRegistry.getGame(by: gameID) else { throw SchedulerError.invalidRequest(L10n.text("方案任务参数无效")) }
                let application = try await solutionEngine.applySolution(solutionId: solutionID, for: game)
                try await gameRegistry.addSolutionApplication(id: gameID, application: application)
                try await finish(taskID, state: .completed, outcome: "solutionApplied", error: nil, recovery: nil, phase: "兼容方案已应用并验证")

            case .solutionRevert:
                try await phase(taskID, "正在恢复应用前状态", progress: nil)
                guard let gameID = task.gameId, let applicationID = task.context["applicationId"], let game = await gameRegistry.getGame(by: gameID), let application = game.solutionApplications.first(where: { $0.id == applicationID }) else { throw SchedulerError.invalidRequest(L10n.text("回滚任务参数无效")) }
                try await solutionEngine.rollbackSolution(application: application, game: game)
                try await gameRegistry.updateSolutionApplicationState(id: gameID, applicationId: applicationID, newState: .rolledBack)
                try await finish(taskID, state: .completed, outcome: "rolledBack", error: nil, recovery: nil, phase: "恢复已确认")

            case .wineRuntimeSetup:
                guard let manager = wineVersionManager else {
                    throw SchedulerError.invalidRequest(L10n.text("Wine 下载任务参数无效"))
                }
                let requestedTag = task.context["runtimeIdentity"] ?? WineVersionManager.fixedRuntimeTag
                if try await manager.setupExistingManagedRuntimeIfPresent(tagName: requestedTag) {
                    let experimental = WineRuntimeDescriptor.approved(tag: requestedTag)?.variant.isExperimental == true
                    try await phase(taskID, experimental ? "正在确认已有 ARM64 Wine" : "正在确认已有 MiPlay Wine", progress: nil)
                    try await finish(taskID, state: .completed,
                                     outcome: experimental ? "experimentalRuntimeReady" : "runtimePairReady",
                                     error: nil, recovery: nil,
                                     phase: experimental ? "ARM64 Wine 已就绪，游戏 prefix 会在首次启动时创建" : "Wine runtime 和共享 prefix 已就绪")
                } else {
                    try await phase(taskID, "正在读取 Wine 版本信息", progress: nil)
                    let version = try await manager.fetchAvailableVersions().first {
                        $0.tagName == requestedTag
                    }
                    guard let version else {
                        throw SchedulerError.invalidRequest(L10n.text("未找到 Wine 目录条目"))
                    }
                    let sessionID = UUID()
                    wineSessionIDs[taskID] = sessionID
                    var terminal = false
                    var recoveryDetail: String?
                    let stream = await manager.downloadAndInstall(version: version, taskID: sessionID)
                    for await downloadPhase in stream {
                        try Task.checkCancellation()
                        switch downloadPhase {
                        case .fetchingMetadata:
                            try await phase(taskID, "正在获取 Wine 版本信息", progress: nil)
                        case .downloading(let progress, let speed, let bytesReceived, let totalBytes):
                            try await phase(
                                taskID,
                                "正在下载 Wine",
                                progress: totalBytes > 0 ? progress : nil,
                                downloadProgress: TaskDownloadProgress(
                                    bytesReceived: bytesReceived,
                                    totalBytes: totalBytes,
                                    speed: speed
                                )
                            )
                        case .verifying:
                            try await phase(taskID, "正在校验下载归档", progress: nil)
                        case .extracting(let progress):
                            try await phase(taskID, "正在解压 Wine", progress: progress)
                        case .installing:
                            try await phase(taskID, "正在提交 Wine 安装", progress: nil)
                        case .installed:
                            try await phase(taskID, "Wine 文件已安装，正在确认记录", progress: nil)
                        case .completed:
                            terminal = true
                        case .cancelled:
                            throw CancellationError()
                        case .recoveryRequired(let detail):
                            recoveryDetail = detail
                        case .failed(let detail):
                            throw SchedulerError.invalidRequest(detail)
                        case .failedWithFailure(let failure):
                            if let statusCode = failure.statusCode {
                                throw SchedulerError.wineAssetHTTPFailure(
                                    statusCode: statusCode,
                                    detail: failure.localizedDescription
                                )
                            }
                            throw SchedulerError.invalidRequest(failure.localizedDescription)
                        }
                    }
                    if let recoveryDetail {
                        try await finish(taskID, state: .failed, outcome: nil, error: recoveryDetail, recovery: recoveryDetail, phase: "Wine 安装需要恢复")
                    } else if terminal {
                        let experimental = WineRuntimeDescriptor.approved(tag: requestedTag)?.variant.isExperimental == true
                        try await finish(taskID, state: .completed,
                                         outcome: experimental ? "experimentalRuntimeReady" : "runtimePairReady",
                                         error: nil, recovery: nil,
                                         phase: experimental ? "ARM64 Wine 已就绪，游戏 prefix 会在首次启动时创建" : "固定 Wine runtime 和共享 prefix 已就绪")
                    } else {
                        throw SchedulerError.invalidRequest(L10n.text("Wine 下载未产生完成事实"))
                    }
                }
            case .wineVersionDownload, .wineCatalogQuery:
                // These task names remain decodable for old task history only;
                // new callers must use the single WineRuntimeSetup task.
                throw SchedulerError.unsupported(task.type)
            case .backgroundMediaLoad:
                guard let gameID = task.gameId, let backgroundMediaService else {
                    throw SchedulerError.invalidRequest(L10n.text("背景素材服务未配置"))
                }
                try await phase(taskID, "正在加载背景素材", progress: nil)
                if task.context[ScheduledTask.firstRunMediaKey] == "true" {
                    await backgroundMediaService.loadMedia(for: gameID) { [weak self] transfer in
                        await self?.reportFirstRunMediaTransfer(transfer, taskID: taskID)
                    }
                } else {
                    await backgroundMediaService.loadMedia(for: gameID)
                }
                try Task.checkCancellation()
                switch await backgroundMediaService.getMediaState(for: gameID) {
                case .ready:
                    try await finish(
                        taskID,
                        state: .completed,
                        outcome: "mediaReady",
                        error: nil,
                        recovery: nil,
                        phase: "背景素材已就绪"
                    )
                case .failed(let detail):
                    try await finish(
                        taskID,
                        state: .failed,
                        outcome: nil,
                        error: detail,
                        recovery: L10n.text("检查网络或素材缓存后重试"),
                        phase: "背景素材加载失败"
                    )
                case .loading, .notLoaded:
                    try await finish(
                        taskID,
                        state: .failed,
                        outcome: nil,
                        error: L10n.text("背景素材未产生可确认结果"),
                        recovery: L10n.text("重试背景素材加载"),
                        phase: "背景素材状态未确认"
                    )
                }
            case .logExport:
                try await phase(taskID, "正在刷新日志缓冲", progress: nil)
                let content = try await logWriter.exportLogs()
                try Task.checkCancellation()
                logExportResults[taskID] = content
                try await finish(
                    taskID,
                    state: .completed,
                    outcome: content.isEmpty ? "empty" : "exported",
                    error: nil,
                    recovery: nil,
                    phase: content.isEmpty ? "没有可导出的日志" : "日志导出已完成"
                )
            }
        } catch is CancellationError {
            do {
                let isGameDownload = task.type == .gameInstall || task.type == .gameUpdate || task.type == .gamePredownload
                let isGameRecovery = task.type == .gameUpdate && task.context["recoveryOnly"] == "true"
                let isPredownload = task.type == .gamePredownload
                let resumeDescription = task.isClientConversion ? L10n.text("可在游戏设置中继续转换")
                    : (task.type == .gameUpdate ? L10n.text("可继续更新") : (task.type == .gameInstall ? L10n.text("可继续安装") : L10n.text("可继续下载")))
                let cancelledPhase: String
                if task.isClientConversion { cancelledPhase = "客户端转换已暂停" }
                else if task.type == .gameUpdate { cancelledPhase = "更新已暂停，可继续更新" }
                else if task.type == .gameInstall { cancelledPhase = "安装已暂停，可继续安装" }
                else if isPredownload { cancelledPhase = "预下载已暂停" }
                else { cancelledPhase = "已取消，清理已确认" }
                try await finish(taskID, state: .cancelled,
                                 outcome: isGameRecovery ? "recoveryInterrupted" : (isGameDownload ? "downloadInterrupted" : "cleanupVerified"),
                                 error: nil, recovery: isGameDownload ? resumeDescription : nil,
                                 phase: cancelledPhase)
            } catch {
                await publishPersistenceFailure(taskID: taskID, detail: error.localizedDescription)
            }
        } catch {
            do {
                let recovery: String
                if task.isClientConversion {
                    recovery = L10n.text("排除错误后，可在游戏设置中继续转换。")
                } else if task.type == .gameUpdate, let gameID = task.gameId {
                    let game = await gameRegistry.getGame(by: gameID)
                    recovery = game?.state == .gameUpdating
                        ? L10n.text("排除错误后可继续更新；更新完成前无法启动游戏。") : L10n.text("可继续更新")
                } else {
                    recovery = task.type == .gameInstall ? L10n.text("排除错误后可继续安装。") : L10n.text("检查失败事实后手动重试")
                }
                try await finish(taskID, state: .failed, outcome: nil, error: error.localizedDescription, recovery: recovery, phase: "任务未完成")
            } catch {
                await publishPersistenceFailure(taskID: taskID, detail: L10n.text("原始错误: %@; 结果持久化失败", String(describing: error.localizedDescription)))
            }
        }
    }

    private func finishLaunchFailure(taskID: ScheduledTaskID, game: Game, error: LaunchOrchestrator.LaunchError) async throws {
        if case .cancelled = error {
            try await finish(taskID, state: .cancelled, outcome: "cleanupVerified", error: nil, recovery: nil, phase: "已取消，清理已确认")
            return
        }
        switch try await recoverLaunchFiles(taskID: taskID, gameAtLaunch: game, error: error) {
        case .verified:
            try await finish(taskID, state: .completed, outcome: "filesVerified", error: nil, recovery: nil, phase: "完整性校验通过")
        case .repaired:
            try await finish(taskID, state: .completed, outcome: "filesRepaired", error: nil, recovery: nil, phase: "游戏文件已修复")
        case .failed(let detail):
            try await finish(taskID, state: .failed, outcome: LaunchRecoveryKind.gameFiles.rawValue, error: detail,
                             recovery: L10n.text("根据失败事实修复后重试"), phase: "启动未完成")
        case nil:
            try await finish(taskID, state: .failed, outcome: error.recoveryKind?.rawValue,
                             error: error.localizedDescription, recovery: L10n.text("根据失败事实修复后重试"), phase: "启动未完成")
        }
    }

    // A launch scan is not resumable across app sessions, so progress belongs
    // in the live snapshot. Do not rewrite AppData or race a terminal commit.
    private func reportLaunchVerification(_ id: ScheduledTaskID, fraction: Double?) {
        guard !Task.isCancelled, var task = tasks[id], task.state == .running else { return }
        task.phaseDescription = fraction == nil ? "正在启动…" : "正在校验游戏文件"
        task.progress = fraction
        task.revision += 1
        tasks[id] = task
        emit(task, persistence: .memoryOnly)
    }

    private func reportFirstRunMediaTransfer(_ transfer: NetworkDownloadProvider.DownloadProgress?,
                                             taskID: ScheduledTaskID) async {
        guard tasks[taskID]?.state == .running, !Task.isCancelled else { return }
        if let transfer {
            let details = TaskDownloadProgress(bytesReceived: transfer.bytesReceived, totalBytes: transfer.totalBytes,
                                               speed: transfer.speed, isTransferring: true)
            try? await phase(taskID, "正在下载背景素材",
                             progress: transfer.totalBytes > 0 ? transfer.fractionCompleted : nil, downloadProgress: details)
        } else {
            try? await phase(taskID, "正在加载背景素材", progress: nil)
        }
    }

    internal func phase(
        _ id: ScheduledTaskID,
        _ description: String,
        progress: Double?,
        downloadProgress: TaskDownloadProgress? = nil
    ) async throws {
        guard var task = tasks[id] else { throw SchedulerError.taskNotFound(id) }
        let previousDescription = task.phaseDescription
        let previousProgress = task.progress
        task.phaseDescription = description
        task.progress = progress
        if let downloadProgress {
            task.downloadProgress = downloadProgress
        } else if task.type == .gameInstall || task.type == .gameUpdate || task.type == .gamePredownload || task.type == .backgroundMediaLoad {
            // Sophon counts bytes per phase; a later file check or patch must
            // not inherit the previous transfer's completed byte counts.
            task.downloadProgress = nil
        } else if let previousDownloadProgress = task.downloadProgress {
            // Keep the completed transfer size visible while verification,
            // extraction, and installation continue. The speed is no longer
            // live once the download phase has ended.
            task.downloadProgress = TaskDownloadProgress(
                bytesReceived: previousDownloadProgress.bytesReceived,
                totalBytes: previousDownloadProgress.totalBytes,
                speed: 0
            )
        }
        task.revision += 1

        // 进度 tick 的落盘节流：下载/解压每秒会产出大量 tick，若每个 tick 都
        // `commit`（= 全量写一次 AppData），事件与进度会排在写盘后面，界面看起来
        // 卡住（用户实测：下载进度停在 5%，解压阶段完全不动）。
        // 内存状态与事件流每次 tick 都更新（界面即时）；预下载按 5 秒节流，
        // 其他任务保持 300ms。阶段切换和首次到达 0/1 时照常立即落盘。
        let isPredownload = task.type == .gamePredownload
        let isGameInstall = task.type == .gameInstall || task.type == .gameUpdate
        // Game scans report "x/y" on every tick. Treating each count as a new
        // phase rewrote the whole AppData twice a second and starved the scan.
        // Only a semantic phase change bypasses the throttle.
        let previousKey = Self.progressPhaseKey(previousDescription)
        let currentKey = Self.progressPhaseKey(description)
        let phaseChanged = previousKey != currentKey
        // Install/update progress is cosmetic: the per-file journal is the
        // durable source of truth. Persisting the full AppData every second
        // starved the actual file work, so keep it to a coarse checkpoint.
        let interval: Duration = isPredownload ? .seconds(5) : (isGameInstall ? .seconds(5) : .milliseconds(300))
        let progressPersistedRecently: Bool
        if let last = lastProgressPersistAt[id] {
            progressPersistedRecently = ContinuousClock.now - last < interval
        } else {
            progressPersistedRecently = false
        }
        let shouldPersist: Bool
        if isPredownload || (task.type == .backgroundMediaLoad && downloadProgress != nil) {
            shouldPersist = phaseChanged
                || (previousProgress == nil) != (progress == nil)
                || (previousProgress != progress && (progress == 0 || progress == 1))
                || !progressPersistedRecently
        } else {
            shouldPersist = phaseChanged
                || progress == nil || progress == 0 || progress == 1 || !progressPersistedRecently
        }
        if shouldPersist {
            // Progress ticks do not need the expensive post-write read-back;
            // phase changes and terminal results still verify.
            try await commit(task, verify: phaseChanged)
            lastProgressPersistAt[id] = ContinuousClock.now
        } else {
            tasks[id] = task
            emit(task, persistence: .memoryOnly)
        }
        await recordTaskEvent(
            task,
            eventName: "task.phase",
            phase: "phaseTransition",
            result: "inProgress",
            messageCode: "task.phase",
            fields: ["phaseDescription": task.phaseDescription]
        )
    }

    /// Digits in progress text are counters, not phase identity.
    private static func progressPhaseKey(_ description: String) -> String {
        String(description.map { $0.isNumber ? "#" : $0 })
    }

    internal func finish(
        _ id: ScheduledTaskID,
        state: ScheduledTaskState,
        outcome: String?,
        error: String?,
        recovery: String?,
        phase: String
    ) async throws {
        guard var task = tasks[id] else { throw SchedulerError.taskNotFound(id) }
        task.state = state
        task.endedAt = Date()
        task.phaseDescription = phase
        task.progress = state == .completed ? 1 : nil
        task.outcome = outcome
        task.error = error
        task.recovery = recovery
        task.revision += 1
        task.downloadProgress = nil
        try await commit(task)
        await recordTaskEvent(
            task,
            eventName: "task.terminal",
            phase: "terminal",
            result: state == .completed ? "completed" : state == .cancelled ? "cancelled" : "failed",
            errorCategory: state == .failed ? "unknown" : state == .cancelled ? "userCancelled" : "none",
            messageCode: "task.terminal"
        )
    }

}
