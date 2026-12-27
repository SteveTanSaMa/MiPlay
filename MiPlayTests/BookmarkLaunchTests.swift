// Source: Implementation maintenance split -> bookmark, authorization, and launch validation
import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    func testLaunchTargetUsesCanonicalGlobalGenshinExecutableAndRejectsConflicts() throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let type = GameType.genshinImpact
        let config = root.appendingPathComponent("config.ini")
        let globalExecutable = root.appendingPathComponent("GenshinImpact.exe")
        let mainlandExecutable = root.appendingPathComponent("YuanShen.exe")
        try Data("[General]\ngame_version=7.2.0\nchannel=1\nsub_channel=0\ncps=hoyoverse\ngame_biz=hk4e_global\n".utf8)
            .write(to: config)
        try Data([1]).write(to: globalExecutable)
        var game = Game(id: type.rawValue, type: type, location: nil, clientRegion: .unknown,
                        state: .installed, version: "7.2.0", lastLaunchDate: nil, solutionApplications: [])

        let detected = try PreLaunchValidator.launchTarget(for: game, at: root)
        XCTAssertEqual(detected.executablePath, globalExecutable.path)
        XCTAssertEqual(detected.region, .global)

        game.clientRegion = .cn
        XCTAssertThrowsError(try PreLaunchValidator.launchTarget(for: game, at: root))

        game.clientRegion = .global
        try Data([2]).write(to: mainlandExecutable)
        XCTAssertThrowsError(try PreLaunchValidator.launchTarget(for: game, at: root))
        game.clientRegion = .unknown
        XCTAssertThrowsError(try PreLaunchValidator.launchTarget(for: game, at: root))

        try FileManager.default.removeItem(at: globalExecutable)
        try FileManager.default.removeItem(at: config)
        let legacy = try PreLaunchValidator.launchTarget(for: game, at: root)
        XCTAssertEqual(legacy.executablePath, mainlandExecutable.path)
    }

    func testLaunchTargetReadsDiskRegionWhenClientsShareAnExecutableName() throws {
        let cases: [(GameType, String, String)] = [
            (.honkaiStarRail, "StarRail.exe", "hkrpg_global"),
            (.zenlessZoneZero, "ZenlessZoneZero.exe", "nap_global")
        ]
        for (type, executableName, biz) in cases {
            let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: root) }
            let executable = root.appendingPathComponent(executableName)
            let config = root.appendingPathComponent("config.ini")
            try Data([1]).write(to: executable)
            var game = Game(id: type.rawValue, type: type, location: nil, state: .installed,
                            version: nil, lastLaunchDate: nil, solutionApplications: [])

            let legacy = try PreLaunchValidator.launchTarget(for: game, at: root)
            XCTAssertEqual(legacy.executablePath, executable.path)
            XCTAssertEqual(legacy.region, .unknown)

            try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=0\ncps=hoyoverse\ngame_biz=\(biz)\n".utf8)
                .write(to: config)
            let global = try PreLaunchValidator.launchTarget(for: game, at: root)
            XCTAssertEqual(global.executablePath, executable.path)
            XCTAssertEqual(global.region, .global)

            game.clientRegion = .cn
            XCTAssertThrowsError(try PreLaunchValidator.launchTarget(for: game, at: root))
        }
    }

    func testGlobalLaunchPreflightBindsTheManifestAndRecoversItsVulkanFile() async throws {
        try XCTSkipUnless(WineRuntimeVariant.wine1122X86_64.isAvailable())
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let type = GameType.genshinImpact
        let version = "7.2.0"
        let executableName = "GenshinImpact.exe"
        let pluginPath = "GenshinImpact_Data/Plugins/vulkan-1.dll"
        let plugin = root.appendingPathComponent(pluginPath)
        let backup = plugin.appendingPathExtension("miplay-launch-bak")
        let obsoleteDirectory = root.appendingPathComponent("Genshin Impact Game", isDirectory: true)
        try FileManager.default.createDirectory(at: plugin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: obsoleteDirectory, withIntermediateDirectories: true)
        let executable = Data("global executable fixture".utf8)
        let loader = Data("global Vulkan fixture".utf8)
        try executable.write(to: root.appendingPathComponent(executableName))
        try loader.write(to: backup)
        try Data([1]).write(to: obsoleteDirectory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=\(version)\nchannel=1\nsub_channel=0\ncps=hoyoverse\ngame_biz=hk4e_global\n".utf8)
            .write(to: root.appendingPathComponent("config.ini"))
        var manifest = Data()
        for (path, bytes) in [(executableName, executable), (pluginPath, loader)] {
            let entry = VersionChecker.PkgVersionEntry(remoteName: path, fileSize: Int64(bytes.count),
                                                       md5: SophonMetadataClient.md5(bytes))
            manifest.append(try JSONEncoder().encode(entry))
            manifest.append(0x0a)
        }
        try manifest.write(to: root.appendingPathComponent("pkg_version"))

        let bookmark = Data([1])
        let location = GameLocation(gameID: type.rawValue, bookmarkData: bookmark, lastKnownPath: root.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, clientRegion: .global,
                        state: .installed, version: version, lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in bookmark },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        try await installFixedWineRuntimePair(into: fixture)
        let repository = await fixture.registry.fileSystemRepository
        let validator = PreLaunchValidator(fileSystemRepository: repository,
            systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
            wineRuntimeProvider: WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: repository),
            wineVersionManager: fixture.wineManager, integrityVerifier: FileIntegrityVerifier(fileSystemRepository: repository))
        for variant in [WineRuntimeVariant.wine1122X86_64, .wine1122ARM64] where variant.isAvailable() {
            let validation = await validator.validateForLaunch(game: game, graphicsSettings: .init(runtimeVariant: variant))
            XCTAssertTrue(validation.result.isPassed, validation.result.errors.map(\.localizedDescription).joined(separator: "\n"))
            XCTAssertEqual(validation.lease?.access, .install)
            XCTAssertEqual(try Data(contentsOf: plugin), loader)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
            let staged = LaunchCompatibilityEnvironment.stage(
                gameType: type, gameDirectory: root, clientRegion: .global,
                prefixURL: root.appendingPathComponent("prefix"), runtimeRootURL: root.appendingPathComponent("runtime"),
                stageRenderer: false, stageGameExecutables: !variant.usesARM64Graphics, gameFileLease: validation.lease)
            XCTAssertFalse(FileManager.default.fileExists(atPath: plugin.path))
            XCTAssertEqual(try Data(contentsOf: backup), loader)
            XCTAssertTrue(LaunchCompatibilityEnvironment.restore(staged.stagedGameFiles).isEmpty)
            XCTAssertEqual(try Data(contentsOf: plugin), loader)
            withExtendedLifetime(validation.lease) {}
        }
    }

    func testStaleBookmarkRefreshWritesBackAndPairsScope() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("YuanShen.exe")
        try Data(
            "printf '%s' \"$0\" > \"$WINEPREFIX/launch-arg\"\nsleep 0.2\nexit 0\n".utf8
        ).write(to: executable)
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))

        let counters = LockedBookmarkCounters()
        let resolver = BookmarkResolver(
            resolve: { _ in
                return .init(url: directory, isStale: true)
            },
            refresh: { url, scope in
                XCTAssertEqual(url, directory)
                XCTAssertEqual(scope, .readOnly)
                counters.incrementRefresh()
                return Data([2])
            },
            startAccessing: { _ in
                counters.incrementStart()
                return true
            },
            stopAccessing: { _ in
                counters.incrementStop()
            }
        )
        let fileSystem = GameFileSystemRepository(
            appSupportDirectory: try makeTemporaryDirectory(),
            bookmarkResolver: resolver
        )
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: "/old/Genshin",
                resolutionState: .stale
            ),
            state: .installed,
            version: "1.2.3",
            lastLaunchDate: nil,
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        await registry.initialize()

        let verifier = FileIntegrityVerifier(fileSystemRepository: fileSystem, gameRegistry: registry)
        _ = try await verifier.verify(game: game)
        let versionChecker = VersionChecker(
            fileSystemRepository: fileSystem,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: fileSystem),
            latestVersions: [.genshinImpact: "1.3.0"],
            gameRegistry: registry
        )
        _ = try await versionChecker.checkVersion(for: game)
        await registry.refreshGameState(id: game.id)

        let updated = try await store.readAppData().games.first(where: { $0.id == game.id })
        XCTAssertEqual(updated?.location?.bookmarkData, Data([2]))
        XCTAssertEqual(updated?.location?.lastKnownPath, directory.path)
        let counts = counters.snapshot()
        XCTAssertEqual(counts.0, counts.1)
        XCTAssertGreaterThanOrEqual(counts.0, 3)
        XCTAssertGreaterThanOrEqual(counts.2, 1)
    }

    func testStaleBookmarkWriteFailureDoesNotUseLastKnownPath() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) },
            refresh: { _, _ in Data([2]) },
            startAccessing: { _ in true },
            stopAccessing: { _ in }
        )
        let fileSystem = GameFileSystemRepository(bookmarkResolver: resolver)
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: "/old/Genshin",
                resolutionState: .stale
            ),
            state: .installed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        await registry.initialize()
        await store.injectWriteFailure("bookmark 写回失败")

        await registry.refreshGameState(id: game.id)

        let persisted = try await store.readAppData()
        XCTAssertEqual(persisted.games.first?.location?.bookmarkData, Data([1]))
        XCTAssertEqual(persisted.games.first?.location?.lastKnownPath, "/old/Genshin")
        XCTAssertEqual(persisted.games.first?.state, .installed)

        let verifier = FileIntegrityVerifier(fileSystemRepository: fileSystem, gameRegistry: registry)
        do {
            _ = try await verifier.verify(game: game)
            XCTFail("Integrity must not publish a result when bookmark writeback fails")
        } catch let error as FileIntegrityVerifier.VerificationError {
            guard case .bookmarkRefreshPersistenceFailed = error else {
                return XCTFail("Unexpected integrity error: \(error)")
            }
        }

        let checker = VersionChecker(
            fileSystemRepository: fileSystem,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: fileSystem),
            latestVersions: [.genshinImpact: "1.3.0"],
            gameRegistry: registry
        )
        do {
            _ = try await checker.checkVersion(for: game)
            XCTFail("Version check must not publish a result when bookmark writeback fails")
        } catch let error as VersionChecker.VersionError {
            guard case .bookmarkRefreshPersistenceFailed = error else {
                return XCTFail("Unexpected version error: \(error)")
            }
        }
    }

    func testRevokedBookmarkDoesNotFallbackAndReauthorizationRestoresState() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("exe".utf8).write(to: directory.appendingPathComponent("YuanShen.exe"))

        let accessState = LockedAccessState(isAllowed: false)
        let counters = LockedBookmarkCounters()
        let resolver = BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) },
            refresh: { _, _ in Data([2]) },
            startAccessing: { _ in
                counters.incrementStart()
                return accessState.value
            },
            stopAccessing: { _ in counters.incrementStop() }
        )
        let fileSystem = GameFileSystemRepository(bookmarkResolver: resolver)
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: "/old/Genshin",
                resolutionState: .resolvable
            ),
            state: .installed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        await registry.initialize()

        await registry.refreshGameState(id: game.id)
        let deniedData = try await store.readAppData()
        let denied = deniedData.games.first(where: { $0.id == game.id })
        XCTAssertEqual(denied?.state, .notInstalled)
        XCTAssertEqual(denied?.location?.resolutionState, .accessDenied)
        XCTAssertEqual(denied?.location?.lastKnownPath, "/old/Genshin")

        accessState.value = true
        await registry.refreshGameState(id: game.id)
        let restoredData = try await store.readAppData()
        let restored = restoredData.games.first(where: { $0.id == game.id })
        XCTAssertEqual(restored?.state, .installed)
        XCTAssertEqual(restored?.location?.resolutionState, .resolvable)
        XCTAssertEqual(restored?.location?.lastKnownPath, directory.path)

        let counts = counters.snapshot()
        XCTAssertEqual(counts.0, 2)
        XCTAssertEqual(counts.1, 1)
    }

}
