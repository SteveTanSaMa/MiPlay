import Foundation

extension TaskScheduler {
    internal nonisolated struct ClientConversion: Equatable, Sendable {
        let source: GameClientRegion
        let target: GameClientRegion
    }

    internal func enqueueClientConversion(game selected: Game, to target: GameClientRegion,
                                          confirmedMainland: Bool = false) async throws -> TaskReceipt {
        guard let game = await gameRegistry.getGame(by: selected.id), game.clientRegion == selected.clientRegion,
              let location = game.location, location == selected.location, location.scope == .readWrite,
              let bookmark = location.bookmarkData, !bookmark.isEmpty,
              [.installed, .updateAvailable, .launchFailed].contains(game.state) else {
            throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        let source = game.clientRegion == .unknown && confirmedMainland ? .cn : game.clientRegion
        var context = [
            ScheduledTask.clientConversionSourceKey: source.rawValue,
            ScheduledTask.clientConversionTargetKey: target.rawValue,
            "updateLocationBookmark": bookmark.base64EncodedString()
        ]
        if game.clientRegion == .unknown && confirmedMainland {
            context["confirmedMainland"] = "true"
            context["confirmedLocationBookmark"] = bookmark.base64EncodedString()
        }
        return try await enqueueReceipt(type: .gameUpdate, gameId: game.id, context: context)
    }

    internal func requestedClientConversion(_ context: [String: String], game: GameType) throws -> ClientConversion? {
        let from = context[ScheduledTask.clientConversionSourceKey]
        let to = context[ScheduledTask.clientConversionTargetKey]
        guard from != nil || to != nil else { return nil }
        guard let source = from.flatMap(GameClientRegion.init(rawValue:)), let target = to.flatMap(GameClientRegion.init(rawValue:)),
              source != target, game.canConvertClient(to: source), game.canConvertClient(to: target) else {
            throw SchedulerError.invalidRequest(L10n.text("无法识别客户端转换任务"))
        }
        return ClientConversion(source: source, target: target)
    }

    internal func validateClientConversion(_ conversion: ClientConversion, game: Game, context: [String: String]) throws {
        let confirmedLegacy = isConfirmedLegacyConversion(conversion, game: game, context: context)
        guard [.installed, .updateAvailable, .launchFailed, .gameUpdating].contains(game.state),
              game.clientRegion == conversion.source || game.clientRegion == conversion.target || confirmedLegacy,
              let location = game.location, location.scope == .readWrite,
              context["updateLocationBookmark"] != nil,
              GameFileSystemRepository.matchesUpdateDownloadTarget(context, location: location, using: gameRegistry.fileSystemRepository) else {
            throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        if confirmedLegacy, game.state != .gameUpdating {
            let access = try gameRegistry.fileSystemRepository.acquireSecurityScopedAccess(location)
            defer { access.stop() }
            let identity = GameClientRegion.inspect(game.type, at: access.url.resolvingSymlinksInPath())
            guard identity.allowsMainlandConfirmation else {
                throw SchedulerError.invalidRequest(L10n.text("不能确认当前安装属于国服"))
            }
        }
    }

    private func isConfirmedLegacyConversion(_ conversion: ClientConversion, game: Game, context: [String: String]) -> Bool {
        game.clientRegion == .unknown && conversion.source == .cn && context["confirmedMainland"] == "true"
            && context["updateLocationBookmark"].map { $0 == context["confirmedLocationBookmark"] } == true
    }

    private nonisolated struct InstallBase: Codable, Equatable, Sendable {
        static let contextKey = "installBase"
        let location: GameLocation
        let region: GameClientRegion

        init?(_ game: Game) {
            guard let location = game.location else { return nil }
            self.location = location
            self.region = game.clientRegion
        }
    }

    private func alternateInstallBase(for game: Game, target: GameClientRegion) throws -> InstallBase? {
        guard game.savedClientLocations[target] == nil else {
            throw SchedulerError.invalidRequest(L10n.text("游戏正在使用或已保存该客户端"))
        }
        if game.state == .notInstalled { return nil }
        guard [.installed, .updateAvailable, .launchFailed].contains(game.state),
              target != game.clientRegion,
              let base = InstallBase(game), base.location.bookmarkData != nil else {
            throw SchedulerError.invalidRequest(L10n.text("游戏正在使用或已保存该客户端"))
        }
        return base
    }

    /// Capture a known region with the queued task so that replacing files in
    /// the same folder cannot silently redirect a paused transfer.
    internal func bindSophonRegion(in context: inout [String: String], game: Game, isInstall: Bool) throws {
        let requested = try requestedSophonRegion(context, for: game.type)
        if isInstall {
            let target = requested ?? .cn
            context[ScheduledTask.sophonRegionContextKey] = target.rawValue
            let base = try alternateInstallBase(for: game, target: target)
            context[InstallBase.contextKey] = try base.map { try JSONEncoder().encode($0).base64EncodedString() }
            return
        }

        let observed: GameClientRegion
        if game.clientRegion == .unknown, let location = game.location,
           let access = try? gameRegistry.fileSystemRepository.acquireSecurityScopedAccess(location) {
            defer { access.stop() }
            let detected = GameClientRegion.inspect(game.type, at: access.url)
            observed = detected.allowsMainlandConfirmation
                && (!game.type.definition.requiresMainlandIdentityConfirmation || context["confirmedMainland"] == "true")
                ? .cn : detected.region
        } else {
            observed = game.clientRegion
        }
        let bound = try matchingSophonRegion(requested: requested, evidence: [observed], for: game.type)
        guard bound != .channel || context["recoveryOnly"] == "true" else {
            throw SchedulerError.invalidRequest(L10n.text("此客户端暂不支持该下载操作"))
        }
        if let bound { context[ScheduledTask.sophonRegionContextKey] = bound.rawValue }
    }

    internal func sophonRegion(for game: Game, context: [String: String], directory: URL,
                               transactionRegion: GameClientRegion? = nil, isInstall: Bool = false,
                               recoveryOnly: Bool = false) throws -> GameClientRegion {
        let requested = try requestedSophonRegion(context, for: game.type) ?? (isInstall ? .cn : nil)
        let detected = GameClientRegion.inspect(game.type, at: directory)
        let evidence = [isInstall ? .unknown : game.clientRegion, detected.region, transactionRegion ?? .unknown]
        // Recovery transactions carry their own verified identity. An old
        // rolled-back transaction can also finish with an empty directory.
        if !isInstall, !recoveryOnly, transactionRegion == nil, detected.region == .unknown {
            guard detected.allowsMainlandConfirmation, requested != .global, game.clientRegion != .global else {
                throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
            }
        }
        // The installer checks channel fields and any required confirmation
        // before a legacy CN candidate can reach the official package source.
        let region = try matchingSophonRegion(requested: requested, evidence: evidence, for: game.type) ?? .cn
        guard region != .channel || isInstall || recoveryOnly else {
            throw SchedulerError.invalidRequest(L10n.text("此客户端暂不支持该下载操作"))
        }
        guard region == .cn || context["confirmedMainland"] != "true" else {
            throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        return region
    }

    private func requestedSophonRegion(_ context: [String: String], for type: GameType) throws -> GameClientRegion? {
        guard let raw = context[ScheduledTask.sophonRegionContextKey] else { return nil }
        guard let region = GameClientRegion(rawValue: raw) else {
            throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持所选区服的下载操作"))
        }
        return try matchingSophonRegion(requested: region, evidence: [], for: type)
    }

    private func matchingSophonRegion(requested: GameClientRegion?, evidence: [GameClientRegion],
                                     for type: GameType) throws -> GameClientRegion? {
        let regions = Set((evidence + [requested].compactMap { $0 }).filter { $0 != .unknown })
        guard requested != .unknown, regions.count <= 1 else {
            throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        guard regions.allSatisfy({ type.officialGameID(for: $0) != nil }) else {
            throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持所选区服的下载操作"))
        }
        return regions.first
    }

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
        let integrityCache = await repository.appSupportDirectory().appendingPathComponent("IntegrityCache", isDirectory: true)
        let installer = SophonInstaller(session: sophonSession, integrityCacheDirectory: integrityCache)
        let directoryLock = try await installer.acquireExclusiveAccess(destination: access.url)
        defer { directoryLock.release() }
        if access.resolvedLocation.requiresPersistenceUpdate(from: location) {
            try await gameRegistry.updateResolvedLocation(id: gameID, location: access.resolvedLocation)
        }
        guard !(await installer.hasPendingTransaction(destination: access.url)) else {
            throw SchedulerError.recoveryRequired(L10n.text("游戏存在未完成的下载事务，请先恢复游戏文件"))
        }
        let region = try sophonRegion(for: game, context: task.context, directory: access.url)
        guard game.type.contentCapabilities(for: region).sophonPredownload else {
            throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持预下载"))
        }
        let result = try await installer.preDownload(
            game: game.type, region: region, destination: access.url, confirmedMainland: confirmedMainland,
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
        let installBase: InstallBase?
        if isInstall {
            let target = try requestedSophonRegion(task.context, for: game.type) ?? .cn
            let expected: InstallBase?
            if let encoded = task.context[InstallBase.contextKey] {
                guard let data = Data(base64Encoded: encoded),
                      let decoded = try? JSONDecoder().decode(InstallBase.self, from: data) else {
                    throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
                }
                expected = decoded
            } else {
                expected = nil
            }
            guard try alternateInstallBase(for: game, target: target) == expected else {
                throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
            }
            installBase = expected
        } else {
            installBase = nil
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
            if task.context["confirmedMainland"] == "true", !task.isClientConversion {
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
        if isInstall {
            try ensureIndependentInstallDirectory(access.url, game: game)
        }
        let integrityCache = await repository.appSupportDirectory().appendingPathComponent("IntegrityCache", isDirectory: true)
        let installer = SophonInstaller(session: sophonSession, preDownloadAvailableBytes: sophonAvailableBytes,
                                        integrityCacheDirectory: integrityCache)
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
            try await gameRegistry.updateResolvedLocation(id: gameID, location: access.resolvedLocation, replacing: location)
        }
        if !isInstall {
            let declared = try requestedClientConversion(task.context, game: game.type)
            let pending = try await installer.pendingConversion(destination: access.url, game: game.type)
                .map { ClientConversion(source: $0.source, target: $0.target) }
            if let conversion = declared ?? pending {
                guard declared != nil || recoveryOnly, pending == nil || pending == conversion else {
                    throw SchedulerError.recoveryRequired(L10n.text("请在游戏设置中继续上次客户端转换"))
                }
                try await runClientConversion(taskID: taskID, task: task, game: game, conversion: conversion,
                                              isResuming: pending != nil, access: access, installer: installer, holding: directoryLock)
                return
            }
        }
        let transactionRegion = try await installer.recoverableTransactionRegion(destination: access.url, game: game.type)
        let pendingTransaction = transactionRegion != nil
        let region = try sophonRegion(for: game, context: task.context, directory: access.url,
                                      transactionRegion: transactionRegion, isInstall: isInstall, recoveryOnly: recoveryOnly)
        var expectedUpdateVersion: String?
        var gameLease: UpdateInstallationAccess?
        defer { withExtendedLifetime(gameLease) {} }
        if !isInstall {
            var waitingForLowSpace = false
            if !pendingTransaction && !recoveryOnly {
                do {
                    let prepared = try await installer.downloadUpdate(game: game.type, region: region, destination: access.url,
                                                                      confirmedMainland: task.context["confirmedMainland"] == "true",
                                                                      holding: directoryLock) { [weak self] progress in
                        await self?.reportSophonProgress(progress, taskID: taskID)
                    }
                    expectedUpdateVersion = prepared.version
                } catch let error as SophonInstaller.UpdatePrefetchSpaceError {
                    try Task.checkCancellation()
                    expectedUpdateVersion = error.targetVersion
                    waitingForLowSpace = true
                }
            }
            let lease = try await acquireUpdateInstallationAccess(taskID: taskID, gameID: gameID,
                                                                   location: access.resolvedLocation, directory: access.url,
                                                                   didDownload: expectedUpdateVersion != nil && !waitingForLowSpace,
                                                                   waitingForLowSpace: waitingForLowSpace)
            gameLease = lease
            try await gameRegistry.beginInstallingUpdate(id: gameID, holding: lease.directory)
        }
        var recoveredInstall: SophonInstallResult?
        var resumesForwardUpdate = false
        if pendingTransaction {
            resumesForwardUpdate = try await installer.hasResumableUpdate(destination: access.url, game: game.type, region: region)
            guard !isInstall || !resumesForwardUpdate else {
                throw SchedulerError.invalidRequest(L10n.text("所选目录存在未完成的更新，请先定位该游戏并继续更新"))
            }
            try await phase(taskID, resumesForwardUpdate ? "正在继续上次中断的更新" : "正在恢复上次中断的下载", progress: nil)
            recoveredInstall = try await installer.recover(destination: access.url, game: game.type, region: region, holding: directoryLock)
            if resumesForwardUpdate, let completed = recoveredInstall {
                try await finishSophon(taskID: taskID, game: game, region: region, isInstall: false, directory: access.url, result: completed, installer: installer, holding: directoryLock)
                return
            }
            if let completed = recoveredInstall, isInstall {
                try await finishSophon(taskID: taskID, game: game, region: region, isInstall: true, directory: access.url, result: completed, installer: installer, holding: directoryLock, replacing: installBase?.location)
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
                try await installer.finalizeCommittedInstall(destination: access.url, game: game.type, region: region, holding: directoryLock)
            }
            try await finish(taskID, state: .completed, outcome: "gameRecovered", error: nil,
                             recovery: nil, phase: isInstalled ? "游戏文件已恢复" : "未完成的安装已回滚")
            return
        }
        let capabilities = game.type.contentCapabilities(for: region)
        guard (recoveryOnly && resumesForwardUpdate) || (isInstall ? capabilities.sophonInstall : capabilities.sophonUpdate) else {
            throw SchedulerError.invalidRequest(L10n.text("此游戏暂不支持该下载操作"))
        }
        let result: SophonInstallResult
        do {
            let mode: SophonInstallMode = isInstall ? .install :
                (task.context["confirmedMainland"] == "true" ? .updateConfirmedMainland : .update)
            result = try await installer.run(game: game.type, region: region, destination: access.url,
                                             mode: mode, holding: directoryLock, expectedUpdateVersion: expectedUpdateVersion) { [weak self] progress in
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
        try await finishSophon(taskID: taskID, game: game, region: region, isInstall: isInstall, directory: access.url, result: result, installer: installer, holding: directoryLock, replacing: installBase?.location)
    }

    private func runClientConversion(taskID: ScheduledTaskID, task: ScheduledTask, game: Game, conversion: ClientConversion,
                                     isResuming: Bool, access: SecurityScopedAccess, installer: SophonInstaller,
                                     holding directoryLock: SophonDirectoryLock) async throws {
        if task.isClientConversion { try validateClientConversion(conversion, game: game, context: task.context) }
        let confirmedLegacy = isConfirmedLegacyConversion(conversion, game: game, context: task.context)
        var completedVersionWithoutReceipt: String?
        if !isResuming {
            let identity = GameClientRegion.inspect(game.type, at: access.url.resolvingSymlinksInPath())
            if [.gameUpdating, .installed].contains(game.state), game.clientRegion == conversion.target, identity.region == conversion.target,
               let version = identity.installedVersion, version == game.version {
                completedVersionWithoutReceipt = version
            }
            let sourceMatches = (game.clientRegion == conversion.source && identity.region == conversion.source)
                || (confirmedLegacy && identity.allowsMainlandConfirmation)
            guard !(await installer.hasPendingTransaction(destination: access.url)),
                  completedVersionWithoutReceipt != nil || sourceMatches else {
                throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
            }
        }

        let lease = try await acquireUpdateInstallationAccess(taskID: taskID, gameID: game.id,
            location: access.resolvedLocation, directory: access.url, didDownload: false)
        defer { withExtendedLifetime(lease) {} }
        guard let current = await gameRegistry.getGame(by: game.id),
              let location = current.location, location.bookmarkData == access.resolvedLocation.bookmarkData,
              location.bookmarkVersion == access.resolvedLocation.bookmarkVersion,
              location.lastKnownPath == access.resolvedLocation.lastKnownPath,
              current.clientRegion == conversion.source || current.clientRegion == .unknown && conversion.source == .cn && (confirmedLegacy || isResuming)
                  || ((isResuming || completedVersionWithoutReceipt != nil) && current.clientRegion == conversion.target) else {
            throw SchedulerError.invalidRequest(L10n.text("当前游戏目录的区服或状态已变化，请重新检查。"))
        }
        let restoreState: GameBusinessState = current.state == .updateAvailable ? .updateAvailable : .installed
        if current.clientRegion != conversion.target {
            try await gameRegistry.beginInstallingUpdate(id: game.id, holding: lease.directory)
        }

        do {
            let version: String
            if let completedVersionWithoutReceipt {
                version = completedVersionWithoutReceipt
            } else {
                let result = try await installer.convert(game: game.type, from: conversion.source, to: conversion.target,
                                                         destination: access.url, confirmedMainland: confirmedLegacy,
                                                         holding: directoryLock) { [weak self] progress in
                    await self?.reportSophonProgress(progress, taskID: taskID)
                }
                version = result.version
            }
            _ = try await gameRegistry.commitClientConversion(id: game.id, from: conversion.source, to: conversion.target,
                                                             version: version, location: location)
            if completedVersionWithoutReceipt == nil {
                try await installer.finalizeConversion(destination: access.url, game: game.type, from: conversion.source,
                                                       to: conversion.target, holding: directoryLock)
            }
            if await gameRegistry.getGame(by: game.id)?.state == .gameUpdating {
                try await gameRegistry.transitionGame(id: game.id, to: .installed)
            }
        } catch {
            // A staged download with no journal has not changed the live tree.
            // Once a journal exists, keep the game blocked until it is resumed.
            if !(await installer.hasPendingTransaction(destination: access.url)),
               let latest = await gameRegistry.getGame(by: game.id), latest.clientRegion == current.clientRegion,
               latest.clientRegion != conversion.target,
               latest.state == .gameUpdating, latest.location == location {
                try await gameRegistry.transitionGame(id: game.id, to: restoreState)
            }
            throw error
        }
        try await finish(taskID, state: .completed, outcome: "clientConverted", error: nil, recovery: nil,
                         phase: "游戏客户端已转换")
    }

    private func ensureIndependentInstallDirectory(_ target: URL, game: Game) throws {
        let repository = gameRegistry.fileSystemRepository
        let targetPath = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        for saved in game.savedClientLocations.values where saved.bookmarkData != nil {
            let access = try? repository.acquireSecurityScopedAccess(saved)
            defer { access?.stop() }
            let savedURL = access?.url ?? saved.lastKnownPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            guard let savedURL else { continue }
            let savedPath = savedURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            let commonLength = min(targetPath.count, savedPath.count)
            let commonPath = zip(targetPath.prefix(commonLength), savedPath.prefix(commonLength))
            if commonPath.allSatisfy({ $0.0.caseInsensitiveCompare($0.1) == .orderedSame }) {
                throw SchedulerError.invalidRequest(L10n.text("请选择与现有客户端分开的空目录"))
            }
        }
    }

    /// An update may read the live tree while filling its private cache.
    /// From the first journal write until registration, it also owns the
    /// scheduler lifecycle key and the same OS lease as the Wine session.
    internal struct UpdateInstallationAccess: Sendable {
        let game: WineGameEnvironmentStorage.GameLease
        let directory: GameInstallationLease
    }

    internal func acquireUpdateInstallationAccess(taskID: ScheduledTaskID, gameID: String, location: GameLocation, directory: URL,
                                                  didDownload: Bool, waitingForLowSpace: Bool = false) async throws -> UpdateInstallationAccess {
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
                let phaseText: String
                if waitingForLowSpace { phaseText = ScheduledTask.sophonLowSpaceWaitingForGameExitPhaseDescription }
                else if didDownload { phaseText = ScheduledTask.sophonWaitingForGameExitPhaseDescription }
                else { phaseText = "等待游戏退出后安装" }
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
            task.downloadProgress = nil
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

    private func finishSophon(taskID: ScheduledTaskID, game: Game, region: GameClientRegion, isInstall: Bool,
                              directory: URL, result: SophonInstallResult, installer: SophonInstaller,
                              holding directoryLock: SophonDirectoryLock, replacing expectedLocation: GameLocation? = nil) async throws {
        if isInstall {
            do {
                _ = try await gameRegistry.locateGame(type: game.type, selectedURL: directory, installedVersion: result.version,
                                                      clientRegion: region, replacing: expectedLocation)
            } catch {
                throw SchedulerError.recoveryRequired(L10n.text("游戏文件已下载，但目录登记失败。请在主窗口定位该目录：%@", String(describing: error.localizedDescription)))
            }
        }
        if !isInstall {
            try await gameRegistry.updateGameVersion(id: game.id, version: result.version)
            try await gameRegistry.transitionGame(id: game.id, to: .installed)
            do {
                let cleanupWarnings = try await installer.finalizeCommittedUpdate(destination: directory, game: game.type, region: region, holding: directoryLock)
                for warning in cleanupWarnings {
                    await logWriter.warning(warning, module: "SophonInstaller")
                }
            } catch {
                // A retained receipt must continue to block launch and expose
                // the resume action if final cleanup could not be confirmed.
                _ = try? await gameRegistry.transitionGame(id: game.id, to: .gameUpdating)
                throw error
            }
        } else {
            try await installer.finalizeCommittedInstall(destination: directory, game: game.type, region: region, holding: directoryLock)
        }
        let isRecovery = tasks[taskID]?.context["recoveryOnly"] == "true"
        try await finish(taskID, state: .completed, outcome: isInstall ? "gameInstalled" : (isRecovery ? "gameRecovered" : "gameUpdated"),
                         error: nil, recovery: nil, phase: isInstall ? "游戏安装已完成" : "游戏更新已完成")
    }

}
