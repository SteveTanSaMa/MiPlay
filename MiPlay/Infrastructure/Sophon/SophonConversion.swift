import Darwin
import Foundation

extension SophonInstaller {
    nonisolated struct ConversionRegions: Codable, Sendable {
        let source: GameClientRegion
        let target: GameClientRegion
    }

    private struct ConversionPlan: Codable {
        let version: Int
        let game: GameType
        let destination: String
        let regions: ConversionRegions
        let sourceVersion: String
        let targetVersion: String
        let sourceIdentity: String
        let targetIdentity: String
        let audioLanguages: [String]
        let operations: [IncrementalOperation]
    }

    private struct ConversionState: Codable {
        let planMD5: String
        var renamedData: Bool
        var completed = 0
        var active: Int?
    }

    private struct ConversionBuilds {
        let source: SophonBuild
        let target: SophonBuild
        let sourceFiles: [String: SophonFile]
        let targetFiles: [String: (SophonFile, SophonCategory)]
    }

    public func pendingConversion(destination: URL, game: GameType) throws -> (source: GameClientRegion, target: GameClientRegion)? {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        return try readConversion(root: root, game: game).map { ($0.plan.regions.source, $0.plan.regions.target) }
    }

    public func convert(game: GameType, from source: GameClientRegion, to target: GameClientRegion, destination: URL,
                        confirmedMainland: Bool = false, holding suppliedLock: SophonDirectoryLock? = nil,
                        progress: @escaping @Sendable (SophonProgress) async -> Void) async throws -> SophonInstallResult {
        let regions = ConversionRegions(source: source, target: target)
        try validateConversionRegions(regions, game: game)
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        let directoryLock = try operationLock(at: root, holding: suppliedLock)
        defer { if suppliedLock == nil { directoryLock.release() } }
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        let cache: URL?
        let plan: ConversionPlan
        var state: ConversionState
        var preparedBuilds: ConversionBuilds?
        if let existing = try readConversion(root: root, game: game) {
            guard existing.plan.regions.source == source, existing.plan.regions.target == target else {
                throw SophonProtocolError.corrupt("现有转服事务与所选区服不匹配")
            }
            plan = existing.plan
            state = existing.state
            cache = try? openConversionCache(root: root, game: game)
        } else {
            guard !hasPendingTransaction(destination: root) else {
                throw SophonProtocolError.unsupported("请先完成原有的安装或更新事务")
            }
            let evidence = GameClientRegion.inspect(game, at: root)
            guard evidence.region == source || (source == .cn && confirmedMainland && evidence.allowsMainlandConfirmation) else {
                throw SophonProtocolError.unsupported("游戏目录与待转换的源区服不匹配")
            }
            try verifyInstallation(game: game, region: source, root: root, confirmedMainland: confirmedMainland, converting: true)
            try SophonResumeCache.handoffRegion(at: root, game: game, from: source, to: target, commit: false)
            cache = try? openConversionCache(root: root, game: game)
            let sourceVersion = try installedVersion(at: root)
            let audio = try installedAudioLanguages(game: game, region: source, root: root)
            await progress(.init(fractionCompleted: nil, message: "正在比较源区服及目标区服的官方文件清单", bytesCompleted: 0, bytesTotal: nil))
            let builds = try await conversionBuilds(game: game, regions: regions, root: root, audio: audio, sourceVersion: sourceVersion)
            (plan, state) = try await prepareConversion(game: game, regions: regions, root: root, builds: builds,
                                                        audio: audio, cache: cache, progress: progress)
            preparedBuilds = builds
        }
        try recoverConversionFile(plan, state: &state, root: root, cache: cache)
        if state.completed == plan.operations.count {
            return try verifyConversion(plan, root: root)
        }

        let pending = plan.operations.dropFirst(state.completed)
        let builds: ConversionBuilds?
        if pending.contains(where: { $0.category != nil }) {
            if let preparedBuilds {
                builds = preparedBuilds
            } else {
                builds = try await conversionBuilds(game: game, regions: regions, root: root, audio: Set(plan.audioLanguages),
                                                     sourceVersion: plan.sourceVersion, targetVersion: plan.targetVersion)
            }
            guard let builds, try conversionIdentity(builds.source) == plan.sourceIdentity,
                  try conversionIdentity(builds.target) == plan.targetIdentity else {
                throw SophonProtocolError.corrupt("原转服版本的官方清单已变化，已保留事务")
            }
            for op in pending where op.category != nil {
                guard let (file, category) = builds.targetFiles[op.path.lowercased()], file.path == op.path,
                      file.md5.lowercased() == op.md5, file.size == op.size, category.id == op.category else {
                    throw SophonProtocolError.corrupt("转服文件与已记录的官方清单不匹配")
                }
            }
        } else { builds = nil }

        try Task.checkCancellation()
        try renameConversionData(plan, state: &state, root: root)
        while state.completed < plan.operations.count {
            let index = state.completed
            let identityIndex = plan.operations.count - 2
            if index <= identityIndex { try Task.checkCancellation() }
            let op = plan.operations[index]
            let staged = try safeURL(root: work.appendingPathComponent("staged"), path: op.path)
            if let builds, let (file, category) = builds.targetFiles[op.path.lowercased()], op.category != nil,
               try !incrementalFileMatches(staged, md5: op.md5, size: op.size) {
                let sourcePath = conversionLocalSource(for: file.path, plan: plan, builds: builds)
                try await stageConversionFile(file, category: category, sourcePath: sourcePath, root: root, staged: staged,
                                              plan: plan, cache: cache, progress: progress)
            }
            if index >= identityIndex {
                await progress(.init(fractionCompleted: 0.99, message: ScheduledTask.sophonCommitPhaseDescription,
                                     bytesCompleted: 0, bytesTotal: nil))
            }
            if index < identityIndex { try Task.checkCancellation() }
            state.active = index
            try saveConversionState(state, work: work)
            try publishStagedFile(op, root: root)
            state.completed += 1
            state.active = nil
            try saveConversionState(state, work: work)
            try releaseConversionBackup(op, plan: plan, root: root, cache: cache)
            if state.completed < identityIndex {
                await progress(.init(fractionCompleted: Double(state.completed) / Double(plan.operations.count),
                    message: L10n.text("已转换 %@/%@ 个文件", String(state.completed), String(plan.operations.count)),
                    bytesCompleted: 0, bytesTotal: nil))
            }
        }
        return try verifyConversion(plan, root: root)
    }

    public func finalizeConversion(destination: URL, game: GameType, from source: GameClientRegion, to target: GameClientRegion,
                                   holding suppliedLock: SophonDirectoryLock? = nil) throws {
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        let lock = try operationLock(at: root, holding: suppliedLock)
        defer { if suppliedLock == nil { lock.release() } }
        guard let (plan, state) = try readConversion(root: root, game: game) else { return }
        guard plan.regions.source == source, plan.regions.target == target, state.active == nil,
              state.completed == plan.operations.count else {
            throw SophonProtocolError.corrupt("转服未完成或目标区服不匹配")
        }
        _ = try verifyConversion(plan, root: root)
        try SophonResumeCache.handoffRegion(at: root, game: game, from: source, to: target, commit: true)
        let resumeRoot = root.appendingPathComponent(Self.resumeDirectoryName, isDirectory: true)
        if fm.fileExists(atPath: resumeRoot.path) { try syncIncrementalDirectory(resumeRoot) }
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        let retired = root.appendingPathComponent(".miplay-sophon-conversion-retired-\(UUID().uuidString)", isDirectory: true)
        try conversionRename(from: work, to: retired)
        try? fm.removeItem(at: retired)
    }

    private func validateConversionRegions(_ regions: ConversionRegions, game: GameType) throws {
        guard regions.source != regions.target, game != .petitPlanet,
              game.officialGameID(for: regions.source) != nil, game.officialGameID(for: regions.target) != nil else {
            throw SophonProtocolError.unsupported("无法在所选区服之间转换此客户端")
        }
    }

    private func conversionDataTrees(_ game: GameType, _ regions: ConversionRegions) -> (source: String, target: String)? {
        guard game == .genshinImpact, (regions.source == .global) != (regions.target == .global) else { return nil }
        return regions.source == .global ? ("GenshinImpact_Data", "YuanShen_Data") : ("YuanShen_Data", "GenshinImpact_Data")
    }

    private func convertedPath(_ path: String, game: GameType, regions: ConversionRegions) -> String {
        guard let trees = conversionDataTrees(game, regions), path.hasPrefix(trees.source + "/") else { return path }
        return trees.target + path.dropFirst(trees.source.count)
    }

    private func conversionIdentity(_ build: SophonBuild) throws -> String {
        try resumeContextIdentity(game: build.game, mode: "convert", sourceVersion: "", build: build)
    }

    private func conversionBuilds(game: GameType, regions: ConversionRegions, root: URL, audio: Set<String>,
                                 sourceVersion: String, targetVersion: String? = nil) async throws -> ConversionBuilds {
        async let source = metadata.fetchBuild(for: game, region: regions.source, audioLanguages: audio, version: sourceVersion)
        async let target = metadata.fetchBuild(for: game, region: regions.target, audioLanguages: audio, version: targetVersion)
        let (sourceBuild, targetBuild) = try await (source, target)
        let (sourceEntries, sourceFiles) = try await loadFiles(build: sourceBuild, root: root, emptyInstallRoot: true)
        let targetEntries: [(SophonFile, SophonCategory)]
        if sourceBuild.categories.map({ "\($0.id):\($0.manifestMD5)" }).sorted() ==
            targetBuild.categories.map({ "\($0.id):\($0.manifestMD5)" }).sorted() {
            let categories = Dictionary(uniqueKeysWithValues: targetBuild.categories.map { ($0.id, $0) })
            // Identical official manifests need only be transferred once.
            targetEntries = try sourceEntries.map { file, category in
                guard let targetCategory = categories[category.id] else { throw SophonProtocolError.corrupt("转服清单分类不匹配") }
                return (file, targetCategory)
            }
        } else {
            (targetEntries, _) = try await loadFiles(build: targetBuild, root: root, emptyInstallRoot: true)
        }
        var remapped = [String: SophonFile]()
        for file in sourceFiles.values {
            let path = convertedPath(file.path, game: game, regions: regions).lowercased()
            guard remapped.updateValue(file, forKey: path) == nil else {
                throw SophonProtocolError.corrupt("源区服资源在转换后产生路径冲突")
            }
        }
        var targets = [String: (SophonFile, SophonCategory)]()
        for (file, category) in targetEntries { targets[file.path.lowercased()] = (file, category) }
        let targetExe = SophonGameProfile.executable(for: game, region: regions.target)
        guard targets[targetExe.lowercased()] != nil else { throw SophonProtocolError.corrupt("目标区服缺少官方游戏程序") }
        return ConversionBuilds(source: sourceBuild, target: targetBuild, sourceFiles: remapped, targetFiles: targets)
    }

    private func prepareConversion(game: GameType, regions: ConversionRegions, root: URL, builds: ConversionBuilds,
                                   audio: Set<String>, cache: URL?, progress: @escaping @Sendable (SophonProgress) async -> Void) async throws
        -> (ConversionPlan, ConversionState) {
        if let trees = conversionDataTrees(game, regions) {
            guard try conversionDirectoryExists(root: root, name: trees.source),
                  try !conversionDirectoryExists(root: root, name: trees.target) else {
                throw SophonProtocolError.corrupt("游戏数据目录缺失或目标目录已经存在")
            }
        }
        let preparation = root.appendingPathComponent(".miplay-sophon-conversion-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: preparation, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: preparation) }
        let staged = preparation.appendingPathComponent("staged", isDirectory: true)
        try fm.createDirectory(at: staged, withIntermediateDirectories: false)
        try fm.createDirectory(at: preparation.appendingPathComponent("backup", isDirectory: true), withIntermediateDirectories: false)

        var operations: [IncrementalOperation] = []
        for (index, target) in builds.targetFiles.values.sorted(by: { $0.0.path < $1.0.path }).enumerated() {
            try Task.checkCancellation()
            let (file, category) = target
            let sourceFile = builds.sourceFiles[file.path.lowercased()]
            let sourcePath = sourceFile?.path ?? originalConversionPath(file.path, game: game, regions: regions)
            let original = try safeURL(root: root, path: sourcePath)
            let size = try conversionFileSize(original)
            if let sourceFile, size == sourceFile.size, sourceFile.size == file.size,
               sourceFile.md5.lowercased() == file.md5.lowercased() {
                continue
            }
            let oldMD5 = try size.map { _ in try fileMD5(original, noFollow: true) }
            if oldMD5 == file.md5.lowercased(), size == file.size { continue }
            if oldMD5 != nil, sourceFile == nil {
                throw SophonProtocolError.corrupt(L10n.text("目标路径已有不属于源区服的文件：%@", file.path))
            }
            operations.append(.init(path: file.path, size: file.size, md5: file.md5.lowercased(), originalMD5: oldMD5,
                                    category: category.id, patch: nil, deletion: false))
            if index % 250 == 0 {
                await progress(.init(fractionCompleted: nil, message: "正在检查转服差异文件", bytesCompleted: 0, bytesTotal: nil))
            }
        }
        let oldExe = SophonGameProfile.executable(for: game, region: regions.source)
        for file in builds.sourceFiles.values where builds.targetFiles[convertedPath(file.path, game: game, regions: regions).lowercased()] == nil {
            try Task.checkCancellation()
            let original = try safeURL(root: root, path: file.path)
            let actualSize = try conversionFileSize(original)
            guard actualSize != nil else { continue }
            if try actualSize != file.size || fileMD5(original, noFollow: true) != file.md5.lowercased() {
                if file.path.caseInsensitiveCompare(oldExe) == .orderedSame {
                    throw SophonProtocolError.corrupt("源区服游戏程序与官方清单不符，请先修复游戏")
                }
                // A source-only file modified outside the launcher is preserved.
                continue
            }
            let path = convertedPath(file.path, game: game, regions: regions)
            operations.append(.init(path: path, size: 0, md5: "", originalMD5: file.md5.lowercased(),
                                    category: nil, patch: nil, deletion: true))
        }
        if regions.source == .channel {
            operations += try channelRemovalOperations(game: game, root: root, targetPaths: Set(builds.targetFiles.keys), regions: regions)
        }
        if regions.target == .channel {
            await progress(.init(fractionCompleted: nil, message: "正在准备 B 服官方渠道组件", bytesCompleted: 0, bytesTotal: nil))
            let sdk = try await metadata.fetchChannelSDK(for: game)
            let archiveCache = cache.flatMap { try? conversionArchiveCacheURL(root: $0, version: builds.target.version, sdk: sdk) }
            let assets = try await stageChannelSDK(sdk, for: game, stagedRoot: staged,
                occupiedPaths: Set(builds.targetFiles.keys), archiveCache: archiveCache)
            for (path, md5) in assets {
                let original = try safeURL(root: root, path: originalConversionPath(path, game: game, regions: regions))
                guard try conversionFileSize(original) == nil else {
                    throw SophonProtocolError.corrupt(L10n.text("B 服渠道组件路径已被占用：%@", path))
                }
                let stagedFile = try safeURL(root: staged, path: path)
                guard let size = try conversionFileSize(stagedFile) else { throw SophonProtocolError.corrupt("缺少已校验的 B 服组件") }
                operations.append(.init(path: path, size: size, md5: md5, originalMD5: nil, category: nil, patch: nil, deletion: false))
            }
        }
        // Reclaim obsolete managed files before staging new resources. Keep
        // the old executable until its replacement can reuse local chunks.
        func phase(_ operation: IncrementalOperation) -> Int {
            guard operation.deletion else { return 1 }
            if operation.path.caseInsensitiveCompare(oldExe) == .orderedSame || operation.path == "sdk_pkg_version" ||
                operation.path.contains("/BLPlatform64/") || operation.path.hasSuffix("/PCGameSDK.dll") { return 2 }
            return 0
        }
        operations.sort { lhs, rhs in
            let left = phase(lhs), right = phase(rhs)
            return left == right ? lhs.path < rhs.path : left < right
        }
        let oldConfig = try boundedConversionData(try safeURL(root: root, path: "config.ini"), limit: 1024 * 1024)
        let newConfig = try conversionConfig(game: game, region: regions.target, version: builds.target.version, existing: oldConfig)
        let markerPath = ".miplay-sophon-install.json"
        let markerURL = try safeURL(root: root, path: markerPath)
        let oldMarker = try conversionFileSize(markerURL).map { _ in try fileMD5(markerURL, noFollow: true) }
        let marker = try JSONSerialization.data(withJSONObject: ["game": game.rawValue, "region": regions.target.rawValue], options: .sortedKeys)
        for (path, data, oldMD5) in [("config.ini", newConfig, SophonMetadataClient.md5(oldConfig) as String?), (markerPath, marker, oldMarker)] {
            let file = try safeURL(root: staged, path: path)
            try data.write(to: file, options: .atomic)
            try synchronizeConversionFile(file)
            operations.append(.init(path: path, size: UInt64(data.count), md5: SophonMetadataClient.md5(data), originalMD5: oldMD5,
                                    category: nil, patch: nil, deletion: false))
        }
        let plan = ConversionPlan(version: 3, game: game, destination: root.path, regions: regions,
            sourceVersion: builds.source.version, targetVersion: builds.target.version,
            sourceIdentity: try conversionIdentity(builds.source), targetIdentity: try conversionIdentity(builds.target),
            audioLanguages: audio.sorted(), operations: operations)
        try validateConversionPlan(plan, game: game, root: root)
        let data = try JSONEncoder().encode(plan)
        let planURL = preparation.appendingPathComponent("journal.json")
        try data.write(to: planURL, options: .atomic)
        try synchronizeConversionFile(planURL)
        let state = ConversionState(planMD5: SophonMetadataClient.md5(data), renamedData: conversionDataTrees(game, regions) == nil)
        try saveConversionState(state, work: preparation)
        try syncIncrementalDirectory(staged)
        try Task.checkCancellation()
        try conversionRename(from: preparation, to: root.appendingPathComponent(transactionName, isDirectory: true))
        return (plan, state)
    }

    private func originalConversionPath(_ path: String, game: GameType, regions: ConversionRegions) -> String {
        convertedPath(path, game: game, regions: .init(source: regions.target, target: regions.source))
    }

    private func conversionLocalSource(for path: String, plan: ConversionPlan, builds: ConversionBuilds) -> (path: String, file: SophonFile)? {
        if let file = builds.sourceFiles[path.lowercased()] { return (path, file) }
        let targetExe = SophonGameProfile.executable(for: plan.game, region: plan.regions.target)
        let sourceExe = SophonGameProfile.executable(for: plan.game, region: plan.regions.source)
        guard path.caseInsensitiveCompare(targetExe) == .orderedSame, let file = builds.sourceFiles[sourceExe.lowercased()] else { return nil }
        return (sourceExe, file)
    }

    private func stageConversionFile(_ file: SophonFile, category: SophonCategory, sourcePath: (path: String, file: SophonFile)?,
                                     root: URL, staged: URL, plan: ConversionPlan, cache: URL?,
                                     progress: @escaping @Sendable (SophonProgress) async -> Void) async throws {
        if try conversionFileSize(staged) != nil { try fm.removeItem(at: staged) }
        try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let cache, (try? stageCachedConversionAsset(cache, region: plan.regions.target, version: plan.targetVersion,
                                                       path: file.path, size: file.size, md5: file.md5, to: staged)) == true { return }
        if try incrementalFileMatches(staged, md5: file.md5, size: file.size) { return }
        if try conversionFileSize(staged) != nil { try fm.removeItem(at: staged) }
        guard file.size <= (try preDownloadAvailableBytes(root)) else {
            throw SophonProtocolError.unsupported("磁盘空间不足以暂存当前差异文件，已保留转服进度")
        }
        let sourceURL = try sourcePath.map { try safeURL(root: root, path: $0.path) }
        let source = sourceURL.flatMap { try? openResumeFile($0, writing: false) }
        defer { try? source?.close() }
        struct ChunkKey: Hashable { let digest: String; let size: UInt64 }
        var offsets = [ChunkKey: UInt64]()
        for chunk in sourcePath?.file.chunks ?? [] {
            offsets[ChunkKey(digest: chunk.md5.lowercased(), size: chunk.uncompressedSize)] = chunk.offset
        }
        try createResumeFile(staged)
        let output = try openResumeFile(staged, writing: true)
        defer { try? output.close() }
        var downloaded: Int64 = 0
        for chunk in file.chunks.sorted(by: { $0.offset < $1.offset }) {
            try Task.checkCancellation()
            let key = ChunkKey(digest: chunk.md5.lowercased(), size: chunk.uncompressedSize)
            var bytes: Data?
            if let source, let offset = offsets[key], let length = Int(exactly: chunk.uncompressedSize) {
                try source.seek(toOffset: offset)
                if let local = try source.read(upToCount: length), local.count == length, SophonMetadataClient.md5(local) == key.digest {
                    bytes = local
                }
            }
            if let bytes {
                try output.write(contentsOf: bytes)
            } else {
                let downloadedBytes = try await Self.downloadChunk(chunk, category: category, transport: chunkTransport)
                guard let compressedSize = Int64(exactly: chunk.compressedSize), downloaded <= Int64.max - compressedSize else {
                    throw SophonProtocolError.corrupt("资源大小溢出")
                }
                downloaded += compressedSize
                try output.write(contentsOf: downloadedBytes)
            }
        }
        try output.synchronize()
        try syncIncrementalDirectory(staged.deletingLastPathComponent())
        guard try incrementalFileMatches(staged, md5: file.md5, size: file.size) else {
            throw SophonProtocolError.corrupt(L10n.text("转服文件校验失败：%@", file.path))
        }
        if downloaded > 0 {
            await progress(.init(fractionCompleted: nil, message: L10n.text("已下载差异文件 %@", file.path),
                                 bytesCompleted: downloaded, bytesTotal: downloaded))
        }
    }

    private func channelRemovalOperations(game: GameType, root: URL, targetPaths: Set<String>, regions: ConversionRegions) throws
        -> [IncrementalOperation] {
        let sdkManifest = "sdk_pkg_version"
        let sdkPath = try safeURL(root: root, path: sdkManifest)
        let manifest = try boundedConversionData(sdkPath, limit: 1024 * 1024)
        guard let dll = game.bilibiliSDKRelativePath else { throw SophonProtocolError.corrupt("缺少 B 服 SDK 路径") }
        let platform = String(dll.dropLast("PCGameSDK.dll".count)) + "BLPlatform64/"
        let entries = try VersionChecker.parsePkgVersion(manifest)
        guard entries.count <= 2_000, entries.contains(where: { $0.remoteName == dll }) else {
            throw SophonProtocolError.corrupt("B 服 SDK 文件清单缺少必要条目")
        }
        var seen = Set<String>()
        var operations: [IncrementalOperation] = []
        for entry in entries {
            let path = entry.remoteName
            guard seen.insert(path.lowercased()).inserted, path == dll || path.hasPrefix(platform) else {
                throw SophonProtocolError.corrupt("B 服 SDK 文件清单包含非渠道组件路径")
            }
            let moved = convertedPath(path, game: game, regions: regions)
            guard !targetPaths.contains(moved.lowercased()) else { continue }
            let existing = try safeURL(root: root, path: path)
            let md5 = entry.md5.lowercased()
            if try incrementalFileMatches(existing, md5: md5, size: UInt64(entry.fileSize)) {
                operations.append(.init(path: moved, size: 0, md5: "", originalMD5: md5,
                                        category: nil, patch: nil, deletion: true))
            } else if path == dll {
                throw SophonProtocolError.corrupt("B 服登录 DLL 与已安装的 SDK 清单不符，请先通过官方启动器修复")
            }
        }
        guard !targetPaths.contains(sdkManifest) else {
            throw SophonProtocolError.corrupt("B 服 SDK 与目标官方清单发生冲突")
        }
        operations.append(.init(path: sdkManifest, size: 0, md5: "", originalMD5: SophonMetadataClient.md5(manifest),
                                category: nil, patch: nil, deletion: true))
        return operations
    }

    private func conversionConfig(game: GameType, region: GameClientRegion, version: String, existing: Data) throws -> Data {
        let generated = try updatedConfig(mode: .install, game: game, region: region, version: version, sourceVersion: "", existing: nil)
        guard var template = String(data: generated, encoding: .utf8), var original = String(data: existing, encoding: .utf8) else {
            throw SophonProtocolError.corrupt("游戏配置不是有效文本")
        }
        if region == .cn {
            let biz = game.definition.mainlandBiz
            let accounts = #"uapc={"\#(biz)":{"uapc":""},"hyp":{"uapc":""}}"#
            template += "game_biz=\(biz)\r\n\(accounts)\r\n"
        }
        if original.hasPrefix("\u{feff}") { original.removeFirst() }
        let removed: Set<String> = ["game_version", "channel", "sub_channel", "cps", "game_biz", "uapc", "sdk_version", "plugin_version"]
        var general: [String] = []
        var sections: [String] = []
        var inGeneral = true
        var sawGeneral = false
        for line in original.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("["), text.hasSuffix("]") {
                inGeneral = text.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).lowercased() == "general"
                if inGeneral {
                    guard !sawGeneral else { throw SophonProtocolError.corrupt("游戏配置包含重复的 General 段") }
                    sawGeneral = true
                    continue
                }
            }
            if inGeneral, let equal = text.firstIndex(of: "="), removed.contains(text[..<equal].trimmingCharacters(in: .whitespaces).lowercased()) {
                continue
            }
            guard !line.isEmpty else { continue }
            if inGeneral { general.append(line) } else { sections.append(line) }
        }
        return Data((template + (general + sections).joined(separator: "\r\n") + "\r\n").utf8)
    }

    private func readConversion(root: URL, game: GameType) throws -> (plan: ConversionPlan, state: ConversionState)? {
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        guard try conversionDirectoryExists(root: root, name: transactionName, allowReserved: true) else { return nil }
        let bytes = try boundedConversionData(try safeURL(root: work, path: "journal.json"), limit: 64 * 1024 * 1024)
        let header = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        guard let version = header?["version"] as? Int else { throw SophonProtocolError.corrupt("事务记录版本无效") }
        guard version == 3 else { return nil }
        let plan = try JSONDecoder().decode(ConversionPlan.self, from: bytes)
        try validateConversionPlan(plan, game: game, root: root)
        let stateBytes = try boundedConversionData(try safeURL(root: work, path: "conversion-state.json"), limit: 4_096)
        let state = try JSONDecoder().decode(ConversionState.self, from: stateBytes)
        guard state.planMD5 == SophonMetadataClient.md5(bytes), (0...plan.operations.count).contains(state.completed),
              state.active == nil || (state.active == state.completed && state.completed < plan.operations.count),
              state.renamedData || (state.active == nil && state.completed == 0) else {
            throw SophonProtocolError.corrupt("转服事务进度无效")
        }
        return (plan, state)
    }

    private func validateConversionPlan(_ plan: ConversionPlan, game: GameType, root: URL) throws {
        try validateConversionRegions(plan.regions, game: game)
        guard plan.version == 3, plan.game == game, plan.destination == root.path,
              !plan.sourceIdentity.isEmpty, !plan.targetIdentity.isEmpty,
              !plan.sourceVersion.isEmpty, !plan.targetVersion.isEmpty,
              !plan.audioLanguages.isEmpty, Set(plan.audioLanguages).isSubset(of: ["zh-cn", "en-us", "ja-jp", "ko-kr"]),
              (2...200_000).contains(plan.operations.count), plan.operations.suffix(2).map(\.path) == ["config.ini", ".miplay-sophon-install.json"] else {
            throw SophonProtocolError.corrupt("转服事务与游戏目录不匹配")
        }
        _ = try SophonMetadataClient.compareVersions(plan.sourceVersion, plan.targetVersion)
        var seen = Set<String>()
        for operation in plan.operations {
            _ = try safeURL(root: root, path: operation.path)
            let path = operation.path.lowercased()
            guard seen.insert(path).inserted, operation.size <= UInt64(Int64.max), operation.patch == nil,
                  operation.originalMD5 == nil || SophonPatchClient.isMD5(operation.originalMD5!),
                  operation.deletion ? operation.originalMD5 != nil && operation.md5.isEmpty && operation.category == nil :
                    SophonPatchClient.isMD5(operation.md5) else {
                throw SophonProtocolError.corrupt("转服事务包含无效文件操作")
            }
            if path == "config.ini" || path == ".miplay-sophon-install.json" {
                guard !operation.deletion, operation.category == nil, operation.size <= 1024 * 1024 else {
                    throw SophonProtocolError.corrupt("转服事务配置操作无效")
                }
            }
        }
    }

    private func saveConversionState(_ state: ConversionState, work: URL) throws {
        let url = try safeURL(root: work, path: "conversion-state.json")
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        try synchronizeConversionFile(url)
        try syncIncrementalDirectory(work)
    }

    private func renameConversionData(_ plan: ConversionPlan, state: inout ConversionState, root: URL) throws {
        guard let trees = conversionDataTrees(plan.game, plan.regions) else { return }
        let source = try conversionDirectoryExists(root: root, name: trees.source)
        let target = try conversionDirectoryExists(root: root, name: trees.target)
        if state.renamedData {
            guard !source, target else { throw SophonProtocolError.corrupt("已转换的数据目录发生变化") }
            return
        }
        guard source != target else { throw SophonProtocolError.corrupt("无法恢复游戏数据目录重命名") }
        if source {
            try conversionRename(from: try safeURL(root: root, path: trees.source), to: try safeURL(root: root, path: trees.target))
        }
        state.renamedData = true
        try saveConversionState(state, work: root.appendingPathComponent(transactionName))
    }

    private func recoverConversionFile(_ plan: ConversionPlan, state: inout ConversionState, root: URL, cache: URL?) throws {
        let work = root.appendingPathComponent(transactionName, isDirectory: true)
        if let index = state.active {
            let op = plan.operations[index]
            let target = try safeURL(root: root, path: op.path)
            let backup = try safeURL(root: work.appendingPathComponent("backup"), path: op.path)
            let staged = try safeURL(root: work.appendingPathComponent("staged"), path: op.path)
            if !op.deletion, try incrementalFileMatches(target, md5: op.md5, size: op.size),
               !fm.fileExists(atPath: staged.path) || op.md5 == op.originalMD5 {
                state.completed += 1
            } else if op.deletion, try conversionFileSize(target) == nil, let md5 = op.originalMD5,
                      try incrementalFileMatches(backup, md5: md5) {
                state.completed += 1
            } else if try op.deletion || incrementalFileMatches(staged, md5: op.md5, size: op.size) {
                try publishStagedFile(op, root: root)
                state.completed += 1
            } else {
                if let md5 = op.originalMD5, try conversionFileSize(target) == nil,
                   try incrementalFileMatches(backup, md5: md5) {
                    try conversionRename(from: backup, to: target)
                }
                if let md5 = op.originalMD5 {
                    guard try incrementalFileMatches(target, md5: md5) else { throw SophonProtocolError.corrupt("原文件在转服中断期间发生变化") }
                } else if try conversionFileSize(target) != nil {
                    throw SophonProtocolError.corrupt("转服目标文件在事务中断期间被占用")
                }
            }
            state.active = nil
            try saveConversionState(state, work: work)
        }
        if state.completed > 0 {
            try releaseConversionBackup(plan.operations[state.completed - 1], plan: plan, root: root, cache: cache)
        }
    }

    private func releaseConversionBackup(_ op: IncrementalOperation, plan: ConversionPlan, root: URL, cache: URL?) throws {
        let backupDir = root.appendingPathComponent(transactionName).appendingPathComponent("backup")
        let backup = try safeURL(root: backupDir, path: op.path)
        guard let size = try conversionFileSize(backup) else { return }
        guard let md5 = op.originalMD5, try incrementalFileMatches(backup, md5: md5) else {
            throw SophonProtocolError.corrupt("转服备份内容发生变化")
        }
        if let cache, (op.category != nil || op.deletion), !op.path.contains("/BLPlatform64/"), !op.path.hasSuffix("/PCGameSDK.dll") {
            let originalPath = originalConversionPath(op.path, game: plan.game, regions: plan.regions)
            _ = try? retainConversionAsset(cache, region: plan.regions.source, version: plan.sourceVersion,
                                           path: originalPath, size: size, md5: md5, backup: backup)
        }
        if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
        try syncIncrementalDirectory(backup.deletingLastPathComponent())
    }

    private func verifyConversion(_ plan: ConversionPlan, root: URL) throws -> SophonInstallResult {
        if let trees = conversionDataTrees(plan.game, plan.regions) {
            guard try !conversionDirectoryExists(root: root, name: trees.source),
                  try conversionDirectoryExists(root: root, name: trees.target) else {
                throw SophonProtocolError.corrupt("转服后的游戏数据目录不匹配")
            }
        }
        for op in plan.operations.suffix(2) {
            guard try incrementalFileMatches(try safeURL(root: root, path: op.path), md5: op.md5, size: op.size) else {
                throw SophonProtocolError.corrupt("转服后的配置与事务记录不一致")
            }
        }
        try verifyInstallation(game: plan.game, region: plan.regions.target, root: root, confirmedMainland: false)
        guard try installedVersion(at: root) == plan.targetVersion else { throw SophonProtocolError.corrupt("转服后的游戏版本不匹配") }
        return SophonInstallResult(version: plan.targetVersion)
    }

    private func conversionDirectoryExists(root: URL, name: String, allowReserved: Bool = false) throws -> Bool {
        let url = allowReserved ? root.appendingPathComponent(name, isDirectory: true) : try safeURL(root: root, path: name)
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw SophonProtocolError.corrupt("无法检查转服目录")
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw SophonProtocolError.corrupt("转服路径必须是普通目录") }
        return true
    }

    func conversionFileSize(_ url: URL) throws -> UInt64? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw SophonProtocolError.corrupt("无法检查转服文件")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw SophonProtocolError.corrupt("转服路径包含无效文件") }
        return UInt64(info.st_size)
    }

    func boundedConversionData(_ url: URL, limit: Int) throws -> Data {
        let handle = try openResumeFile(url, writing: false)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: limit + 1), !bytes.isEmpty, bytes.count <= limit else {
            throw SophonProtocolError.corrupt("转服元数据为空或超过允许大小")
        }
        return bytes
    }

    func synchronizeConversionFile(_ url: URL) throws {
        let handle = try openResumeFile(url, writing: false)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    func conversionRename(from source: URL, to target: URL) throws {
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == ENOTSUP || errno == ENOSYS || errno == EINVAL else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var info = stat()
            guard lstat(target.path, &info) != 0, errno == ENOENT, rename(source.path, target.path) == 0 else {
                throw SophonProtocolError.corrupt("转服路径被占用或无法在同一磁盘重命名")
            }
        }
        try syncIncrementalDirectory(source.deletingLastPathComponent())
        if source.deletingLastPathComponent() != target.deletingLastPathComponent() {
            try syncIncrementalDirectory(target.deletingLastPathComponent())
        }
    }
}
