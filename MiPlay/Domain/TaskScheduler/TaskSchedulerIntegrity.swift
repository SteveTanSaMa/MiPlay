import Foundation

extension TaskScheduler {
    enum LaunchFileRecoveryOutcome {
        case verified, repaired, failed(String)
    }

    /// Recover only file damage from this launch. A failed repair cannot repeat
    /// automatically, and a successful repair never opens the game.
    internal func recoverLaunchFiles(taskID: ScheduledTaskID, gameAtLaunch: Game,
                                     error: LaunchOrchestrator.LaunchError) async throws -> LaunchFileRecoveryOutcome? {
        switch error {
        case .gameFiles:
            break
        case .validationFailed(let errors) where !errors.isEmpty && errors.allSatisfy(\.confirmsFileDamage):
            break
        default:
            return nil
        }

        let gameID = gameAtLaunch.id
        guard let game = await gameRegistry.getGame(by: gameID),
              let version = game.version, version == gameAtLaunch.version,
              let bookmark = game.location?.bookmarkData, bookmark == gameAtLaunch.location?.bookmarkData,
              [.installed, .launchFailed, .updateAvailable].contains(game.state),
              let startedAt = tasks[taskID]?.startedAt else { return nil }
        if launchCancellationRequests.contains(taskID) { throw CancellationError() }
        try Task.checkCancellation()

        let keys = repairResourceKeys(for: gameID)
        guard keys.isDisjoint(with: activeResources), !queue.contains(where: { id in
            guard let queued = tasks[id] else { return false }
            return !keys.isDisjoint(with: resourceKeys(for: queued))
        }) else { return nil }
        // Hold both resources until the launch's terminal result is committed.
        launchFileRecoveryTasks.insert(taskID)
        activeResources.formUnion(keys)

        do {
            let existingEvidence = game.lastIntegrity
            if (existingEvidence?.checkedAt ?? .distantPast) < startedAt || existingEvidence?.repairPaths(for: game).isEmpty != false {
                let scan = try await performIntegrity(taskID: taskID, game: game, repairContext: nil, automatic: true)
                if scan.passed { return .verified }
                guard scan.status == .failed, !scan.missingFiles.isEmpty || !scan.corruptedFiles.isEmpty else {
                    return .failed(scan.errors.first ?? L10n.text("无法校验游戏文件"))
                }
            }

            try Task.checkCancellation()
            guard let current = await gameRegistry.getGame(by: gameID), current.version == version,
                  current.location?.bookmarkData == bookmark,
                  let evidence = current.lastIntegrity, evidence.checkedAt >= startedAt,
                  let digest = evidence.locationDigest, !evidence.repairPaths(for: current).isEmpty else {
                return .failed(L10n.text("游戏版本或目录已变化，请重新校验"))
            }
            guard current.location?.scope == .readWrite else {
                return .failed(L10n.text("游戏目录没有写入授权"))
            }
            let result = try await performIntegrity(taskID: taskID, game: current,
                repairContext: ["repairVersion": version, "repairTarget": digest], automatic: true)
            return result.passed ? .repaired : .failed(result.errors.first ?? L10n.text("完整性校验未通过"))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return .failed(error.localizedDescription)
        }
    }

    /// Verification holds the bookmark for the entire scan. Recovery and repair
    /// also hold the installation and Wine leases through the final verification.
    internal func runIntegrityTask(taskID: ScheduledTaskID, task: ScheduledTask) async throws {
        guard let gameID = task.gameId, let game = await gameRegistry.getGame(by: gameID) else {
            throw SchedulerError.invalidRequest(L10n.text("游戏尚未定位，无法校验文件"))
        }
        let repair = task.type == .gameRepair
        let result = try await performIntegrity(taskID: taskID, game: game, repairContext: repair ? task.context : nil)
        let phase = result.passed ? (repair ? "游戏文件已修复" : "完整性校验通过") : "已取得完整性结果"
        try await finish(taskID, state: .completed, outcome: result.status.rawValue, error: nil, recovery: nil, phase: phase)
    }

    private func performIntegrity(taskID: ScheduledTaskID, game: Game, repairContext: [String: String]?,
                                  automatic: Bool = false) async throws -> FileIntegrityVerifier.VerificationResult {
        guard let location = game.location, location.bookmarkData != nil else {
            throw SchedulerError.invalidRequest(L10n.text("游戏尚未定位，无法校验文件"))
        }
        let gameID = game.id
        let repair = repairContext != nil
        let repository = gameRegistry.fileSystemRepository
        let original = try repository.acquireSecurityScopedAccess(location)
        defer { original.stop() }
        if original.resolvedLocation.requiresPersistenceUpdate(from: location) {
            try await gameRegistry.updateResolvedLocation(id: gameID, location: original.resolvedLocation)
        }
        var access = original
        var extraAccess: SecurityScopedAccess?
        defer { extraAccess?.stop() }
        // A read-only legacy bookmark may only be supplemented by a fresh
        // selection of this same physical directory. Never infer write access.
        if repair && location.scope != .readWrite {
            guard let raw = repairContext?["repairWriteBookmark"], let bookmark = Data(base64Encoded: raw) else {
                throw GameRegistry.RegistrationError.permissionRequired(L10n.text("游戏目录没有写入授权"))
            }
            let selected = try repository.acquireSecurityScopedAccess(GameLocation(
                gameID: gameID, bookmarkData: bookmark, lastKnownPath: nil, scope: .readWrite, resolutionState: .resolvable
            ))
            extraAccess = selected
            access = selected
        }

        let restoreGraphics = game.type != .honkaiStarRail && access.resolvedLocation.scope == .readWrite
            && (!LaunchCompatibilityEnvironment.pendingGameFileRestorations(gameType: game.type, gameDirectory: access.url).isEmpty
                || (game.type == .zenlessZoneZero && OptiScalerDeployment.pending(access.url)))
        if automatic && restoreGraphics {
            throw SchedulerError.recoveryRequired(L10n.text("游戏存在未完成的文件恢复，请先校验游戏文件"))
        }
        let willWrite = repair || restoreGraphics
        guard let directoryLease = try GameInstallationLease.acquireIfAvailable(at: access.url, access: willWrite ? .install : .play) else {
            throw SchedulerError.invalidRequest(L10n.text("安装目录正在使用，退出使用该目录的游戏后重试"))
        }
        defer { withExtendedLifetime(directoryLease) {} }
        guard directoryLease.matches(original.url) else {
            throw SchedulerError.invalidRequest(L10n.text("请选择当前游戏的安装目录"))
        }
        guard !FileManager.default.fileExists(atPath: access.url.appendingPathComponent(SophonInstaller.transactionDirectoryName).path) else {
            throw SchedulerError.recoveryRequired(L10n.text("游戏存在未完成的下载事务，请先恢复游戏文件"))
        }
        var gameLeases: [WineGameEnvironmentStorage.GameLease] = []
        defer { withExtendedLifetime(gameLeases) {} }

        var repairRequest: (version: String, paths: Set<String>)?
        if let repairContext {
            guard let version = game.version, let evidence = game.lastIntegrity,
                  repairContext["repairVersion"] == version, repairContext["repairTarget"] == evidence.locationDigest,
                  evidence.isCurrent(for: game), game.type.definition.contentCapabilities.sophonInstall else {
                throw SchedulerError.invalidRequest(L10n.text("游戏版本或目录已变化，请重新校验"))
            }
            let paths = evidence.repairPaths(for: game)
            guard !paths.isEmpty else { throw SchedulerError.invalidRequest(L10n.text("请先校验游戏文件")) }
            repairRequest = (version, paths)
        }

        if willWrite {
            let support = await repository.appSupportDirectory()
            let pending = await gameRegistry.pendingRecoveryRecords()
            for entry in await gameRegistry.getAllGames() {
                let sharesDirectory: Bool
                if entry.id == gameID { sharesDirectory = true }
                else if let other = entry.location, let scope = try? repository.acquireSecurityScopedAccess(other) {
                    sharesDirectory = directoryLease.matches(scope.url)
                    scope.stop()
                } else {
                    sharesDirectory = entry.installPath.map { directoryLease.matches(URL(fileURLWithPath: $0)) } ?? false
                }
                guard sharesDirectory else { continue }
                guard entry.state == .installed || entry.state == .launchFailed || entry.state == .updateAvailable,
                      let gameLease = try WineGameEnvironmentStorage.GameLease.acquireIfAvailable(gameID: entry.id, support: support) else {
                    throw SchedulerError.invalidRequest(L10n.text("请退出游戏后再修复文件"))
                }
                gameLeases.append(gameLease)
                if let record = pending.first(where: { $0.gameID == entry.id || LaunchOrchestrator.recoveryBlocksLaunch($0, gameID: entry.id) }) {
                    throw SchedulerError.recoveryRequired(record.detail)
                }
                try await launchOrchestrator.confirmGameStoppedForUpdate(gameID: entry.id)
            }
            try Task.checkCancellation()
        }

        let restored: Set<String>
        if restoreGraphics {
            restored = try LaunchCompatibilityEnvironment.restoreGameFilePathsBeforeVerification(
                gameType: game.type, gameDirectory: access.url
            )
        } else {
            restored = []
        }
        if let repairRequest {
            let remaining = repairRequest.paths.subtracting(restored)
            try await phase(taskID, "正在修复游戏文件", progress: nil)
            if automatic {
                guard let current = await gameRegistry.getGame(by: gameID), current.version == game.version,
                      current.location?.scope == .readWrite, current.location?.bookmarkData == location.bookmarkData,
                      current.lastIntegrity == game.lastIntegrity else {
                    throw SchedulerError.invalidRequest(L10n.text("游戏版本或目录已变化，请重新校验"))
                }
            }
            try Task.checkCancellation()
            if !remaining.isEmpty {
                let region = try sophonRegion(for: game, context: repairContext ?? [:], directory: access.url)
                _ = try await SophonInstaller(session: sophonSession).repair(game: game.type, region: region, destination: access.url,
                    expectedVersion: repairRequest.version, paths: remaining, holding: directoryLease) { [weak self] tick in
                        await self?.reportIntegrityProgress(taskID, phase: "正在修复游戏文件", fraction: tick.fractionCompleted)
                    }
            }
        }

        try Task.checkCancellation()
        let verificationPhase = automatic ? "正在校验或修复文件" : "正在校验游戏文件"
        try await phase(taskID, verificationPhase, progress: nil)
        // A receipt is bound to the manifest digests and file metadata. A
        // manual check reuses it too; otherwise every check rereads the whole
        // installation even when nothing changed.
        let result = try await integrityVerifier.verify(gameType: game.type, installPath: access.url.path,
            expectedVersion: game.version, forceFullScan: false) { [weak self] progress in
            await self?.reportIntegrityProgress(taskID, phase: verificationPhase, fraction: progress)
        }
        try Task.checkCancellation()
        guard directoryLease.matches(access.url) else {
            throw SchedulerError.invalidRequest(L10n.text("修复期间文件或安装目录已变化，请重新校验"))
        }
        if automatic, result.passed, game.type.firstExistingExecutable(at: access.url.path) == nil {
            throw SchedulerError.invalidRequest(L10n.text("未找到游戏可执行文件"))
        }
        try await gameRegistry.updateIntegrity(id: gameID, result: result, version: game.version, location: original.resolvedLocation)
        return result
    }

    private func reportIntegrityProgress(_ id: ScheduledTaskID, phase: String, fraction: Double?) {
        guard !Task.isCancelled, var task = tasks[id], task.state == .running, task.phaseDescription == phase,
              task.progress != fraction else { return }
        task.progress = fraction
        task.revision += 1
        tasks[id] = task
        emit(task, persistence: .memoryOnly)
    }
}
