import Foundation

nonisolated struct SophonChannelSDK: Sendable {
    static let maximumArchiveSize = 128 * 1024 * 1024
    static let maximumExtractedSize: Int64 = 256 * 1024 * 1024

    let url: URL
    let archiveSize: Int
    let md5: String
}

extension SophonInstaller {
    /// Only the Bilibili SDK members are staged. In particular, legacy
    /// deletion directives in a channel ZIP do not apply to a fresh install.
    func stageChannelSDK(_ sdk: SophonChannelSDK, for game: GameType, stagedRoot: URL,
                         occupiedPaths: Set<String>, archiveCache: URL? = nil) async throws -> [(path: String, md5: String)] {
        guard let sdkDLL = game.bilibiliSDKRelativePath else {
            throw SophonProtocolError.unsupported("此游戏没有可用的 B 服渠道组件")
        }
        let manifestName = "sdk_pkg_version"
        let platformDirectory = String(sdkDLL.dropLast("PCGameSDK.dll".count)) + "BLPlatform64/"
        let legacyDirective = game == .honkaiStarRail ? "deletefiles.txt" : nil
        // The extraction subprocess cannot inherit a security-scoped grant.
        // It receives only paths in MiPlay's temporary container.
        let scratch = fm.temporaryDirectory.appendingPathComponent("bilibili-sdk-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let archive = scratch.appendingPathComponent("sdk.zip")
        let extracted = scratch.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false)
        if let archiveCache, (try? incrementalFileMatches(archiveCache, md5: sdk.md5, size: UInt64(sdk.archiveSize))) == true {
            try fm.copyItem(at: archiveCache, to: archive)
        } else {
            try await downloadChannelSDK(sdk, to: archive)
            if let archiveCache, let bytes = try? Data(contentsOf: archive, options: .mappedIfSafe) {
                // Keep only the last verified package for this client revision.
                try? bytes.write(to: archiveCache, options: .atomic)
            }
        }

        let process = ProcessManager()
        let listing = try await process.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--numeric-owner", "-tvf", archive.path], timeout: 30)
        let entries: [DXMTReleaseArchive.Entry]
        do {
            entries = try DXMTReleaseArchive.entries(from: listing).filter(\.regular)
        } catch {
            throw SophonProtocolError.corrupt("官方 B 服渠道包的归档条目无效")
        }
        let positions = entries.map { $0.path.lowercased() }
        guard Set(positions).count == entries.count,
              entries.reduce(Int64(0), { $0 + $1.size }) <= SophonChannelSDK.maximumExtractedSize else {
            throw SophonProtocolError.corrupt("官方 B 服渠道包含重复文件或展开内容过大")
        }
        let files = entries.filter { $0.path != legacyDirective }
        let paths = Set(files.map(\.path))
        guard paths.contains(sdkDLL), paths.contains(manifestName), paths.contains(where: { $0.hasPrefix(platformDirectory) }),
              files.allSatisfy({ $0.size > 0 && ($0.path == sdkDLL || $0.path == manifestName || $0.path.hasPrefix(platformDirectory)) }),
              occupiedPaths.isDisjoint(with: paths.map { $0.lowercased() }) else {
            throw SophonProtocolError.corrupt("官方 B 服渠道包的文件布局无效或与游戏资源冲突")
        }
        _ = try await process.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--no-same-owner", "--no-same-permissions", "-xf", archive.path, "-C", extracted.path, "--"] + paths.sorted(),
            timeout: 120)
        try Task.checkCancellation()

        let manifest = try safeURL(root: extracted, path: manifestName)
        let manifestHandle = try openResumeFile(manifest, writing: false)
        defer { try? manifestHandle.close() }
        let manifestData = try manifestHandle.read(upToCount: 1024 * 1024 + 1) ?? Data()
        guard !manifestData.isEmpty, manifestData.count <= 1024 * 1024 else {
            throw SophonProtocolError.corrupt("官方 B 服渠道包缺少有效文件清单")
        }
        let expected = try VersionChecker.parsePkgVersion(manifestData)
        let expectedPaths = Set(expected.map(\.remoteName))
        guard expectedPaths == paths.subtracting([manifestName]), expected.count == expectedPaths.count else {
            throw SophonProtocolError.corrupt("官方 B 服渠道包与文件清单不一致")
        }
        let archiveSizes = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.size) })
        var staged = [(manifestName, SophonMetadataClient.md5(manifestData))]
        staged.reserveCapacity(files.count)
        for entry in expected {
            guard archiveSizes[entry.remoteName] == entry.fileSize else {
                throw SophonProtocolError.corrupt("官方 B 服渠道包的文件大小无效")
            }
            staged.append((entry.remoteName, entry.md5.lowercased()))
        }
        for (path, digest) in staged {
            try Task.checkCancellation()
            let source = try safeURL(root: extracted, path: path)
            let input = try openResumeFile(source, writing: false)
            defer { try? input.close() }
            guard let size = archiveSizes[path], try input.seekToEnd() == UInt64(size),
                  try fileMD5(source, noFollow: true) == digest else {
                throw SophonProtocolError.corrupt("官方 B 服渠道组件未通过文件校验")
            }
            let destination = try safeURL(root: stagedRoot, path: path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destination)
            let output = try openResumeFile(destination, writing: true)
            defer { try? output.close() }
            try output.synchronize()
        }
        return staged
    }

    private func downloadChannelSDK(_ sdk: SophonChannelSDK, to archive: URL) async throws {
        let transport = SophonBoundedTransport(configuration: session.configuration)
        defer { transport.invalidate() }
        var request = URLRequest(url: sdk.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (data, _) = try await transport.fetch(request, limit: sdk.archiveSize, requiredStatus: 200)
        guard data.count == sdk.archiveSize, SophonMetadataClient.md5(data) == sdk.md5 else {
            throw SophonProtocolError.corrupt("官方 B 服渠道包大小或校验值不符合官方元数据")
        }
        try Task.checkCancellation()
        try data.write(to: archive, options: .atomic)
    }
}
