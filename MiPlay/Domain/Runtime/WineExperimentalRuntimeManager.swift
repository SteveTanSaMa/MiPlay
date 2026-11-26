import Foundation
import Darwin

/// Installs only the pinned experimental source, independently of the stable
/// manager's runtime/shared-prefix records. Installation never executes Wine.
public actor WineExperimentalRuntimeManager {
    private let downloader: WineVersionDownloader
    private let fileSystemRepository: GameFileSystemRepository
    private let wineRuntimeProvider: WineRuntimeProvider

    public init(downloader: WineVersionDownloader,
                fileSystemRepository: GameFileSystemRepository,
                wineRuntimeProvider: WineRuntimeProvider) {
        self.downloader = downloader
        self.fileSystemRepository = fileSystemRepository
        self.wineRuntimeProvider = wineRuntimeProvider
    }

    public func validatedRuntime(for variant: WineRuntimeVariant) async throws -> ManagedWineRuntime? {
        try Self.installedRuntime(support: await fileSystemRepository.appSupportDirectory(), variant: variant)
    }

    /// A supplied archive is copied and verified again; ownership of the caller's
    /// archive is retained. Otherwise download uses the exact pinned official URL.
    @discardableResult
    public func install(
        variant: WineRuntimeVariant,
        verifiedArchive: URL? = nil,
        sessionID: UUID = UUID(),
        onProgress: (@Sendable (WineVersionDownloader.DownloadPhase) -> Void)? = nil
    ) async throws -> ManagedWineRuntime {
        guard variant.isSelectable, variant.isExperimental, variant.isAvailable() else {
            throw invalid("所选实验版 Wine 不支持当前游戏或 macOS 版本")
        }
        let support = await fileSystemRepository.appSupportDirectory()
        // Resolve the authorized root after it exists. In particular Foundation
        // can normalize /private/tmp differently for missing and existing paths.
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let canonicalSupport = support.resolvingSymlinksInPath().standardizedFileURL
        let descriptor = variant.descriptor
        let experiment = descriptor.experimentRoot(support: canonicalSupport)
        try WineGameEnvironmentStorage.requireUnaliased(experiment, beneath: canonicalSupport)
        try FileManager.default.createDirectory(at: experiment, withIntermediateDirectories: true)
        let lock = open(experiment.appendingPathComponent(".installation.lock").path,
                        O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw invalid("无法锁定实验 Wine 安装") }
        defer { close(lock) }
        // Multiple games can select the same runtime. The first source install
        // owns this lock; other launches wait to reuse its completed install.
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw invalid("无法锁定实验 Wine 安装") }
            try await Task.sleep(for: .milliseconds(150))
        }
        try Task.checkCancellation()
        try WineRuntimeColdStorage.removeAbandonedInstallStaging(experiment: experiment)
        if let installed = try? Self.installedRuntime(support: canonicalSupport, variant: variant) { return installed }

        let source = experiment.appendingPathComponent("source", isDirectory: true)
        try WineGameEnvironmentStorage.requireUnaliased(source, beneath: canonicalSupport)
        let stagingRoot = experiment.appendingPathComponent(".staging", isDirectory: true)
        let package = stagingRoot.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        let runtimeDirectory = package.appendingPathComponent("runtime", isDirectory: true)
        try WineGameEnvironmentStorage.requireUnaliased(stagingRoot, beneath: canonicalSupport)
        try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
        let staging = try WineVersionDownloader.ManagedStaging(rootURL: stagingRoot, directoryURL: runtimeDirectory)
        defer { try? FileManager.default.removeItem(at: package) }

        let cachedArchive = WineRuntimeArchive.official(for: descriptor, support: canonicalSupport)
        let retainedArchive = cachedArchive.map { package.appendingPathComponent($0.lastPathComponent) }
        let patch = WineRuntimeArchive.patch(for: descriptor)
        let usedPatch: Bool
        if let verifiedArchive {
            usedPatch = false
            try await extractArchive(verifiedArchive, descriptor: descriptor, staging: staging,
                                     sessionID: sessionID, retainedArchive: retainedArchive, onProgress: onProgress)
        } else {
            usedPatch = try await restorePatch(patch, support: canonicalSupport, destination: runtimeDirectory,
                                               onProgress: onProgress)
            if !usedPatch {
                let reusedOfficial = try await restoreCachedArchive(
                    cachedArchive, descriptor: descriptor, staging: staging, sessionID: sessionID, onProgress: onProgress
                )
                if !reusedOfficial {
                    try await downloadArchive(descriptor, staging: staging, sessionID: sessionID,
                                              retainedArchive: retainedArchive, onProgress: onProgress)
                }
            }
        }
        try Task.checkCancellation()
        let binary = runtimeDirectory.appendingPathComponent("bin/wine")
        let server = runtimeDirectory.appendingPathComponent("bin/wineserver")
        for executable in [binary, server] {
            try WineGameEnvironmentStorage.requireContained(executable.resolvingSymlinksInPath(), beneath: runtimeDirectory)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw invalid("实验 Wine 可执行文件缺失") }
        }
        let record = Installation(schema: 1, tag: descriptor.tag, archiveSHA256: descriptor.assetSHA256,
                                  wineSHA256: try WineGameEnvironmentStorage.digest(binary))
        try JSONEncoder().encode(record).write(to: package.appendingPathComponent("installation.json"), options: .atomic)
        onProgress?(.installing)
        if let retainedArchive, let cachedArchive,
           WineGameEnvironmentStorage.exists(retainedArchive), rename(retainedArchive.path, cachedArchive.path) != 0 {
            // An unexpected cache entry must not block the verified runtime.
            // Idle eviction will run only after a usable archive is found.
            await downloader.logWriter.record(.init(
                level: .warning, module: "WineExperimentalRuntimeManager", eventName: "wine.storage",
                wineTag: descriptor.tag, phase: "cache", result: "failed", messageCode: "wine.storage.archive_not_cached"
            ))
        }
        if WineGameEnvironmentStorage.exists(source) {
            // Only a failed validation reaches replacement. Keep the old
            // directory in place until the complete verified tree is ready.
            guard renameatx_np(AT_FDCWD, package.path, AT_FDCWD, source.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try FileManager.default.moveItem(at: package, to: source)
        }
        guard let installed = try Self.installedRuntime(support: canonicalSupport, variant: variant) else {
            throw invalid("实验 Wine 安装发布失败")
        }
        if usedPatch, let cachedArchive { try? FileManager.default.removeItem(at: cachedArchive) }
        var fields = ["archiveKind": usedPatch ? "cdc" : "official"]
        if usedPatch, let patch { fields["baselineTag"] = patch.baseline.tag }
        await downloader.logWriter.record(.init(
            level: .info, module: "WineExperimentalRuntimeManager", eventName: "wine.storage",
            wineTag: descriptor.tag, phase: "restore", result: "completed", messageCode: "wine.storage.restored",
            fields: fields
        ))
        onProgress?(.completed(versionPath: installed.rootURL.path))
        return installed
    }

    private func restorePatch(_ patch: WineRuntimeArchive.Patch?, support: URL, destination: URL,
                              onProgress: (@Sendable (WineVersionDownloader.DownloadPhase) -> Void)?) async throws -> Bool {
        guard let patch else { return false }
        let baselineUse: WineRuntimeColdStorage.Lease?
        do {
            baselineUse = patch.baseline.supportsColdStorage
                ? try await WineRuntimeColdStorage.acquireUse(for: patch.baseline, support: support)
                : nil
        } catch {
            try Task.checkCancellation()
            return false
        }
        defer { withExtendedLifetime(baselineUse) {} }
        guard let baseline = try? patch.baselineURL(support: support) else { return false }
        for archive in patch.candidates(support: support)
            where FileManager.default.fileExists(atPath: archive.path) {
            do {
                onProgress?(.verifying)
                try WineCDCPatch.restore(archive: archive, expectedSize: patch.size, expectedSHA256: patch.sha256,
                                         base: baseline, destination: destination)
                try await downloader.validateRuntime(at: destination, descriptor: patch.target)
                onProgress?(.extracting(progress: 1))
                return true
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                try resetStagingRuntime(at: destination)
            }
        }
        return false
    }

    private func restoreCachedArchive(_ archive: URL?, descriptor: WineRuntimeDescriptor,
                                      staging: WineVersionDownloader.ManagedStaging, sessionID: UUID,
                                      onProgress: (@Sendable (WineVersionDownloader.DownloadPhase) -> Void)?) async throws -> Bool {
        guard let archive, FileManager.default.fileExists(atPath: archive.path) else { return false }
        do {
            try await extractArchive(archive, descriptor: descriptor, staging: staging,
                                     sessionID: sessionID, retainedArchive: nil, onProgress: onProgress)
            return true
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            try resetStagingRuntime(at: staging.directoryURL)
            return false
        }
    }

    private func extractArchive(_ archive: URL, descriptor: WineRuntimeDescriptor,
                                staging: WineVersionDownloader.ManagedStaging, sessionID: UUID,
                                retainedArchive: URL?,
                                onProgress: (@Sendable (WineVersionDownloader.DownloadPhase) -> Void)?) async throws {
        onProgress?(.verifying)
        _ = try await downloader.extractVerifiedExperimentalArchive(
            archive, asset: descriptor.approvedAsset, staging: staging, sessionID: sessionID,
            retainedDiskImage: retainedArchive, onExtractionProgress: { onProgress?(.extracting(progress: $0)) }
        )
    }

    private func downloadArchive(_ descriptor: WineRuntimeDescriptor,
                                 staging: WineVersionDownloader.ManagedStaging, sessionID: UUID, retainedArchive: URL?,
                                 onProgress: (@Sendable (WineVersionDownloader.DownloadPhase) -> Void)?) async throws {
        let phases = await downloader.downloadAndExtract(
            asset: descriptor.approvedAsset, staging: staging, sessionID: sessionID, retainedDiskImage: retainedArchive
        )
        for await phase in phases {
            try Task.checkCancellation()
            onProgress?(phase)
            switch phase {
            case .completed: return
            case .cancelled: throw CancellationError()
            case .failed(let detail), .recoveryRequired(let detail): throw invalid(detail)
            case .failedWithFailure(let failure): throw failure
            default: break
            }
        }
        try Task.checkCancellation()
        throw invalid("实验 Wine 下载未产生完成事实")
    }

    private func resetStagingRuntime(at directory: URL) throws {
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    public func cancel(sessionID: UUID) async { await downloader.cancel(sessionID: sessionID) }

    private struct Installation: Codable {
        let schema: Int
        let tag: String
        let archiveSHA256: String
        let wineSHA256: String
    }

    /// Shared with the provider so an approved tag alone cannot grant execution
    /// authority to an unrecorded source tree.
    internal nonisolated static func installedRuntime(support: URL, variant: WineRuntimeVariant) throws -> ManagedWineRuntime? {
        guard variant.isExperimental else { return nil }
        let support = support.resolvingSymlinksInPath().standardizedFileURL
        let descriptor = variant.descriptor
        let source = descriptor.experimentRoot(support: support).appendingPathComponent("source", isDirectory: true)
        try WineGameEnvironmentStorage.requireUnaliased(source, beneath: support)
        guard WineGameEnvironmentStorage.exists(source) else { return nil }
        let metadata = source.appendingPathComponent("installation.json")
        try WineGameEnvironmentStorage.requireUnaliased(metadata, beneath: source)
        let values = try metadata.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 4096 else { throw invalid("实验 Wine 安装记录无效") }
        let record = try JSONDecoder().decode(Installation.self, from: Data(contentsOf: metadata))
        let root = descriptor.sourceRoot(support: support)
        try WineGameEnvironmentStorage.requireUnaliased(root, beneath: source)
        let binary = root.appendingPathComponent("bin/wine")
        let server = root.appendingPathComponent("bin/wineserver")
        for executable in [binary, server] {
            try WineGameEnvironmentStorage.requireContained(executable.resolvingSymlinksInPath(), beneath: root)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw invalid("实验 Wine 可执行文件缺失") }
        }
        guard record.schema == 1, record.tag == descriptor.tag,
              record.archiveSHA256 == descriptor.assetSHA256,
              try WineGameEnvironmentStorage.digest(binary) == record.wineSHA256 else {
            throw invalid("实验 Wine 安装身份或 binary 校验失败")
        }
        return ManagedWineRuntime(tagName: descriptor.tag, rootURL: root)
    }

    private nonisolated static func invalid(_ detail: String) -> WineRuntimeProvider.WineError {
        .environmentNotReady(L10n.text(detail))
    }
    private nonisolated func invalid(_ detail: String) -> WineRuntimeProvider.WineError { Self.invalid(detail) }
}
