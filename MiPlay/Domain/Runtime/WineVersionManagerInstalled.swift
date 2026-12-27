// WineVersionManagerInstalled.swift
// MiPlay

import Foundation

// Source: Architecture Design -> global runtime + per-version install state
extension WineVersionManager {
    /// An approved runtime is installed when its managed directory holds a
    /// runnable `bin/wine`. Selection is tracked separately from presence.
    nonisolated static func isRuntimeInstalled(tag: String, in versionsDirectory: URL) -> Bool {
        let binary = versionsDirectory
            .appendingPathComponent(tag, isDirectory: true)
            .appendingPathComponent("bin/wine", isDirectory: false)
        return FileManager.default.isExecutableFile(atPath: binary.path)
    }

    nonisolated static func isRuntimeInstalled(at root: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("bin/wine").path)
    }

    /// Every selectable catalog entry currently installed on disk.
    public func getInstalledVersions() async -> [WineVersionInfo] {
        await getAvailableVersions().filter(\.isDownloaded)
    }

    /// Commits the managed runtime record after binary validation.
    public func markVersionInstalled(tagName: String) async throws {
        guard let descriptor = WineRuntimeDescriptor.approved(tag: tagName),
              descriptor.variant.isSelectable else {
            throw VersionManagerError.versionNotFound(tagName)
        }
        let versionsDir = await wineVersionsDirectory()
        let finalURL = versionsDir.appendingPathComponent(tagName, isDirectory: true)
        let canonicalRoot = versionsDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalVersion = finalURL.resolvingSymlinksInPath().standardizedFileURL
        let binary = canonicalVersion.appendingPathComponent("bin/wine")
        guard canonicalVersion.path.hasPrefix(canonicalRoot.path + "/"),
              FileManager.default.fileExists(atPath: binary.path) else {
            throw VersionManagerError.extractionFailed(L10n.text("Wine binary 不存在: %@", String(describing: binary.path)))
        }

        // tar archives can carry a mode that macOS does not preserve as
        // executable after a sandboxed move. Normalize the entry at the
        // managed boundary before accepting the runtime.
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: binary.path
            )
        } catch {
            throw VersionManagerError.extractionFailed(
                L10n.text("Wine binary 权限设置失败: %@: %@", String(describing: binary.path), String(describing: error.localizedDescription))
            )
        }
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            let permissions = (try? FileManager.default.attributesOfItem(atPath: binary.path)[.posixPermissions]) as? NSNumber
            let mode = permissions.map { String(format: "%03o", $0.intValue & 0o777) } ?? L10n.text("未知")
            throw VersionManagerError.extractionFailed(
                L10n.text("Wine binary 不可执行: %@，权限 %@", String(describing: binary.path), String(describing: mode))
            )
        }

        let record = ManagedWineRuntimeRecord(
            identity: tagName,
            sourceID: descriptor.source.id,
            assetName: cachedAvailableVersion(tagName: tagName)?.assetName ?? descriptor.assetName,
            rootPath: canonicalVersion.path,
            binaryPath: binary.path,
            architecture: descriptor.variant.nativeArchitecture ?? "arm64",
            revision: UUID().uuidString,
            state: "installed",
            verifiedAt: Date()
        )
        try await persistenceStore.updateAppData { appData in
            appData.managedWineRuntime = record
        }
        let committed = try await persistenceStore.readAppData()
        guard let verified = committed.managedWineRuntime,
              verified.identity == record.identity,
              verified.sourceID == record.sourceID,
              verified.assetName == record.assetName,
              verified.rootPath == record.rootPath,
              verified.binaryPath == record.binaryPath,
              verified.architecture == record.architecture,
              verified.revision == record.revision,
              verified.state == record.state else {
            throw VersionManagerError.persistenceFailed(L10n.text("Wine 安装记录写回后重读不一致"))
        }
        runtimeRecord = record
        selectedVersionTag = tagName
        installedVersionTags.insert(tagName)
        cachedVersions = nil
        cacheTimestamp = nil
        await logWriter.record(.init(
            level: .info,
            module: "WineVersionManager",
            eventName: "wine.install.commit",
            wineTag: tagName,
            phase: "installedRecord",
            result: "completed",
            messageCode: "wine.install_record_committed",
            fields: ["persistence": "verified", "runtimeIdentity": tagName]
        ))
    }

    /// Deletes one installed runtime and its cached catalog entry. Refused while
    /// a game is launching/running, another download is active, or a managed
    /// process still runs from the directory.
    public func deleteVersion(tagName: String) async throws {
        guard let descriptor = WineRuntimeDescriptor.approved(tag: tagName),
              descriptor.variant.isSelectable else {
            throw VersionManagerError.versionNotFound(tagName)
        }
        guard !activeDownloadTags.values.contains(tagName) else {
            throw VersionManagerError.recoveryRequired(L10n.text("该 Wine 版本正在下载，无法删除"))
        }
        let support = await fileSystemRepository.appSupportDirectory()
        let target = descriptor.sourceRoot(support: support)
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw VersionManagerError.versionNotFound(tagName)
        }
        guard !WineEnvironmentMaintenance.hasLiveProcess(in: target) else {
            throw VersionManagerError.recoveryRequired(L10n.text("该 Wine 版本仍在使用中，无法删除"))
        }
        let appData = try await persistenceStore.readAppData()
        let busyStates: Set<GameBusinessState> = [.launching, .running]
        guard !appData.games.contains(where: { busyStates.contains($0.state) }) else {
            throw VersionManagerError.recoveryRequired(L10n.text("游戏运行期间无法删除 Wine 版本"))
        }

        try FileManager.default.removeItem(at: target)
        if runtimeRecord?.identity == tagName {
            try await persistenceStore.updateAppData { $0.managedWineRuntime = nil }
            runtimeRecord = nil
            selectedVersionTag = nil
        }
        installedVersionTags.remove(tagName)
        cachedVersions = nil
        cacheTimestamp = nil
        await logWriter.record(.init(
            level: .info, module: "WineVersionManager", eventName: "wine.version.deleted",
            wineTag: tagName, phase: "delete", result: "completed",
            messageCode: "wine.version_deleted",
            fields: ["runtimeIdentity": tagName]
        ))
    }
}
