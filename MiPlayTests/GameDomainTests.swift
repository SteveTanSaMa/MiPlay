// Source: Implementation maintenance split -> game state, location, registry, and solution domain
import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    func testProcessManagerRejectsMissingExecutable() async throws {
        let manager = ProcessManager()

        do {
            _ = try await manager.launch(executablePath: "/tmp/miplay-no-such-executable")
            XCTFail("Expected missing executable error")
        } catch let error as ProcessManager.ProcessError {
            guard case .executableNotFound = error else {
                return XCTFail("Unexpected process error: \(error)")
            }
        }
    }

    func testGameStateMachineLegalTransitionsAndIllegalTransitions() throws {
        let machine = GameStateMachine()
        let legal: [(GameBusinessState, GameBusinessState)] = [
            (.notInstalled, .installed),
            (.installed, .updateAvailable),
            (.installed, .launching),
            (.installed, .notInstalled),
            (.updateAvailable, .gameUpdating),
            (.updateAvailable, .launching),
            (.updateAvailable, .installed),
            (.updateAvailable, .notInstalled),
            (.gameUpdating, .installed),
            (.gameUpdating, .updateAvailable),
            (.launching, .running),
            (.launching, .launchFailed),
            (.launching, .installed),
            (.launching, .updateAvailable),
            (.running, .installed),
            (.running, .launchFailed),
            (.launchFailed, .installed),
            (.launchFailed, .updateAvailable),
            (.launchFailed, .notInstalled),
            (.launchFailed, .launching)
        ]

        for (from, to) in legal {
            XCTAssertTrue(machine.canTransition(from: from, to: to), "Expected \(from) -> \(to)")
            XCTAssertEqual(try machine.transition(from: from, to: to), to)
        }

        let illegal: [(GameBusinessState, GameBusinessState)] = [
            (.notInstalled, .running),
            (.notInstalled, .launching),
            (.running, .running),
            (.launching, .gameUpdating),
            (.gameUpdating, .running)
        ]
        for (from, to) in illegal {
            XCTAssertFalse(machine.canTransition(from: from, to: to), "Expected \(from) -> \(to) to be rejected")
            XCTAssertThrowsError(try machine.transition(from: from, to: to))
        }
    }

    func testGameStateAndGameTypeDisplayFactsAreLocalized() {
        for state in GameBusinessState.allCases {
            XCTAssertFalse(state.rawValue.isEmpty)
            XCTAssertFalse(GameStateMachine().description(for: state).isEmpty)
            XCTAssertFalse(GameStateMachine().suggestedAction(for: state).isEmpty)
        }
        for gameType in GameType.allCases {
            XCTAssertFalse(gameType.displayName.isEmpty)
            XCTAssertFalse(gameType.englishName.isEmpty)
            XCTAssertFalse(gameType.executableRelativePaths.isEmpty)
        }
    }

    func testAbortedLaunchRestoresTheSameGameWithDiagnostic() async throws {
        for state in [GameBusinessState.installed, .updateAvailable, .launchFailed] {
            let gameID = GameType.genshinImpact.rawValue
            let game = Game(id: gameID, type: .genshinImpact,
                            location: .init(gameID: gameID, bookmarkData: Data([1]), lastKnownPath: "/Games/Genshin",
                                            scope: .readWrite, resolutionState: .resolvable),
                            state: state, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
            let fixture = try await makeScheduler(games: [game])
            let original = try await fixture.registry.transitionGame(id: gameID, to: .launching, environmentScope: "perGame")
            XCTAssertEqual(original.state, state)
            try await fixture.registry.finishAbortedLaunch(startingFrom: original, enteredLaunching: true,
                                                          detail: "Failed to prepare the runtime", recoveryKind: .wineEnvironment)
            let data = try await fixture.persistence.readAppData()
            let persisted = try XCTUnwrap(data.games.first { $0.id == gameID })
            XCTAssertEqual(persisted.state, state)
            XCTAssertEqual(persisted.lastLaunchFailure, "Failed to prepare the runtime")
            XCTAssertEqual(persisted.lastLaunchRecoveryKind, .wineEnvironment)
        }
    }

    func testGameLogContextClassifiesOnlyEvidenceFromTheAuthorizedInstallation() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let mainland = "channel=1\nsub_channel=1\ncps=mihoyo\n"
        let scenarios: [(name: String, type: GameType, config: String?, executables: [String], marker: Bool, region: GameClientRegion)] = [
            ("mainland executable and channel", .genshinImpact, mainland, ["YuanShen.exe"], false, .cn),
            ("international executable", .genshinImpact, nil, ["GenshinImpact.exe"], false, .global),
            ("unidentified mainland executable", .genshinImpact, nil, ["YuanShen.exe"], false, .unknown),
            ("two executables", .genshinImpact, mainland, ["YuanShen.exe", "GenshinImpact.exe"], false, .unknown),
            ("launcher region disagrees with executable", .genshinImpact,
             #"uapc={"hk4e_global":{}}"#, ["YuanShen.exe"], false, .unknown),
            ("shared executable with mainland fields only", .honkaiStarRail, mainland, ["StarRail.exe"], false, .unknown),
            ("shared executable with installation marker", .honkaiStarRail, mainland, ["StarRail.exe"], true, .cn),
            ("shared executable with global key", .honkaiStarRail,
             mainland + #"uapc={"hkrpg_global":{}}"#, ["StarRail.exe"], false, .global),
            ("international publishing channel", .honkaiStarRail,
             "channel=1\nsub_channel=0\ncps=hoyoverse_PC\n", ["StarRail.exe"], false, .global),
            ("international game biz", .zenlessZoneZero,
             "channel=1\ngame_biz=nap_global\n", ["ZenlessZoneZero.exe"], false, .global),
            ("game biz conflicts with launcher identity", .zenlessZoneZero,
             "game_biz=nap_global\n" + #"uapc={"nap_cn":{}}"#, ["ZenlessZoneZero.exe"], false, .unknown),
            ("installation marker disagrees with global key", .honkaiStarRail,
             mainland + #"uapc={"hkrpg_global":{}}"#, ["StarRail.exe"], true, .unknown),
            ("channel client", .genshinImpact, "channel=14\nsub_channel=0\ncps=Bilibili\n", ["YuanShen.exe"], false, .channel),
            ("unidentified nonofficial channel", .genshinImpact, "channel=14\nsub_channel=0\ncps=other\n", ["YuanShen.exe"], false, .unknown),
            ("multiple region keys", .zenlessZoneZero, #"uapc={"nap_cn":{},"nap_global":{}}"#, ["ZenlessZoneZero.exe"], false, .unknown),
            ("inexact global key", .honkaiStarRail, #"uapc={"hkrpg_global_copy":{}}"#, ["StarRail.exe"], false, .unknown),
            ("duplicated channel field", .genshinImpact, mainland + "CHANNEL=14\n", ["YuanShen.exe"], false, .unknown)
        ]
        for (index, scenario) in scenarios.enumerated() {
            let root = base.appendingPathComponent("game-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            if let config = scenario.config {
                // A comment is not identity evidence.
                try Data(("[General]\n; hkrpg_cn\n" + config).utf8).write(to: root.appendingPathComponent("config.ini"))
            }
            for executable in scenario.executables {
                try Data().write(to: root.appendingPathComponent(executable))
            }
            if scenario.marker {
                let marker = ["game": scenario.type.rawValue, "region": "cn"]
                try JSONEncoder().encode(marker).write(to: root.appendingPathComponent(".miplay-sophon-install.json"))
            }
            let repository = GameFileSystemRepository(appSupportDirectory: base, bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in Data([2]) },
                startAccessing: { _ in true }, stopAccessing: { _ in }
            ))
            let game = Game(id: "existing-game-id", type: scenario.type,
                            location: .init(gameID: "existing-game-id", bookmarkData: Data([1]),
                                            lastKnownPath: "/previous/directory", resolutionState: .resolvable),
                            state: .installed, version: nil, lastLaunchDate: nil, solutionApplications: [])
            let context = GameLogContext.resolve(for: game, using: repository)
            XCTAssertEqual(context.gameID, game.id)
            XCTAssertEqual(context.region, scenario.region, scenario.name)
            XCTAssertEqual(Array(context.directory(in: base).pathComponents.suffix(2)),
                           [scenario.type.rawValue, scenario.region.rawValue], scenario.name)
        }
    }

    func testGameLogContextLeavesUnverifiedAndSymlinkedIdentityUnknown() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let config = base.appendingPathComponent("outside.ini")
        try Data(("[General]\nuapc=" + #"{"hkrpg_global":{}}"#).utf8).write(to: config)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("config.ini"), withDestinationURL: config)
        let factory = BookmarkResolver(
            resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in Data([2]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        )
        let repository = GameFileSystemRepository(appSupportDirectory: base, bookmarkResolver: factory)
        var game = Game(id: "legacy-id", type: .honkaiStarRail,
                        location: .init(gameID: "legacy-id", bookmarkData: Data([1]), lastKnownPath: root.path,
                                        resolutionState: .resolvable),
                        state: .installed, version: nil, lastLaunchDate: nil, solutionApplications: [])
        XCTAssertEqual(GameLogContext.resolve(for: game, using: repository).region, .unknown)
        try FileManager.default.removeItem(at: root.appendingPathComponent("config.ini"))
        try FileManager.default.copyItem(at: config, to: root.appendingPathComponent("config.ini"))
        XCTAssertEqual(GameLogContext.resolve(for: game, using: repository).region, .global)
        let denied = GameFileSystemRepository(appSupportDirectory: base, bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in Data([2]) },
            startAccessing: { _ in false }, stopAccessing: { _ in }
        ))
        XCTAssertEqual(GameLogContext.resolve(for: game, using: denied).region, .unknown)
        game.location = nil
        XCTAssertEqual(GameLogContext.resolve(for: game, using: repository).region, .unknown)
    }

    func testSwitchClientPersistsBothBookmarksAndRevalidatesTheTargetChannel() async throws {
        let mainland = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let global = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: mainland)
            try? FileManager.default.removeItem(at: global)
        }
        let type = GameType.genshinImpact
        let id = type.rawValue
        let mainlandConfig = Data("[General]\ngame_version=7.1.0\nchannel=1\nsub_channel=1\ncps=mihoyo\ngame_biz=hk4e_cn\n".utf8)
        let globalConfig = Data("[General]\ngame_version=7.2.0\nchannel=1\nsub_channel=0\ncps=hoyoverse\ngame_biz=hk4e_global\n".utf8)
        try mainlandConfig.write(to: mainland.appendingPathComponent("config.ini"))
        try globalConfig.write(to: global.appendingPathComponent("config.ini"))
        try Data([1]).write(to: mainland.appendingPathComponent("YuanShen.exe"))
        try Data([1]).write(to: global.appendingPathComponent("GenshinImpact.exe"))

        let mainlandLocation = GameLocation(gameID: id, bookmarkData: Data([1]), lastKnownPath: mainland.path,
                                            scope: .readWrite, resolutionState: .resolvable)
        let globalLocation = GameLocation(gameID: id, bookmarkData: Data([2]), lastKnownPath: global.path,
                                          scope: .readWrite, resolutionState: .resolvable)
        var game = Game(id: id, type: type, location: mainlandLocation, clientRegion: .cn,
                        state: .installed, version: "7.1.0", lastLaunchDate: nil, solutionApplications: [])
        game.activateClient(at: globalLocation, region: .global, installedVersion: "7.2.0", recovering: false)
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: BookmarkResolver(
            resolve: { .init(url: $0 == Data([1]) ? mainland : global, isStale: false) },
            refresh: { url, _ in url == mainland ? Data([1]) : Data([2]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))

        let switched = try await fixture.registry.switchClient(id: id, to: .cn)
        XCTAssertEqual(switched.clientRegion, .cn)
        XCTAssertEqual(switched.location?.bookmarkData, Data([1]))
        XCTAssertEqual(switched.version, "7.1.0")
        XCTAssertEqual(switched.savedClientLocations[.global]?.bookmarkData, Data([2]))
        await fixture.registry.initialize()

        try mainlandConfig.write(to: global.appendingPathComponent("config.ini"))
        do {
            _ = try await fixture.registry.switchClient(id: id, to: .global)
            XCTFail("A saved client cannot be activated after its channel changes")
        } catch is GameRegistry.RegistrationError {}
        let retained = await fixture.registry.getGame(by: id)
        XCTAssertEqual(retained?.clientRegion, .cn)
        XCTAssertEqual(retained?.savedClientLocations[.global]?.bookmarkData, Data([2]))
    }

    func testConversionCommitUsesTheSameBookmarkAndRetainsRecoveryUntilFinalized() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let type = GameType.genshinImpact
        let id = type.rawValue
        let bookmark = Data([1])
        let location = GameLocation(gameID: id, bookmarkData: bookmark, lastKnownPath: root.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: id, type: type, location: location, clientRegion: .cn, state: .gameUpdating,
                        version: "7.1.0", lastLaunchDate: nil, solutionApplications: [])
        let launcher = root.appendingPathComponent("YuanShen.exe")
        let config = root.appendingPathComponent("config.ini")
        try Data([1]).write(to: launcher)
        try Data("[General]\ngame_version=7.1.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8).write(to: config)
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in bookmark },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        do {
            try await fixture.registry.commitClientConversion(id: id, from: .cn, to: .global,
                                                              version: "7.2.0", location: location)
            XCTFail("Cannot publish the target before the installer committed its files")
        } catch is GameRegistry.RegistrationError {}
        let before = await fixture.registry.getGame(by: id)
        XCTAssertEqual(before?.clientRegion, .cn)

        try FileManager.default.removeItem(at: launcher)
        try Data([2]).write(to: root.appendingPathComponent("GenshinImpact.exe"))
        try Data("[General]\ngame_version=7.2.0\nchannel=1\nsub_channel=1\ncps=mihoyo\ngame_biz=hk4e_global\n".utf8)
            .write(to: config)
        let committed = try await fixture.registry.commitClientConversion(id: id, from: .cn, to: .global,
                                                                         version: "7.2.0", location: location)
        XCTAssertEqual(committed.clientRegion, .global)
        XCTAssertEqual(committed.state, .gameUpdating)
        XCTAssertEqual(committed.location?.bookmarkData, bookmark)
        XCTAssertEqual(committed.savedClientLocations.keys.sorted(by: { $0.rawValue < $1.rawValue }), [.global])
        await fixture.registry.initialize()
        let recovered = try await fixture.registry.commitClientConversion(id: id, from: .cn, to: .global,
                                                                         version: "7.2.0", location: location)
        XCTAssertEqual(recovered.state, .gameUpdating)
        try await fixture.registry.transitionGame(id: id, to: .installed)
        let final = try await fixture.persistence.readAppData().games.first { $0.id == id }
        XCTAssertEqual(final?.clientRegion, .global)
        XCTAssertEqual(final?.version, "7.2.0")
        XCTAssertEqual(final?.state, .installed)
    }

    func testBilibiliLaunchUsesTheChannelSDKInTheSelectedInstallation() throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let type = GameType.honkaiStarRail
        let game = Game(id: type.rawValue, type: type, location: nil, clientRegion: .channel,
                        state: .installed, version: nil, lastLaunchDate: nil, solutionApplications: [])
        try Data("[General]\ngame_version=4.7.0\nchannel=14\nsub_channel=0\ncps=bilibili\ngame_biz=hkrpg_cn\n".utf8)
            .write(to: root.appendingPathComponent("config.ini"))
        XCTAssertEqual(GameClientRegion.resolve(type, at: root), .channel)
        XCTAssertThrowsError(try PreLaunchValidator.validateChannelClient(game: game, at: root))

        let sdk = root.appendingPathComponent(try XCTUnwrap(type.bilibiliSDKRelativePath))
        try FileManager.default.createDirectory(at: sdk.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: sdk)
        try Data([1]).write(to: root.appendingPathComponent("sdk_pkg_version"))
        XCTAssertNoThrow(try PreLaunchValidator.validateChannelClient(game: game, at: root))
    }

    func testGameTypeResolvesNestedExecutableAndDirectExecutableSelection() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let gameDirectory = root.appendingPathComponent("ZenlessZoneZero Game", isDirectory: true)
        try FileManager.default.createDirectory(at: gameDirectory, withIntermediateDirectories: true)
        let executable = gameDirectory.appendingPathComponent("ZenlessZoneZero.exe")
        try Data("fixture".utf8).write(to: executable)

        XCTAssertEqual(
            GameType.zenlessZoneZero.firstExistingExecutable(at: root.path),
            executable.path
        )
        XCTAssertEqual(
            GameType.zenlessZoneZero.resolvedInstallationDirectory(at: root),
            gameDirectory.standardizedFileURL
        )
        XCTAssertEqual(
            GameType.zenlessZoneZero.resolvedInstallationDirectory(at: executable),
            gameDirectory.standardizedFileURL
        )
    }

    func testLegacyGamePathDecodesAsMigrationRequiredWithoutAuthorization() throws {
        let legacy = """
        {"id":"GenshinImpact","type":"GenshinImpact","installPath":"/Games/Genshin","state":"Installed"}
        """
        let game = try JSONDecoder().decode(Game.self, from: Data(legacy.utf8))

        XCTAssertEqual(game.installPath, "/Games/Genshin")
        XCTAssertEqual(game.location?.resolutionState, .migrationRequired)
        XCTAssertNil(game.location?.bookmarkData)
    }

    func testGameLocationRoundTripPreservesBookmarkAndScope() throws {
        let location = GameLocation(
            gameID: GameType.genshinImpact.rawValue,
            bookmarkData: Data([1, 2, 3]),
            lastKnownPath: "/Games/Genshin",
            scope: .readWrite,
            resolutionState: .resolvable,
            bookmarkVersion: 4
        )
        let data = try JSONEncoder().encode(location)
        let restored = try JSONDecoder().decode(GameLocation.self, from: data)

        XCTAssertEqual(restored, location)
    }

    func testGameRegistryLegacyPathIsNotInstalledUntilBookmarkMigration() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: logger
        )

        await registry.initialize()
        try await registry.updateGamePath(id: GameType.genshinImpact.rawValue, newPath: "/Legacy/Genshin")

        let game = await registry.getGame(by: GameType.genshinImpact)
        XCTAssertEqual(game?.state, .notInstalled)
        XCTAssertEqual(game?.location?.resolutionState, .migrationRequired)
        XCTAssertNil(game?.location?.bookmarkData)

        let persisted = try await store.readAppData()
        XCTAssertEqual(persisted.games.first(where: { $0.type == .genshinImpact })?.state, .notInstalled)
    }

    func testGameRegistryEventSubscribersReceiveCommittedLaunchStateAndDiagnostic() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let store = PersistenceStore(baseURL: baseURL)
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        await registry.initialize()
        let stream = await registry.makeEventStream()
        try await registry.updateGamePath(id: GameType.genshinImpact.rawValue, newPath: "/Games/Genshin")
        try await registry.recordLaunchFailure(
            id: GameType.genshinImpact.rawValue,
            detail: "Wine 未能加载 HoYoKProtect/WDFLDR 内核驱动",
            recoveryKind: .process
        )

        var events: [GameRegistry.RegistryEvent] = []
        for await event in stream {
            events.append(event)
            if event.game.lastLaunchFailure != nil { break }
        }
        XCTAssertEqual(events.last?.game.lastLaunchFailure, "Wine 未能加载 HoYoKProtect/WDFLDR 内核驱动")
        XCTAssertEqual(events.last?.game.lastLaunchRecoveryKind, .process)
        let persisted = try await store.readAppData()
        XCTAssertEqual(
            persisted.games.first(where: { $0.id == GameType.genshinImpact.rawValue })?.lastLaunchFailure,
            "Wine 未能加载 HoYoKProtect/WDFLDR 内核驱动"
        )
        XCTAssertEqual(persisted.games.first(where: { $0.id == GameType.genshinImpact.rawValue })?.lastLaunchRecoveryKind, .process)
        try await registry.updateGamePath(id: GameType.genshinImpact.rawValue, newPath: "/Games/OtherGenshin")
        let relocated = await registry.getGame(by: GameType.genshinImpact.rawValue)
        XCTAssertNil(relocated?.lastLaunchFailure)
        XCTAssertNil(relocated?.lastLaunchRecoveryKind)
    }

    func testProcessExitCommitPersistsKnownWineDriverDiagnostic() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let store = PersistenceStore(baseURL: baseURL)
        let gameID = GameType.genshinImpact.rawValue
        let game = Game(
            id: gameID,
            type: .genshinImpact,
            location: GameLocation(
                gameID: gameID,
                bookmarkData: Data([1]),
                lastKnownPath: "/Games/Genshin",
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
        try await registry.transitionGame(id: gameID, to: .launching)
        try await registry.recordLaunchConfirmed(id: gameID, date: Date())
        try await registry.commitProcessExit(
            gameID: gameID,
            processID: UUID(),
            statusCode: 1,
            terminatedBySignal: false,
            output: #"0218:err:module:import_dll Library WDFLDR.SYS (which is needed by L"C:\\windows\\system32\\HoYoKProtect.sys") not found"#
        )

        let updatedGame = await registry.getGame(by: gameID)
        XCTAssertEqual(updatedGame?.state, .installed)
        XCTAssertEqual(updatedGame?.lastLaunchRecoveryKind, .process)
        let persistedExit = try await store.readAppData()
        XCTAssertEqual(persistedExit.games.first(where: { $0.id == gameID })?.state, .installed)
        XCTAssertEqual(
            updatedGame?.lastLaunchFailure,
            L10n.text(
                "%@。Wine 找不到 HoYoKProtect.sys 所需的 WDFLDR.SYS，游戏驱动加载失败",
                L10n.text("游戏进程异常退出（退出码 %@）", "1")
            )
        )

        // 即使本次日志出现驱动错误，终止信号和缺失状态也不能归因于反作弊。
        let output = "Library WDFLDR.SYS HoYoKProtect.sys not found"
        let cases: [(Int32, Bool, String?)] = [
            (SIGKILL, true, nil), (SIGTERM, true, nil), (SIGINT, true, nil), (-1, false, nil),
            (SIGABRT, true, L10n.text("游戏进程因崩溃类信号结束（%@）；具体原因请查看本次启动日志", "SIGABRT")),
            (137, false, GameExitDiagnostic.summary(statusCode: 137, terminatedBySignal: false, output: output))
        ]
        for (code, signalled, expected) in cases {
            try await registry.transitionGame(id: gameID, to: .launching)
            try await registry.recordLaunchConfirmed(id: gameID, date: Date())
            try await registry.commitProcessExit(
                gameID: gameID, processID: UUID(), statusCode: code,
                terminatedBySignal: signalled, output: output
            )
            let exited = await registry.getGame(by: gameID)
            XCTAssertEqual(exited?.state, .installed)
            XCTAssertEqual(exited?.lastLaunchFailure, expected)
            XCTAssertEqual(exited?.lastLaunchRecoveryKind, expected == nil ? nil : .process)
        }

        try await registry.transitionGame(id: gameID, to: .launching)
        try await registry.recordLaunchConfirmed(id: gameID, date: Date())
        let oldForceQuit = try await registry.recordProcessExitRecovery(
            gameID: gameID, processID: UUID(), statusCode: SIGKILL, terminatedBySignal: true,
            detail: "Pending exit state commit", failureDetail: "Older force-quit diagnostic"
        )
        try await registry.commitProcessExitRecovery(oldForceQuit)
        let recovered = await registry.getGame(by: gameID)
        XCTAssertEqual(recovered?.state, .installed)
        XCTAssertNil(recovered?.lastLaunchFailure)
        let pending = await registry.pendingRecoveryRecords(gameID: gameID)
        XCTAssertTrue(pending.isEmpty)

        try await registry.transitionGame(id: gameID, to: .launching)
        try await registry.recordLaunchConfirmed(id: gameID, date: Date())
        try await registry.commitProcessExit(
            gameID: gameID, processID: UUID(), statusCode: 0, terminatedBySignal: false
        )
        let normalExit = await registry.getGame(by: gameID)
        XCTAssertEqual(normalExit?.state, .installed)
        XCTAssertNil(normalExit?.lastLaunchFailure)
        XCTAssertNil(normalExit?.lastLaunchRecoveryKind)

        try await registry.transitionGame(id: gameID, to: .launching)
        try await registry.recordLaunchConfirmed(id: gameID, date: Date())
        try await registry.commitProcessExit(
            gameID: gameID, processID: UUID(), statusCode: 15, terminatedBySignal: true, reportFailure: false
        )
        let cancelled = await registry.getGame(by: gameID)
        XCTAssertNil(cancelled?.lastLaunchFailure)
        XCTAssertNil(cancelled?.lastLaunchRecoveryKind)
    }

    func testPersistenceRejectsUnsupportedSchemaAndInvalidFilename() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let appDataURL = baseURL.appendingPathComponent("AppData.json")
        try Data("{\"schemaVersion\":999}".utf8).write(to: appDataURL)

        do {
            _ = try await store.loadAppData()
            XCTFail("Expected unsupported schema")
        } catch let error as PersistenceStore.StoreError {
            guard case .unsupportedSchema(999) = error else {
                return XCTFail("Unexpected persistence error: \(error)")
            }
        }

        do {
            try await store.write(AppData(), to: "../AppData")
            XCTFail("Expected invalid filename rejection")
        } catch let error as PersistenceStore.StoreError {
            guard case .writeFailed = error else {
                return XCTFail("Unexpected persistence error: \(error)")
            }
        }
    }

    func testPersistenceWriteFailsWhenBasePathIsAFile() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: fileURL)
        let store = PersistenceStore(baseURL: fileURL)

        do {
            try await store.writeAppData(AppData())
            XCTFail("Expected write failure")
        } catch let error as PersistenceStore.StoreError {
            guard case .writeFailed = error else {
                return XCTFail("Unexpected persistence error: \(error)")
            }
        }
    }

    func testIntegrityVerifierRejectsManifestPathEscape() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let outsideURL = baseURL.deletingLastPathComponent().appendingPathComponent("outside.bin")
        defer { try? FileManager.default.removeItem(at: outsideURL) }
        try Data("outside".utf8).write(to: outsideURL)

        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            files: ["../outside.bin": "irrelevant"]
        )
        let verifier = FileIntegrityVerifier(
            fileSystemRepository: GameFileSystemRepository(),
            manifests: [.genshinImpact: manifest]
        )
        let result = try await verifier.verify(gameType: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.missingFiles, ["../outside.bin"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: baseURL.appendingPathComponent("outside.bin").path))
    }

    func testWineRuntimeProviderRejectsMissingBinaryAndBuildsStablePrefixPath() async throws {
        let runtimeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: runtimeDirectory) }
        let runtimeRoot = runtimeDirectory
            .appendingPathComponent("WineVersions", isDirectory: true)
            .appendingPathComponent(WineVersionManager.fixedRuntimeTag, isDirectory: true)
        let binaryDirectory = runtimeRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
        let fileSystem = GameFileSystemRepository(appSupportDirectory: runtimeDirectory)
        let provider = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: fileSystem)
        let gameID = "QA-\(UUID().uuidString)"
        let prefix = await provider.getPrefixPath(for: gameID)

        do {
            _ = try await provider.load(runtimePath: binaryDirectory.path)
            XCTFail("Expected missing Wine binary")
        } catch let error as WineRuntimeProvider.WineError {
            guard case .wineBinaryNotFound = error else {
                return XCTFail("Unexpected Wine error: \(error)")
            }
        }
        XCTAssertTrue(prefix.hasSuffix("WinePrefixes/shared"))
    }

    func testSolutionEngineOnlyExposesPublishedManifestAndFailsBeforeSideEffect() async throws {
        let fileSystem = GameFileSystemRepository()
        let engine = SolutionEngine(
            fileSystemRepository: fileSystem,
            processManager: ProcessManager(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            installPath: nil,
            state: .installed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )

        let published = await engine.getSolutions(for: game)
        XCTAssertTrue(published.isEmpty)

        do {
            _ = try await engine.applySolution(solutionId: "block_network_anticheat", for: game)
            XCTFail("Expected deferred solution rejection")
        } catch let error as SolutionEngine.SolutionError {
            guard case .solutionNotFound = error else {
                return XCTFail("Unexpected solution error: \(error)")
            }
        }
    }

    func testSolutionEngineRejectsRollbackFromRolledBackState() async throws {
        let fileSystem = GameFileSystemRepository()
        let engine = SolutionEngine(
            fileSystemRepository: fileSystem,
            processManager: ProcessManager(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            installPath: nil,
            state: .installed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        let application = SolutionApplication(
            id: "application-1",
            solutionId: "modify_hostname",
            gameId: game.id,
            appliedDate: Date(),
            state: .rolledBack
        )

        do {
            try await engine.rollbackSolution(application: application, game: game)
            XCTFail("Expected invalid rollback state")
        } catch let error as SolutionEngine.SolutionError {
            guard case .invalidState = error else {
                return XCTFail("Unexpected solution error: \(error)")
            }
        }
    }

    // MARK: - Unified Wine runtime and shared prefix

    func testUnifiedWineRuntimeIgnoresLegacyPerGameOverrides() async throws {
        let appSupport = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let pair = try makeFixedWineRuntimePair(appSupport: appSupport)
        try await store.writeAppData(AppData(
            selectedWineVersion: "wine-devel-9.0",
            installedWineVersions: ["wine-devel-9.0"],
            perGameSettings: [
                GameType.genshinImpact.rawValue: PerGameSettings(
                    gameID: GameType.genshinImpact.rawValue,
                    wineVersionOverride: "wine-devel-9.0"
                )
            ],
            managedWineRuntime: pair.runtime,
            sharedWinePrefix: pair.prefix
        ))
        let manager = try makeWineManager(appSupport: appSupport, store: store)
        await manager.initialize()

        let global = await manager.globalWineVersion()
        let override = await manager.wineVersionOverride(for: GameType.genshinImpact.rawValue)
        let genshinEffective = await manager.effectiveVersion(for: GameType.genshinImpact.rawValue)
        let starRailEffective = await manager.effectiveVersion(for: GameType.honkaiStarRail.rawValue)
        XCTAssertEqual(global, WineVersionManager.fixedRuntimeTag)
        XCTAssertNil(override)
        XCTAssertEqual(genshinEffective, WineVersionManager.fixedRuntimeTag)
        XCTAssertEqual(starRailEffective, WineVersionManager.fixedRuntimeTag)

        let persisted = try await store.readAppData()
        XCTAssertNil(persisted.selectedWineVersion)
        XCTAssertTrue(persisted.installedWineVersions.isEmpty)
        XCTAssertNil(persisted.perGameSettings[GameType.genshinImpact.rawValue]?.wineVersionOverride)
    }

    func testAllGamesUseTheSameValidatedSharedWinePrefix() async throws {
        let appSupport = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let pair = try makeFixedWineRuntimePair(appSupport: appSupport)
        try await store.writeAppData(AppData(
            managedWineRuntime: pair.runtime,
            sharedWinePrefix: pair.prefix
        ))
        let manager = try makeWineManager(appSupport: appSupport, store: store)
        await manager.initialize()

        guard case .ready = await manager.checkReadiness() else {
            return XCTFail("Expected the fixed runtime/shared prefix pair to be ready")
        }
        let validatedPrefix = await manager.validatedSharedPrefix()
        let genshinEffective = await manager.effectiveVersion(for: GameType.genshinImpact.rawValue)
        let starRailEffective = await manager.effectiveVersion(for: GameType.honkaiStarRail.rawValue)
        let zzzEffective = await manager.effectiveVersion(for: GameType.zenlessZoneZero.rawValue)
        XCTAssertEqual(validatedPrefix?.path, pair.prefix.absolutePath)
        XCTAssertEqual(genshinEffective, WineVersionManager.fixedRuntimeTag)
        XCTAssertEqual(starRailEffective, WineVersionManager.fixedRuntimeTag)
        XCTAssertEqual(zzzEffective, WineVersionManager.fixedRuntimeTag)
    }

    func testWineVersionDeletionRemovesInstalledRuntime() async throws {
        let appSupport = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let manager = try makeWineManager(appSupport: appSupport, store: store)
        await manager.initialize()
        let tag = WineVersionManager.fixedRuntimeTag
        let bin = appSupport.appendingPathComponent("WineVersions/\(tag)/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let wine = bin.appendingPathComponent("wine")
        try Data("#!/bin/sh\n".utf8).write(to: wine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wine.path)

        try await manager.deleteVersion(tagName: tag)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: appSupport.appendingPathComponent("WineVersions/\(tag)").path))
    }

    func testWineVersionDeletionRejectsUninstalledVersion() async throws {
        let appSupport = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let manager = try makeWineManager(appSupport: appSupport, store: store)
        await manager.initialize()

        do {
            try await manager.deleteVersion(tagName: WineVersionManager.fixedRuntimeTag)
            XCTFail("Expected the uninstalled runtime deletion to fail")
        } catch let error as WineVersionManager.VersionManagerError {
            guard case .versionNotFound = error else {
                return XCTFail("Unexpected delete error: \(error)")
            }
        }
    }

    private func makeWineManager(
        appSupport: URL,
        store: PersistenceStore
    ) throws -> WineVersionManager {
        let fileSystem = GameFileSystemRepository(appSupportDirectory: appSupport)
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
        return WineVersionManager(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            persistenceStore: store,
            wineVersionDownloader: WineVersionDownloader(
                networkProvider: NetworkDownloadProvider(),
                fileSystemRepository: fileSystem,
                processManager: process,
                logWriter: logger
            ),
            logWriter: logger,
            wineRuntimeProvider: provider
        )
    }

}
