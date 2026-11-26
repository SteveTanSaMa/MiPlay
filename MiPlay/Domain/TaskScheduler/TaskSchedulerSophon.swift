import Foundation

extension TaskScheduler {
    /// Predownload owns only the verified cache. In particular it must never
    /// invoke recovery or transition the installed game's business state.
    internal func runSophonPredownload(taskID: ScheduledTaskID, task: ScheduledTask) async throws {
        guard let gameID = task.gameId, let game = await gameRegistry.getGame(by: gameID) else {
            throw SchedulerError.invalidRequest(L10n.text("游戏不存在"))
        }
        guard game.type.definition.contentCapabilities.sophonPredownload else {
            throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持预下载"))
        }
        guard game.state == .installed || game.state == .updateAvailable || game.state == .launchFailed || game.state == .running || game.state == .launching else {
            throw SchedulerError.invalidRequest(L10n.text("请先定位游戏并完成当前操作，再进行预下载"))
        }
        guard let expectedVersion = task.context["predownloadVersion"], !expectedVersion.isEmpty else {
            throw SchedulerError.invalidRequest(L10n.text("预下载目标版本无效，请重新检查"))
        }
        guard let location = game.location, location.bookmarkData != nil, location.scope == .readWrite else {
            throw SchedulerError.invalidRequest(L10n.text("游戏目录没有写入授权"))
        }
        // Bind every queued predownload to the directory the user selected.
        // A later re-location must not silently redirect a pending download.
        guard let rawTarget = task.context["predownloadLocationBookmark"],
              let targetBookmark = Data(base64Encoded: rawTarget), !targetBookmark.isEmpty,
              targetBookmark == location.bookmarkData else {
            throw SchedulerError.invalidRequest(L10n.text("预下载目录授权已变化，请重新选择预下载"))
        }
        let confirmedMainland = task.context["confirmedMainland"] == "true"
        if confirmedMainland {
            guard let raw = task.context["confirmedLocationBookmark"],
                  let confirmedBookmark = Data(base64Encoded: raw), confirmedBookmark == location.bookmarkData else {
                throw SchedulerError.invalidRequest(L10n.text("确认后的游戏目录已变化，请重新确认国服客户端"))
            }
        }
        let repository = gameRegistry.fileSystemRepository
        let access = try repository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        let installer = SophonInstaller(session: sophonSession)
        let directoryLock = try await installer.acquireExclusiveAccess(destination: access.url)
        defer { directoryLock.release() }
        if access.resolvedLocation.requiresPersistenceUpdate(from: location) {
            try await gameRegistry.updateResolvedLocation(id: gameID, location: access.resolvedLocation)
        }
        guard !(await installer.hasPendingTransaction(destination: access.url)) else {
            throw SchedulerError.recoveryRequired(L10n.text("游戏存在未完成的下载事务，请先恢复游戏文件"))
        }
        let result = try await installer.preDownload(
            game: game.type, destination: access.url, confirmedMainland: confirmedMainland,
            expectedVersion: expectedVersion, holding: directoryLock
        ) { [weak self] progress in
            guard let self else { return }
            await self.reportSophonProgress(progress, taskID: taskID)
        }
        try Task.checkCancellation()
        guard result.version == expectedVersion else {
            throw SchedulerError.invalidRequest(L10n.text("预下载版本发生变化，请重新检查"))
        }
        try await finish(taskID, state: .completed, outcome: "gamePredownloaded", error: nil,
                         recovery: nil, phase: L10n.text("预下载完成（%@）", String(describing: result.version)))
    }

    /// Keep the selected directory's scope and the per-game resource locks for
    /// the whole download, verification, commit and registration operation.
    internal func runSophon(taskID: ScheduledTaskID, task: ScheduledTask) async throws {
        guard let gameID = task.gameId, let game = await gameRegistry.getGame(by: gameID) else {
            throw SchedulerError.invalidRequest(L10n.text("游戏不存在"))
        }
        let isInstall = task.type == .gameInstall
        let recoveryOnly = !isInstall && task.context["recoveryOnly"] == "true"
        if recoveryOnly && game.state != .gameUpdating {
            throw SchedulerError.invalidRequest(L10n.text("游戏没有需要恢复的下载事务"))
        }
        if isInstall {
            guard game.state == .notInstalled else { throw SchedulerError.invalidRequest(L10n.text("游戏已定位，请使用更新")) }
        } else {
            guard game.state == .installed || game.state == .updateAvailable || game.state == .launchFailed || game.state == .gameUpdating || game.state == .launching || game.state == .running else {
                throw SchedulerError.invalidRequest(L10n.text("游戏正在运行或尚未定位，无法更新"))
            }
        }
        let location: GameLocation
        if isInstall {
            guard let raw = task.context["installBookmark"], let bookmark = Data(base64Encoded: raw) else {
                throw SchedulerError.invalidRequest(L10n.text("安装目录缺少授权"))
            }
            location = GameLocation(gameID: gameID, bookmarkData: bookmark,
                                    lastKnownPath: task.context["installPath"], scope: .readWrite,
                                    resolutionState: .resolvable)
        } else {
            guard let existing = game.location, existing.bookmarkData != nil, existing.scope == .readWrite else {
                throw SchedulerError.invalidRequest(L10n.text("游戏目录没有写入授权"))
            }
            guard recoveryOnly || GameFileSystemRepository.matchesUpdateDownloadTarget(task.context, location: existing, using: gameRegistry.fileSystemRepository) else {
                throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
            }
            if task.context["confirmedMainland"] == "true" {
                guard let raw = task.context["confirmedLocationBookmark"],
                      let confirmedBookmark = Data(base64Encoded: raw),
                      confirmedBookmark == existing.bookmarkData else {
                    throw SchedulerError.invalidRequest(L10n.text("确认后的游戏目录已变化，请重新确认国服客户端"))
                }
            }
            location = existing
        }
        let repository = gameRegistry.fileSystemRepository
        let access = try repository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        let installer = SophonInstaller(session: sophonSession)
        let directoryLock = try await installer.acquireExclusiveAccess(destination: access.url)
        defer { directoryLock.release() }
        // A first install can write directly into its target. A registered
        // game, including one in another MiPlay process, may refer to the
        // same directory under a different path or game ID.
        let initialInstallLease = isInstall ? try GameInstallationLease.acquireIfAvailable(at: access.url, access: .install) : nil
        guard !isInstall || initialInstallLease != nil else {
            throw SchedulerError.invalidRequest(L10n.text("安装目录正在使用，退出使用该目录的游戏后重试"))
        }
        defer { withExtendedLifetime(initialInstallLease) {} }
        if !isInstall, access.resolvedLocation.requiresPersistenceUpdate(from: location) {
            try await gameRegistry.updateResolvedLocation(id: gameID, location: access.resolvedLocation)
        }
        let pendingTransaction = await installer.hasPendingTransaction(destination: access.url)
        var preparedVersion: String?
        var gameLease: UpdateInstallationAccess?
        defer { withExtendedLifetime(gameLease) {} }
        if !isInstall {
            if !pendingTransaction && !recoveryOnly {
                let prepared = try await installer.downloadUpdate(game: game.type, destination: access.url,
                                                                  confirmedMainland: task.context["confirmedMainland"] == "true",
                                                                  holding: directoryLock) { [weak self] progress in
                    await self?.reportSophonProgress(progress, taskID: taskID)
                }
                preparedVersion = prepared.version
            }
            let lease = try await acquireUpdateInstallationAccess(taskID: taskID, gameID: gameID,
                                                                   location: access.resolvedLocation, directory: access.url,
                                                                   didDownload: preparedVersion != nil)
            gameLease = lease
            try await gameRegistry.beginInstallingUpdate(id: gameID, holding: lease.directory)
        }
        var recoveredInstall: SophonInstallResult?
        var resumesForwardUpdate = false
        if pendingTransaction {
            resumesForwardUpdate = try await installer.hasResumableUpdate(destination: access.url, game: game.type)
            guard !isInstall || !resumesForwardUpdate else {
                throw SchedulerError.invalidRequest(L10n.text("所选目录存在未完成的更新，请先定位该游戏并继续更新"))
            }
            try await phase(taskID, resumesForwardUpdate ? "正在继续上次中断的更新" : "正在恢复上次中断的下载", progress: nil)
            recoveredInstall = try await installer.recover(destination: access.url, game: game.type, holding: directoryLock)
            if resumesForwardUpdate, let completed = recoveredInstall {
                try await finishSophon(taskID: taskID, game: game, isInstall: false, directory: access.url, result: completed, installer: installer, holding: directoryLock)
                return
            }
            if let completed = recoveredInstall, isInstall {
                try await finishSophon(taskID: taskID, game: game, isInstall: true, directory: access.url, result: completed, installer: installer, holding: directoryLock)
                return
            }
        }
        if recoveryOnly && !resumesForwardUpdate {
            // A crash may occur after the transaction was recovered but before
            // the registry state was saved. Re-check the authorized directory
            // and complete that state change without fetching any new files.
            guard !(await installer.hasPendingTransaction(destination: access.url)) else {
                throw SchedulerError.recoveryRequired(L10n.text("下载事务尚未恢复，请保留游戏目录并重试"))
            }
            if let completed = recoveredInstall {
                try await gameRegistry.updateGameVersion(id: gameID, version: completed.version)
            }
            let isInstalled = game.type.firstExistingExecutable(at: access.url.path) != nil
            try await gameRegistry.transitionGame(id: gameID, to: isInstalled ? .installed : .notInstalled)
            if recoveredInstall != nil {
                try await installer.finalizeCommittedInstall(destination: access.url, game: game.type, holding: directoryLock)
            }
            try await finish(taskID, state: .completed, outcome: "gameRecovered", error: nil,
                             recovery: nil, phase: isInstalled ? "游戏文件已恢复" : "未完成的安装已回滚")
            return
        }
        guard (recoveryOnly && resumesForwardUpdate) || (isInstall ? game.type.definition.contentCapabilities.sophonInstall
                        : game.type.definition.contentCapabilities.sophonUpdate) else {
            throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持该下载操作"))
        }
        let result: SophonInstallResult
        do {
            let mode: SophonInstallMode = isInstall ? .install :
                (task.context["confirmedMainland"] == "true" ? .updateConfirmedMainland : .update)
            result = try await installer.run(game: game.type, destination: access.url,
                                             mode: mode, holding: directoryLock, expectedUpdateVersion: preparedVersion) { [weak self] progress in
                guard let self else { return }
                await self.reportSophonProgress(progress, taskID: taskID)
            }
        } catch {
            // A forward update keeps its journal and mixed-version state until
            // it is resumed. Only a completed rollback can release this state.
            if !isInstall, !(await installer.hasPendingTransaction(destination: access.url)) {
                try await gameRegistry.transitionGame(id: gameID, to: .updateAvailable)
            }
            throw error
        }
        try await finishSophon(taskID: taskID, game: game, isInstall: isInstall, directory: access.url, result: result, installer: installer, holding: directoryLock)
    }

    /// An update may read the live tree while filling its private cache.
    /// From the first journal write until registration, it also owns the
    /// scheduler lifecycle key and the same OS lease as the Wine session.
    internal struct UpdateInstallationAccess: Sendable {
        let game: WineGameEnvironmentStorage.GameLease
        let directory: GameInstallationLease
    }

    internal func acquireUpdateInstallationAccess(taskID: ScheduledTaskID, gameID: String, location: GameLocation, directory: URL,
                                                  didDownload: Bool) async throws -> UpdateInstallationAccess {
        let lifecycle = "game:\(gameID):lifecycle"
        let support = await gameRegistry.fileSystemRepository.appSupportDirectory()
        try await checkUpdateSessionRecovery([gameID])
        guard let original = location.bookmarkData else { throw SchedulerError.invalidRequest(L10n.text("游戏目录没有写入授权")) }
        let target = ["updateLocationBookmark": original.base64EncodedString()]
        var reportedWait = false
        var nextRecoveryCheck = ContinuousClock.now + .seconds(10)
        while true {
            try Task.checkCancellation()
            guard let game = await gameRegistry.getGame(by: gameID), let current = game.location,
                  current.bookmarkData == original || GameFileSystemRepository.matchesUpdateDownloadTarget(target, location: current, using: gameRegistry.fileSystemRepository) else {
                throw SchedulerError.invalidRequest(L10n.text("确认后的游戏目录已变化，请重新确认国服客户端"))
            }
            if game.state != .launching && game.state != .running && !activeResources.contains(lifecycle),
               let directoryLease = try GameInstallationLease.acquireIfAvailable(at: directory, access: .install),
               let lease = try WineGameEnvironmentStorage.GameLease.acquireIfAvailable(gameID: gameID, support: support) {
                // No suspension between the eligibility check and assignment:
                // a concurrently enqueued launcher cannot start in this gap.
                activeResources.insert(lifecycle)
                applyingUpdates.insert(taskID)
                var affected: Set<String> = [gameID]
                for other in await gameRegistry.getAllGames() where other.id != gameID {
                    if let location = other.location, let access = try? gameRegistry.fileSystemRepository.acquireSecurityScopedAccess(location) {
                        if directoryLease.matches(access.url) { affected.insert(other.id) }
                        access.stop()
                    } else if let path = other.location?.lastKnownPath, directoryLease.matches(URL(fileURLWithPath: path)) {
                        affected.insert(other.id)
                    }
                }
                try await checkUpdateSessionRecovery(affected)
                do {
                    for id in affected { try await launchOrchestrator.confirmGameStoppedForUpdate(gameID: id) }
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
                try Task.checkCancellation()
                return UpdateInstallationAccess(game: lease, directory: directoryLease)
            }
            if !reportedWait {
                let phaseText = didDownload ? ScheduledTask.sophonWaitingForGameExitPhaseDescription : "等待游戏退出后安装"
                try await phase(taskID, phaseText, progress: didDownload ? 1 : nil)
                reportedWait = true
            }
            if ContinuousClock.now >= nextRecoveryCheck {
                // Exit or Wine cleanup may fail after the wait has begun.
                try await checkUpdateSessionRecovery([gameID])
                nextRecoveryCheck = ContinuousClock.now + .seconds(10)
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func checkUpdateSessionRecovery(_ gameIDs: Set<String>) async throws {
        let pending = await gameRegistry.pendingRecoveryRecords()
        if let record = pending.first(where: { record in
            gameIDs.contains { record.gameID == $0 || LaunchOrchestrator.recoveryBlocksLaunch(record, gameID: $0) }
        }) {
            throw SchedulerError.recoveryRequired(record.detail)
        }
    }

    private func reportSophonProgress(_ progress: SophonProgress, taskID: ScheduledTaskID) async {
        if progress.message == ScheduledTask.sophonCommitPhaseDescription,
           var task = tasks[taskID], task.phaseDescription != progress.message {
            // Publish the cancellation boundary before awaiting persistence.
            // Even if that write fails, a concurrent cancellation must not
            // interrupt a commit that has already begun.
            task.phaseDescription = progress.message
            task.progress = progress.fractionCompleted
            task.revision += 1
            tasks[taskID] = task
            emit(task, persistence: .memoryOnly)
        }
        let download = progress.bytesTotal.map {
            TaskDownloadProgress(bytesReceived: progress.bytesCompleted, totalBytes: $0, speed: 0,
                                 isTransferring: progress.isTransferring)
        }
        try? await phase(taskID, progress.message, progress: progress.fractionCompleted, downloadProgress: download)
    }

    private func finishSophon(taskID: ScheduledTaskID, game: Game, isInstall: Bool,
                              directory: URL, result: SophonInstallResult, installer: SophonInstaller,
                              holding directoryLock: SophonDirectoryLock) async throws {
        if isInstall {
            do {
                _ = try await gameRegistry.locateGame(type: game.type, selectedURL: directory, installedVersion: result.version)
            } catch {
                throw SchedulerError.recoveryRequired(L10n.text("游戏文件已下载，但目录登记失败。请在主窗口定位该目录：%@", String(describing: error.localizedDescription)))
            }
        }
        if !isInstall {
            try await gameRegistry.updateGameVersion(id: game.id, version: result.version)
            try await gameRegistry.transitionGame(id: game.id, to: .installed)
            do {
                let cleanupWarnings = try await installer.finalizeCommittedUpdate(destination: directory, game: game.type, holding: directoryLock)
                for warning in cleanupWarnings {
                    await logWriter.warning(warning, module: "SophonInstaller")
                }
            } catch {
                // A retained receipt must continue to block launch and expose
                // the resume action if final cleanup could not be confirmed.
                try? await gameRegistry.transitionGame(id: game.id, to: .gameUpdating)
                throw error
            }
        } else {
            try await installer.finalizeCommittedInstall(destination: directory, game: game.type, holding: directoryLock)
        }
        let isRecovery = tasks[taskID]?.context["recoveryOnly"] == "true"
        try await finish(taskID, state: .completed, outcome: isInstall ? "gameInstalled" : (isRecovery ? "gameRecovered" : "gameUpdated"),
                         error: nil, recovery: nil, phase: isInstall ? "游戏安装已完成" : "游戏更新已完成")
    }

}
