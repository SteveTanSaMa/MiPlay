import Foundation

extension WineVersionDownloader {
    /// Reuses the same archive boundary checks as a network download. The caller's
    /// archive is never extracted in place or removed, and its claimed digest is
    /// not trusted: the staged copy must match the pinned release byte for byte.
    internal func extractVerifiedExperimentalArchive(
        _ archive: URL,
        asset: ApprovedAsset,
        staging: ManagedStaging,
        sessionID: UUID,
        retainedDiskImage: URL? = nil,
        onExtractionProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        guard let descriptor = WineRuntimeDescriptor.approved(tag: asset.tagName),
              descriptor.variant.isExperimental else {
            throw DownloaderError.assetForbidden(L10n.text("不是已批准的实验 Wine 归档"))
        }
        try validateApprovedAsset(asset)
        let values = try archive.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              Int64(values.fileSize ?? -1) == descriptor.assetSize else {
            throw DownloaderError.integrityCheckFailed(L10n.text("实验 Wine 归档大小或类型不匹配"))
        }
        try Task.checkCancellation()
        try FileManager.default.copyItem(at: archive, to: staging.archiveURL)
        try Self.verifyArchiveSHA256(at: staging.archiveURL, expected: descriptor.assetSHA256)
        return try await extractVerifiedAssetContents(archive: staging.archiveURL, staging: staging,
                                                     asset: asset, sessionID: sessionID, retainedDiskImage: retainedDiskImage,
                                                     onProgress: onExtractionProgress)
    }

    func validateRuntime(at directory: URL, descriptor: WineRuntimeDescriptor) async throws {
        try validateExtractedTree(at: directory)
        let binaries = ["bin/wine", "bin/wineserver"].map { directory.appendingPathComponent($0) }
        for executable in binaries {
            try WineGameEnvironmentStorage.requireContained(executable.resolvingSymlinksInPath(), beneath: directory.resolvingSymlinksInPath())
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw DownloaderError.extractionFailed(L10n.text("解压后未找到 wine 可执行文件"))
            }
        }
        guard let requirement = descriptor.archive.signingRequirement else { return }
        _ = try await processManager.launchAndWait(executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "-R=\(requirement)"] + binaries.map(\.path), timeout: 120)
    }

    /// Both installation paths validate the pinned archive before dispatching here.
    func extractVerifiedAssetContents(archive: URL, staging: ManagedStaging, asset: ApprovedAsset, sessionID: UUID, retainedDiskImage: URL? = nil,
                                      onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        guard let distribution = WineRuntimeDescriptor.approved(tag: asset.tagName) else {
            throw DownloaderError.assetForbidden(L10n.text("不是已批准的实验 Wine 归档"))
        }
        if let retainedDiskImage {
            try WineGameEnvironmentStorage.requireUnaliased(retainedDiskImage, beneath: staging.rootURL)
        }
        if distribution.archive.kind == .tarXZ {
            return try await extractArchive(archive: archive, staging: staging, wineTag: asset.tagName,
                                            taskID: sessionID.uuidString,
                                            expectedWrapper: asset == distribution.approvedAsset ? distribution.archive.enginePath : nil,
                                            retainedArchive: retainedDiskImage, onExtractionProgress: onProgress)
        }
        guard asset == distribution.approvedAsset,
              let appPath = distribution.archive.appPath,
              let requirement = distribution.archive.signingRequirement else {
            throw DownloaderError.assetForbidden(L10n.text("不是已批准的实验 Wine 归档"))
        }
        let destination = staging.directoryURL
        let tools = processManager
        let enginePath = distribution.archive.enginePath
        try await GraphicsComponentImporter().withReadOnlyDiskImage(archive) { volume in
            let app = volume.appendingPathComponent(appPath, isDirectory: true)
            let engine = app.appendingPathComponent(enginePath, isDirectory: true)
            try WineGameEnvironmentStorage.requireUnaliased(engine, beneath: volume)
            _ = try await tools.launchAndWait(executablePath: "/usr/bin/codesign",
                arguments: ["--verify", "--strict", "-R=\(requirement)",
                            app.path, engine.appendingPathComponent("bin/wine").path, engine.appendingPathComponent("bin/wineserver").path],
                timeout: 120)
            for file in try FileManager.default.contentsOfDirectory(at: engine, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                try FileManager.default.copyItem(at: file, to: destination.appendingPathComponent(file.lastPathComponent))
            }
        }
        try Task.checkCancellation()
        try validateExtractedTree(at: destination)
        if let retainedDiskImage {
            // Keep only the exact verified archive outside the expanded tree.
            try FileManager.default.moveItem(at: archive, to: retainedDiskImage)
        } else {
            try FileManager.default.removeItem(at: archive)
        }
        onProgress?(1)
        return destination.path
    }
}
