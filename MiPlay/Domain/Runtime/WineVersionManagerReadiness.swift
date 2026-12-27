// WineVersionManagerReadiness.swift
// MiPlay

import Foundation

// Source: Architecture Design -> ADR-018 -> runtime and prefix readiness
extension WineVersionManager {
    internal func checkRuntimeReadiness() async -> Readiness {
        await checkRuntimeReadiness(for: selectedVersionTag)
    }

    internal func checkRuntimeReadiness(for tag: String?) async -> Readiness {
        // Source: Architecture Design -> ADR-018 -> managed runtime only
        guard let tag else {
            return .notSelected
        }
        guard Self.managedWineTags.contains(tag), installedVersionTags.contains(tag),
              let descriptor = WineRuntimeDescriptor.approved(tag: tag) else {
            return .notDownloaded
        }
        guard descriptor.variant.isSelectable else {
            return .error(L10n.text("Wine 来源或版本不在批准清单内"))
        }

        let support = await fileSystemRepository.appSupportDirectory()
        let rootURL = descriptor.sourceRoot(support: support)
        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalOwner = descriptor.variant.isExperimental
            ? descriptor.experimentRoot(support: support).resolvingSymlinksInPath().standardizedFileURL
            : (await wineVersionsDirectory()).resolvingSymlinksInPath().standardizedFileURL
        guard canonicalRoot.path.hasPrefix(canonicalOwner.path + "/"),
              FileManager.default.fileExists(atPath: canonicalRoot.path),
              Self.isDirectory(atPath: canonicalRoot.path) else {
            return .notDownloaded
        }
        let wineBinary = canonicalRoot.appendingPathComponent("bin/wine")
        guard FileManager.default.fileExists(atPath: wineBinary.path),
              FileManager.default.isExecutableFile(atPath: wineBinary.path) else {
            return .error(L10n.text("Wine binary 不存在或不可执行"))
        }

        if let wineRuntimeProvider {
            do {
                _ = try await wineRuntimeProvider.load(
                    runtime: ManagedWineRuntime(tagName: tag, rootURL: canonicalRoot)
                )
            } catch {
                return .error(L10n.text("Wine runtime 检测失败: %@", String(describing: error.localizedDescription)))
            }
        }
        return .ready(versionPath: canonicalRoot.path)
    }

    /// Checks the selected source without creating a per-game environment.
    public func checkReadiness(for gameID: String) async -> Readiness {
        let readiness = await checkReadiness()
        if case .prefixNotReady = readiness {
            let scoped = Readiness.prefixNotReady(gameID: gameID)
            await recordReadiness(scoped, gameID: gameID, wineTag: selectedVersionTag)
            return scoped
        }
        await recordReadiness(readiness, gameID: gameID, wineTag: selectedVersionTag)
        return readiness
    }

    /// Public readiness for the fixed Wine installation and migration seed.
    public func checkReadiness() async -> Readiness {
        let runtimeReadiness = await checkRuntimeReadiness()
        if WineRuntimeDescriptor.approved(tag: selectedVersionTag ?? "")?.variant.isExperimental == true {
            await recordReadiness(runtimeReadiness, gameID: nil, wineTag: selectedVersionTag)
            return runtimeReadiness
        }
        let readiness: Readiness
        switch runtimeReadiness {
        case .ready(let versionPath):
            let runtime = ManagedWineRuntime(
                tagName: selectedVersionTag ?? Self.fixedRuntimeTag,
                rootURL: URL(fileURLWithPath: versionPath, isDirectory: true)
            )
            // Legacy session recovery needs this readable pair to acquire its
            // observation lease before it can restore a renderer journal.
            guard await hasCommittedManagedPair(runtime: runtime, requireCleanSeed: false) else {
                readiness = .prefixNotReady(gameID: nil)
                await recordReadiness(readiness, gameID: nil, wineTag: selectedVersionTag)
                return readiness
            }
            readiness = .ready(versionPath: versionPath)
        case let state:
            readiness = state
        }
        await recordReadiness(readiness, gameID: nil, wineTag: selectedVersionTag)
        return readiness
    }

    /// Read-only setup check. Never infer completion solely from an existing
    /// directory: both persisted records must refer to this managed pair, and
    /// an unfinished renderer transaction must take the recovery path.
    internal func hasCommittedManagedPair(
        runtime: ManagedWineRuntime,
        requireCleanSeed: Bool = true
    ) async -> Bool {
        let expectedArchitecture = WineRuntimeDescriptor.approved(tag: runtime.identity)?
            .variant.nativeArchitecture ?? "arm64"
        guard let runtimeRecord, let prefixRecord, let wineRuntimeProvider,
              runtimeRecord.identity == runtime.identity,
              runtimeRecord.sourceID == BuiltInWineVersions.officialSource.sourceID,
              ["installed", "ready"].contains(runtimeRecord.state),
              runtimeRecord.architecture == expectedArchitecture,
              prefixRecord.identity == Self.sharedPrefixIdentity,
              prefixRecord.runtimeIdentity == runtime.identity,
              prefixRecord.relativePath == "WinePrefixes/shared",
              prefixRecord.schemaRevision == "1",
              prefixRecord.state == "ready" else { return false }

        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let support = await fileSystemRepository.appSupportDirectory()
        let expectedPrefix = support.appendingPathComponent("WinePrefixes/shared", isDirectory: true)
        let prefixPath = canonical(expectedPrefix.path)
        guard canonical(runtimeRecord.rootPath) == canonical(runtime.rootURL.path),
              canonical(runtimeRecord.binaryPath) == canonical(runtime.binaryURL.path),
              canonical(prefixRecord.absolutePath) == prefixPath,
              prefixPath.hasPrefix(canonical(support.path) + "/") else { return false }
        if requireCleanSeed && GraphicsRuntimeDeployment.hasPendingRecovery(prefixURL: expectedPrefix) {
            return false
        }
        return await wineRuntimeProvider.isSharedPrefixReady()
    }

    /// Startup may reuse a completed setup, but must not skip unfinished setup
    /// recovery or renderer restoration. Ordinary readiness remains available
    /// to the legacy session-recovery code that performs that restoration.
    internal func checkStartupReadiness() async -> Readiness {
        do { _ = try await validateSetupRecoveryState() }
        catch { return .error(error.localizedDescription) }
        let readiness = await checkReadiness()
        guard case .ready(let path) = readiness else { return readiness }
        if WineRuntimeDescriptor.approved(tag: selectedVersionTag ?? "")?.variant.isExperimental == true {
            return readiness
        }
        let runtime = ManagedWineRuntime(
            tagName: selectedVersionTag ?? Self.fixedRuntimeTag,
            rootURL: URL(fileURLWithPath: path, isDirectory: true)
        )
        return await hasCommittedManagedPair(runtime: runtime)
            ? readiness : .prefixNotReady(gameID: nil)
    }

    internal func validateSetupRecoveryState(retrying tag: String? = nil) async throws -> [String] {
        do {
            let data = try await persistenceStore.readAppData()
            let guards = try await persistenceStore.readRecoveryGuards()
            let blocked = VersionManagerError.recoveryRequired(L10n.text("固定 Wine runtime/shared prefix 存在未完成恢复事实"))
            func pending(_ record: RecoveryRecord) -> Bool {
                record.resolvedAt == nil && (record.target.map(Self.managedWineTags.contains) == true
                    || record.target == Self.sharedPrefixIdentity)
            }
            guard !guards.contains(where: pending) else { throw blocked }
            let records = data.recoveryRecords.filter(pending)
            guard !records.isEmpty else { return [] }
            // The runtime was durably installed before the pair commit failed.
            // Retry only that installation, keeping all records until verification.
            guard let tag, let installed = data.managedWineRuntime, installed.identity == tag,
                  installed.state == "installed", tag != Self.fixedRuntimeTag,
                  WineRuntimeDescriptor.approved(tag: tag)?.variant.isExperimental == false,
                  records.allSatisfy({
                      $0.kind == "wineRuntimeSetup" && $0.phase == "runtimePairCommit"
                          && $0.target == tag && $0.payload["prefixIdentity"] == Self.sharedPrefixIdentity
                          && $0.payload["runtimePath"] == installed.rootPath
                  }) else { throw blocked }
            let root = await wineVersionsDirectory().appendingPathComponent(tag)
                .resolvingSymlinksInPath().standardizedFileURL
            guard root.path == installed.rootPath, Self.isRuntimeInstalled(at: root) else { throw blocked }
            return records.map(\.id)
        } catch let error as VersionManagerError { throw error }
        catch {
            throw VersionManagerError.recoveryRequired(L10n.text("无法读取固定 Wine 恢复状态: %@", String(describing: error.localizedDescription)))
        }
    }

    internal func recordReadiness(
        _ readiness: Readiness,
        gameID: String?,
        wineTag: String?
    ) async {
        let result: String
        let errorCategory: String
        let messageCode: String
        switch readiness {
        case .ready:
            result = "completed"; errorCategory = "none"; messageCode = "wine.readiness.ready"
        case .notSelected:
            result = "unavailable"; errorCategory = "none"; messageCode = "wine.readiness.not_selected"
        case .notDownloaded:
            result = "unavailable"; errorCategory = "resourceNotFound"; messageCode = "wine.readiness.not_downloaded"
        case .prefixNotReady:
            result = "unavailable"; errorCategory = "resourceNotFound"; messageCode = "wine.readiness.prefix_not_ready"
        case .error:
            result = "failed"; errorCategory = "processStartFailed"; messageCode = "wine.readiness.error"
        }
        await logWriter.record(.init(
            level: result == "completed" ? .info : .warning,
            module: "WineVersionManager",
            eventName: "wine.readiness",
            gameID: gameID,
            wineTag: wineTag,
            phase: "check",
            result: result,
            errorCategory: errorCategory,
            messageCode: messageCode
        ))
    }

    /// 获取当前选中版本的完整路径
    internal func getSelectedVersionPath() async -> String? {
        guard let tag = selectedVersionTag,
              Self.managedWineTags.contains(tag),
              installedVersionTags.contains(tag),
              let descriptor = WineRuntimeDescriptor.approved(tag: tag) else { return nil }
        let support = await fileSystemRepository.appSupportDirectory()
        let versionPath = descriptor.sourceRoot(support: support)
            .resolvingSymlinksInPath().standardizedFileURL
        let canonicalOwner = descriptor.variant.isExperimental
            ? descriptor.experimentRoot(support: support).resolvingSymlinksInPath().standardizedFileURL
            : (await wineVersionsDirectory()).resolvingSymlinksInPath().standardizedFileURL
        guard versionPath.path.hasPrefix(canonicalOwner.path + "/"),
              Self.isDirectory(atPath: versionPath.path),
              FileManager.default.isExecutableFile(atPath: versionPath.appendingPathComponent("bin/wine").path) else {
            return nil
        }
        return versionPath.path
    }

    /// 获取目标 Game 生效版本的完整路径。
    internal func effectiveVersionPath(for gameID: String) async -> String? {
        await getSelectedVersionPath()
    }

    // MARK: - 生效运行时路径（ADR-018 统一决策者）

    /// Source: Architecture Design → ADR-018 — 生效运行时路径决策
    /// 返回 wine 二进制所在目录路径，供 WineRuntimeProvider.load(runtimePath:) 使用。
    /// 只返回选中的、已安装的 MiPlay 托管版本 bin/ 目录。
    internal func effectiveRuntimePath() async -> String? {
        if case .ready(let versionPath) = await checkRuntimeReadiness() {
            return URL(fileURLWithPath: versionPath).appendingPathComponent("bin").path
        }
        return nil
    }

    /// Compatibility launches can request WineForge while ARM Wine is selected.
    func validatedManagedRuntime(for variant: WineRuntimeVariant) async -> ManagedWineRuntime? {
        guard !variant.isExperimental,
              case .ready(let path) = await checkRuntimeReadiness(for: variant.runtimeTag) else { return nil }
        let runtime = ManagedWineRuntime(tagName: variant.runtimeTag, rootURL: URL(fileURLWithPath: path, isDirectory: true))
        return await hasCommittedManagedPair(runtime: runtime, requireCleanSeed: false) ? runtime : nil
    }

    /// Returns the fixed runtime for setup and legacy shared-prefix recovery.
    public func validatedRuntime() async -> ManagedWineRuntime? {
        guard case .ready(let versionPath) = await checkReadiness(),
              let tag = selectedVersionTag else { return nil }
        return ManagedWineRuntime(tagName: tag, rootURL: URL(fileURLWithPath: versionPath, isDirectory: true))
    }

    /// Returns the validated source for preflight. WineRuntimeProvider derives
    /// this game's isolated runtime from it only after acquiring the game lock.
    public func validatedRuntime(for gameID: String) async -> ManagedWineRuntime? {
        await validatedRuntime()
    }

    /// Returns the validated shared prefix fact for setup and launch callers.
    public func validatedSharedPrefix() async -> SharedWinePrefix? {
        guard WineRuntimeDescriptor.approved(tag: selectedVersionTag ?? "")?.variant.isExperimental != true else { return nil }
        guard case .ready = await checkReadiness(),
              let prefixRecord,
              prefixRecord.identity == Self.sharedPrefixIdentity,
              prefixRecord.runtimeIdentity == selectedVersionTag,
              prefixRecord.state == "ready" else { return nil }
        return SharedWinePrefix(
            identity: prefixRecord.identity,
            url: URL(fileURLWithPath: prefixRecord.absolutePath, isDirectory: true),
            runtimeIdentity: prefixRecord.runtimeIdentity
        )
    }

    /// Acquires the single shared prefix lease only after the persisted pair is
    /// readable and the prefix structure has been verified.
    public func acquireSharedPrefixLease() async throws -> SharedWinePrefixLease {
        guard let runtime = await validatedRuntime(),
              await validatedSharedPrefix()?.runtimeIdentity == runtime.identity,
              let wineRuntimeProvider else {
            throw VersionManagerError.recoveryRequired(L10n.text("固定 runtime/shared prefix 尚未就绪"))
        }
        do {
            return try await wineRuntimeProvider.acquireSharedPrefixLease(runtimeIdentity: runtime.identity)
        } catch let error as WineRuntimeProvider.WineError {
            throw VersionManagerError.recoveryRequired(error.localizedDescription)
        }
    }

    // MARK: - 已安装版本管理

    /// 获取已安装的版本列表
}
