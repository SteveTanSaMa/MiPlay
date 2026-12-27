// GameRegistryState.swift
// MiPlay

import Foundation

// Source: Architecture Design -> GameRegistry -> business state and facts
extension GameRegistry {
    // MARK: - Business state and facts

    @discardableResult
    public func transitionGame(id: String, to newState: GameBusinessState, environmentScope: String? = nil) async throws -> Game {
        try await transitionGame(id: id, to: newState, environmentScope: environmentScope, holding: nil)
    }

    internal func beginGameLaunch(id: String, holding lease: GameInstallationLease) async throws -> Game {
        try await transitionGame(id: id, to: .launching, environmentScope: "perGame", holding: lease)
    }

    private func transitionGame(id: String, to newState: GameBusinessState,
                                environmentScope: String?, holding lease: GameInstallationLease?) async throws -> Game {
        if newState == .launching || newState == .running {
            let pending = await pendingRecoveryRecords(gameID: id)
            if let recovery = pending.first {
                throw RegistrationError.recoveryRequired(
                    L10n.text("游戏存在未完成恢复事实: %@", String(describing: recovery.detail))
                )
            }
        }
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw RegistrationError.gameNotFound(id) }
        let old = games[index]
        if newState == .launching || newState == .running {
            guard let location = old.location,
                  location.bookmarkData != nil,
                  location.resolutionState == .resolvable || location.resolutionState == .stale else {
                throw RegistrationError.permissionRequired(L10n.text("游戏目录授权尚未确认"))
            }
            if let lease {
                let access: SecurityScopedAccess
                do { access = try fileSystemRepository.acquireSecurityScopedAccess(location) }
                catch { throw RegistrationError.permissionRequired(error.localizedDescription) }
                defer { access.stop() }
                guard lease.matches(access.url) else {
                    throw RegistrationError.permissionRequired(L10n.text("游戏目录授权尚未确认"))
                }
            }
        }
        let result = try stateMachine.transition(from: old.state, to: newState)
        games[index].state = result
        do {
            if newState == .launching {
                let snapshot = games
                try await persistenceStore.updateAppData { data in
                    data.games = snapshot
                    // Missing scope is deliberately legacy, even if an older
                    // isolated launch left metadata for this game behind.
                    data.wineLaunchScopes[id] = environmentScope
                }
            } else {
                try await persistLibrary()
            }
        }
        catch { games[index] = old; throw error }
        emit(games[index])
        return old
    }

    internal func beginInstallingUpdate(id: String, holding lease: GameInstallationLease) async throws {
        guard let game = games.first(where: { $0.id == id }), let location = game.location else {
            throw RegistrationError.gameNotFound(id)
        }
        guard location.scope == .readWrite else {
            throw RegistrationError.permissionRequired(L10n.text("游戏目录没有写入授权"))
        }
        let access = try fileSystemRepository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        guard lease.matches(access.url) else {
            throw RegistrationError.permissionRequired(L10n.text("确认后的游戏目录已变化，请重新确认国服客户端"))
        }
        if game.state != .gameUpdating { try await transitionGame(id: id, to: .gameUpdating) }
    }

    /// The installer has committed the target files. Publish the new client
    /// identity under the same authorization before removing its receipt.
    @discardableResult
    internal func commitClientConversion(id: String, from source: GameClientRegion, to target: GameClientRegion,
                                         version: String, location: GameLocation) async throws -> Game {
        guard let index = games.firstIndex(where: { $0.id == id }) else {
            throw RegistrationError.gameNotFound(id)
        }
        let previous = games[index]
        let idempotent = previous.clientRegion == target && previous.version == version
            && [.gameUpdating, .installed].contains(previous.state)
        let hasSource = previous.clientRegion == source || (previous.clientRegion == .unknown && source == .cn)
        guard source != target, previous.type.canConvertClient(to: source), previous.type.canConvertClient(to: target),
              location.scope == .readWrite,
              (previous.state == .gameUpdating && (hasSource || previous.clientRegion == target)) || idempotent else {
            throw RegistrationError.recoveryRequired(L10n.text("当前安装与区服转换任务不匹配"))
        }
        try validateCheckedLocation(location, for: previous)
        let access = try fileSystemRepository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        let evidence = GameClientRegion.inspect(previous.type, at: access.url.resolvingSymlinksInPath())
        guard evidence.region == target, evidence.installedVersion == version else {
            throw RegistrationError.recoveryRequired(L10n.text("当前安装与区服转换任务不匹配"))
        }
        if idempotent { return previous }

        var updated = previous
        updated.activateClient(at: location, region: target, installedVersion: version, recovering: true)
        games[index] = updated
        do {
            try await persistLibrary(resolvingBookmarkRecoveryFor: id, resolvingMetadataRecovery: true)
        } catch {
            if let index = games.firstIndex(where: { $0.id == id }) { games[index] = previous }
            throw error
        }
        emit(updated)
        return updated
    }

    public func updateLastLaunchDate(id: String, date: Date) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw RegistrationError.gameNotFound(id) }
        let old = games[index]
        games[index].lastLaunchDate = date
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    /// Commits the running transition and launch timestamp together. This is the
    /// business commit point used after ProcessManager health confirmation.
    public func recordLaunchConfirmed(id: String, date: Date) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw RegistrationError.gameNotFound(id) }
        let old = games[index]
        let nextState = try stateMachine.transition(from: old.state, to: .running)
        games[index].state = nextState
        games[index].lastLaunchDate = date
        games[index].clearLaunchFailure()
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    /// Retains a bounded, user-readable launch diagnostic.
    public func recordLaunchFailure(id: String, detail: String, recoveryKind: LaunchRecoveryKind? = nil) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else {
            throw RegistrationError.gameNotFound(id)
        }
        let old = games[index]
        games[index].lastLaunchFailure = detail
        games[index].lastLaunchRecoveryKind = recoveryKind
        do {
            try await persistLibrary()
        } catch {
            games[index] = old
            throw error
        }
        emit(games[index])
    }

    /// Complete an abandoned launch only after the caller has confirmed that
    /// the session's processes and temporary changes have been cleaned up.
    internal func finishAbortedLaunch(startingFrom original: Game, enteredLaunching: Bool,
                                      detail: String? = nil, recoveryKind: LaunchRecoveryKind? = nil) async throws {
        guard let index = games.firstIndex(where: { $0.id == original.id }) else {
            throw RegistrationError.gameNotFound(original.id)
        }
        let old = games[index]
        guard Self.sameLaunchInstallation(old, original) else {
            if enteredLaunching, old.state == .launching {
                throw RegistrationError.recoveryRequired(L10n.text("游戏状态已变化，请重新选择操作。"))
            }
            return
        }
        if enteredLaunching, old.state == .launching {
            let target = Self.abortedLaunchTarget(current: old, original: original)
            games[index].state = try stateMachine.transition(from: old.state, to: target)
        }
        if let detail, old.state != .running, old.state != .gameUpdating {
            games[index].lastLaunchFailure = detail
            games[index].lastLaunchRecoveryKind = recoveryKind
        } else if old.state == games[index].state {
            return
        }
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    internal nonisolated static func abortedLaunchTarget(current: Game, original: Game) -> GameBusinessState {
        guard sameLaunchInstallation(current, original) else { return .installed }
        if original.state == .updateAvailable, !keepsKnownUpdate(current, startingFrom: original) { return .installed }
        return original.state
    }

    internal nonisolated static func keepsKnownUpdate(_ game: Game, startingFrom original: Game?) -> Bool {
        guard let original, original.state == .updateAvailable,
              sameLaunchInstallation(game, original), game.version == original.version,
              game.metadataFailure == original.metadataFailure else { return false }
        if game.lastMetadata == original.lastMetadata { return true }
        guard let metadata = game.lastMetadata, metadata.outcome == .updateAvailable,
              metadata.locationRevision == game.location?.bookmarkVersion,
              metadata.localEvidence.gameVersion == game.version else { return false }
        return metadata.conflictDetails.isEmpty
    }

    internal nonisolated static func sameLaunchInstallation(_ current: Game, _ original: Game) -> Bool {
        guard current.id == original.id else { return false }
        switch (current.location, original.location) {
        case (nil, nil): return true
        case (let current?, let original?):
            guard current.gameID == original.gameID else { return false }
            if let bookmark = current.bookmarkData, bookmark == original.bookmarkData { return true }
            // A stale bookmark can be renewed during launch. Its registered
            // path remains usable as the identity of the registration.
            return current.lastKnownPath != nil && current.lastKnownPath == original.lastKnownPath
        default: return false
        }
    }

    public func updateGameVersion(id: String, version: String) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw RegistrationError.gameNotFound(id) }
        let old = games[index]
        games[index].version = version
        if old.version != version { games[index].clearLaunchFailure() }
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    /// Commits a version-check result and its evidence as one business write.
    /// A conflict is never promoted to the trusted metadata snapshot.
    public func commitVersionCheck(
        id: String,
        result: VersionChecker.VersionCheckResult
    ) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else {
            throw RegistrationError.gameNotFound(id)
        }
        guard result.outcome == .current || result.outcome == .updateAvailable,
              let currentVersion = result.currentVersion else {
            throw RegistrationError.recoveryRequired(L10n.text("版本证据冲突不能提交为可信状态"))
        }
        let old = games[index]
        try validateCheckedLocation(result.checkedLocation, for: old)
        if result.detectedRegion != .unknown { games[index].clientRegion = result.detectedRegion }
        let metadata = GameMetadata(
            gameID: id,
            latestVersion: result.latestVersion,
            outcome: result.outcome,
            localEvidence: result.localEvidence,
            conflictDetails: result.conflictDetails
        )
        games[index].lastMetadata = metadata
        games[index].metadataFailure = nil
        games[index].version = currentVersion
        if let previousVersion = old.version, previousVersion != currentVersion { games[index].clearLaunchFailure() }
        if result.updateAvailable,
           games[index].state == .installed || games[index].state == .launchFailed {
            games[index].state = try stateMachine.transition(from: games[index].state, to: .updateAvailable)
        } else if !result.updateAvailable, games[index].state == .updateAvailable {
            games[index].state = try stateMachine.transition(from: games[index].state, to: .installed)
        }
        do {
            try await persistLibrary()
        } catch {
            games[index] = old
            throw error
        }
        emit(games[index])
    }

    /// Keeps the last trusted metadata while recording a durable conflict fact.
    public func recordMetadataFailure(id: String, detail: String, checkedLocation: GameLocation? = nil) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else {
            throw RegistrationError.gameNotFound(id)
        }
        let old = games[index]
        try validateCheckedLocation(checkedLocation, for: old)
        games[index].metadataFailure = detail
        do {
            let gamesSnapshot = games
            try await persistenceStore.updateAppData { appData in
                appData.games = gamesSnapshot
                appData.recoveryRecords.append(RecoveryRecord(
                    kind: "metadata",
                    gameID: id,
                    phase: "evidenceConflict",
                    detail: detail
                ))
            }
        } catch {
            games[index] = old
            throw RegistrationError.persistenceFailed(error.localizedDescription)
        }
        emit(games[index])
    }

    private func validateCheckedLocation(_ checkedLocation: GameLocation?, for game: Game) throws {
        guard let checkedLocation else { return }
        guard let registered = game.location, checkedLocation.gameID == game.id,
              checkedLocation.bookmarkData == registered.bookmarkData,
              checkedLocation.bookmarkVersion == registered.bookmarkVersion,
              checkedLocation.lastKnownPath == registered.lastKnownPath else {
            throw RegistrationError.recoveryRequired(L10n.text("选择目录期间游戏状态或授权发生变化，请重试"))
        }
    }

    /// Archives a real integrity result. Unsupported and failed results are facts,
    /// but neither is allowed to promote the Game to a ready state.
    public func updateIntegrity(id: String, result: FileIntegrityVerifier.VerificationResult,
                                version: String?, location: GameLocation) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw RegistrationError.gameNotFound(id) }
        let old = games[index]
        guard old.version == version, old.location?.bookmarkData == location.bookmarkData else {
            throw RegistrationError.invalidPath(L10n.text("游戏版本或目录已变化，请重新校验"))
        }
        games[index].lastIntegrity = IntegritySummary(
            status: result.status.rawValue,
            checkedAt: Date(),
            totalFiles: result.totalFiles,
            verifiedFiles: result.verifiedFiles,
            missingFiles: result.missingFiles,
            corruptedFiles: result.corruptedFiles, version: version, locationDigest: IntegritySummary.digest(location.bookmarkData),
            errors: result.errors
        )
        if result.passed, old.lastLaunchRecoveryKind == .gameFiles { games[index].clearLaunchFailure() }
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    public func addSolutionApplication(id: String, application: SolutionApplication) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }) else { throw RegistrationError.gameNotFound(id) }
        let old = games[index]
        games[index].solutionApplications.append(application)
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    public func updateSolutionApplicationState(id: String, applicationId: String, newState: SolutionApplicationState) async throws {
        guard let index = games.firstIndex(where: { $0.id == id }),
              let applicationIndex = games[index].solutionApplications.firstIndex(where: { $0.id == applicationId }) else {
            throw RegistrationError.gameNotFound(applicationId)
        }
        let old = games[index]
        games[index].solutionApplications[applicationIndex].state = newState
        do { try await persistLibrary() }
        catch { games[index] = old; throw error }
        emit(games[index])
    }

    public func refreshGameState(id: String) async {
        guard let index = games.firstIndex(where: { $0.id == id }) else { return }
        // An interrupted update may temporarily have no executable or an
        // expired bookmark. Preserve its recovery state until the user can
        // renew authorization and the transaction has been restored.
        guard games[index].state != .running, games[index].state != .launching,
              games[index].state != .gameUpdating else { return }
        guard let location = games[index].location else {
            guard games[index].state != .notInstalled else { return }
            let previous = games[index]
            games[index].state = .notInstalled
            do {
                try await persistLibrary()
            } catch {
                games[index] = previous
                await logWriter.error("游戏状态刷新无法持久化: \(error.localizedDescription)", module: "GameRegistry")
                return
            }
            emit(games[index])
            return
        }
        do {
            let gameType = games[index].type
            let access = try fileSystemRepository.acquireSecurityScopedAccess(location)
            defer { access.stop() }
            let resolvedLocation = access.resolvedLocation
            await logWriter.record(.init(
                level: .info,
                module: "GameRegistry",
                eventName: "bookmark.scope",
                gameID: id,
                phase: "scopeStarted",
                result: "inProgress",
                messageCode: "bookmark.scope_started",
                fields: [
                    "scope": location.scope.rawValue,
                    "stale": resolvedLocation.requiresPersistenceUpdate(from: location) ? "true" : "false"
                ]
            ))
            if resolvedLocation.requiresPersistenceUpdate(from: location) {
                do {
                    try await updateResolvedLocation(id: id, location: resolvedLocation)
                } catch {
                    await logWriter.error("stale bookmark 写回失败: \(error.localizedDescription)", module: "GameRegistry")
                    return
                }
            }
            let executableFound = gameType.firstExistingExecutable(at: access.url.path) != nil
            let previous = games[index]
            let stateChanged = (executableFound && games[index].state == .notInstalled) ||
                (!executableFound && games[index].state != .notInstalled)
            if executableFound && games[index].state == .notInstalled {
                games[index].state = .installed
            } else if stateChanged {
                games[index].state = .notInstalled
                games[index].location?.resolutionState = .resolvable
            }
            guard stateChanged else { return }
            do {
                try await persistLibrary()
            } catch {
                games[index] = previous
                await logWriter.error("游戏状态刷新无法持久化: \(error.localizedDescription)", module: "GameRegistry")
                return
            }
            emit(games[index])
            await logWriter.record(.init(
                level: .info,
                module: "GameRegistry",
                eventName: "bookmark.scope",
                gameID: id,
                phase: "scopeUsed",
                result: "completed",
                messageCode: "bookmark.scope_used"
            ))
        } catch {
            let previous = games[index]
            if var unavailable = previous.location {
                unavailable.resolutionState = .accessDenied
                games[index].location = unavailable
                games[index].state = .notInstalled
                do {
                    try await persistLibrary()
                    emit(games[index])
                } catch {
                    games[index] = previous
                    do {
                        try await persistenceStore.appendRecoveryRecord(RecoveryRecord(
                            kind: "bookmarkRefresh",
                            gameID: id,
                            phase: "accessDenied",
                            detail: L10n.text("游戏目录授权不可用且状态无法持久化: %@", String(describing: error.localizedDescription))
                        ))
                    } catch {
                        await logWriter.error("授权失效恢复事实无法保存: \(error.localizedDescription)", module: "GameRegistry")
                    }
                }
            }
            await logWriter.warning("游戏路径暂时无法访问，未使用 lastKnownPath 回退: \(error.localizedDescription)", module: "GameRegistry")
            await logWriter.record(.init(
                level: .error,
                module: "GameRegistry",
                eventName: "bookmark.resolve",
                gameID: id,
                phase: "resolve",
                result: "failed",
                errorCategory: "permissionDenied",
                messageCode: "bookmark.access_denied"
            ))
        }
    }

    public func refreshAllGameStates() async {
        for game in games { await refreshGameState(id: game.id) }
    }

    // MARK: - Path checks

    public enum PathValidationResult: Sendable {
        case valid
        case pathNotAccessible(String)
        case executableNotFound(String)
        case gameFilesMissing(String)

        public var description: String {
            switch self {
            case .valid: return L10n.text("路径有效")
            case .pathNotAccessible(let path): return L10n.text("路径不可访问: %@", String(describing: path))
            case .executableNotFound(let path): return L10n.text("未找到游戏可执行文件: %@", String(describing: path))
            case .gameFilesMissing(let detail): return L10n.text("游戏文件缺失: %@", String(describing: detail))
            }
        }
    }

    internal func validateGamePath(gameType: GameType, path: String) async -> PathValidationResult {
        guard fileSystemRepository.validatePath(path) else { return .pathNotAccessible(path) }
        if gameType.firstExistingExecutable(at: path) != nil { return .valid }
        return .executableNotFound(URL(fileURLWithPath: path).appendingPathComponent(gameType.executableRelativePaths[0]).path)
    }

}
