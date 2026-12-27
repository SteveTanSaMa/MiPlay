import Foundation

extension WineVersionDownloader {
    /// Validates the pinned archive before dispatching to the extractor; the
    /// disk image or tar tree is expanded under the managed staging directory.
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
        if distribution.archive.kind == .signedZip {
            // Keep the signed bundle and its embedded provisioning profiles intact.
            _ = try await tools.launchAndWait(executablePath: "/usr/bin/ditto",
                arguments: ["-x", "-k", archive.path, destination.path], timeout: 300)
            try validateExtractedTree(at: destination)
            let app = destination.appendingPathComponent(appPath)
            let engine = app.appendingPathComponent(enginePath)
            let loader = engine.appendingPathComponent("lib/wine/aarch64-unix/wine.app")
            for bundle in [app, loader] {
                try Task.checkCancellation()
                _ = try await tools.launchAndWait(executablePath: "/usr/bin/codesign",
                    arguments: ["--verify", "--strict", "-R=\(requirement)", bundle.path], timeout: 120)
            }
            for name in ["bin", "lib", "share"] {
                try FileManager.default.createSymbolicLink(atPath: destination.appendingPathComponent(name).path,
                    withDestinationPath: "\(appPath)/\(enginePath)/\(name)")
            }
        } else {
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
