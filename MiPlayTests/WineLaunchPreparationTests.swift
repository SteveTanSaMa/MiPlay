import CryptoKit
import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    func testWinePasswordFontInstallsOnceAndPreservesOtherPrefixFonts() throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let prefix = directory.appendingPathComponent("prefix")
        let fonts = prefix.appendingPathComponent("drive_c/windows/Fonts")
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        let existingFont = fonts.appendingPathComponent("user-font.ttf")
        let userData = Data("user font fixture".utf8)
        try userData.write(to: existingFont)
        let installed = fonts.appendingPathComponent("MiPlay-SourceHanSansCN-Regular.otf")
        let source = assets.appendingPathComponent("wine-fonts/SourceHanSansCN-Regular.otf")

        XCTAssertTrue(try WinePasswordFont.install(in: prefix, assets: assets))
        XCTAssertEqual(try Data(contentsOf: installed), try Data(contentsOf: source))
        XCTAssertFalse(try WinePasswordFont.install(in: prefix, assets: assets))
        XCTAssertEqual(try Data(contentsOf: existingFont), userData)

        let registration = WinePasswordFont.missingRegistrationCommands(in: prefix)
        XCTAssertTrue(registration.contains { $0.contains("MiPlay-SourceHanSansCN-Regular.otf") })
        XCTAssertTrue(registration.contains { $0.contains("MS UI Gothic") })
        try #"""
        [Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts] 100
        "Source Han Sans CN (OpenType)"="user-installed.otf"
        """#.write(to: prefix.appendingPathComponent("system.reg"), atomically: true, encoding: .utf8)
        try #"""
        [Software\\Wine\\Fonts\\Replacements] 100
        "MS UI Gothic"="Custom Font"
        """#.write(to: prefix.appendingPathComponent("user.reg"), atomically: true, encoding: .utf8)
        XCTAssertTrue(WinePasswordFont.missingRegistrationCommands(in: prefix).isEmpty)
    }
}

@MainActor extension MiPlayCoreTests {
    /// Exercises the normal launch validation entry point with the user's two
    /// DLLs copied into disposable fixtures. It never starts a game or writes
    /// to the user's installation, runtime, or app data.
    func testZZZDLLReplacementFollowsSuccessfulPreLaunchVerification() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let replacementPath = environment["MIPLAY_ZZZ_COMPATIBILITY_DLL"],
              let officialPath = environment["MIPLAY_ZZZ_OFFICIAL_DLL"] else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_ZZZ_COMPATIBILITY_DLL and TEST_RUNNER_MIPLAY_ZZZ_OFFICIAL_DLL to opt in")
        }
        let officialHash = "cb96b55bb398fc4ecd6947f55dd184d9fed8a603618a3d89b7ee72e148237f84"
        let replacementHash = "941558c9761eadecfebe13f5aeef131e35abf11370e0eb798cbc2d1e356f04f1"
        func hash(_ url: URL) throws -> String {
            let reader = try StreamingFileHasher<SHA256>(path: url.path)
            defer { reader.close() }
            return try reader.hash().digest
        }
        let root = try makeTemporaryDirectory()
        let support = try makeTemporaryDirectory()
        let storeDirectory = try makeTemporaryDirectory()
        defer {
            for directory in [root, support, storeDirectory] {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let target = root.appendingPathComponent("mhypbase.dll")
        let storage = support.appendingPathComponent("GameCompatibility/ZenlessZoneZero/3.3.0")
        let replacement = storage.appendingPathComponent("replacement/mhypbase.dll")
        try FileManager.default.createDirectory(at: replacement.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: officialPath), to: target)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: replacementPath), to: replacement)
        XCTAssertEqual(try hash(target), officialHash)
        XCTAssertEqual(try hash(replacement), replacementHash)
        let executable = Data("fixture executable".utf8)
        let resource = Data("verified fixture resource".utf8)
        try executable.write(to: root.appendingPathComponent("ZenlessZoneZero.exe"))
        try resource.write(to: root.appendingPathComponent("resource.blk"))
        try Data("[General]\ngame_version=3.3.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: root.appendingPathComponent("config.ini"))
        try Data("{\"remoteName\":\"mhypbase.dll\",\"fileSize\":26730848,\"md5\":\"a07d519724f83f328d20f5daaee8155c\"}\n".utf8)
            .write(to: root.appendingPathComponent("pkg_version"))

        let fileSystem = GameFileSystemRepository(
            appSupportDirectory: support,
            bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: root, isStale: false) },
                refresh: { _, _ in Data([2]) },
                startAccessing: { _ in true },
                stopAccessing: { _ in }
            )
        )
        let game = Game(
            id: GameType.zenlessZoneZero.rawValue, type: .zenlessZoneZero,
            location: GameLocation(gameID: GameType.zenlessZoneZero.rawValue, bookmarkData: Data([1]),
                                   lastKnownPath: root.path, scope: .readWrite, resolutionState: .resolvable),
            state: .installed, version: "3.3.0", lastLaunchDate: nil, solutionApplications: []
        )
        let compatibilityStore = GameDLLReplacementStore(support: support)
        let initialPolicy = try XCTUnwrap(compatibilityStore.configured(for: game, root: root))
        let backup = initialPolicy.backupURL
        XCTAssertEqual(try compatibilityStore.selection(for: .zenlessZoneZero)?.sha256, replacementHash,
                       "The previously imported ZZZ library must migrate automatically")
        let store = PersistenceStore(baseURL: storeDirectory)
        let pair = try makeFixedWineRuntimePair(appSupport: support)
        try await store.writeAppData(AppData(games: [game], managedWineRuntime: pair.runtime, sharedWinePrefix: pair.prefix))
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
        let manager = WineVersionManager(
            networkProvider: NetworkDownloadProvider(), fileSystemRepository: fileSystem, persistenceStore: store,
            wineVersionDownloader: WineVersionDownloader(networkProvider: NetworkDownloadProvider(),
                fileSystemRepository: fileSystem, processManager: process, logWriter: logger),
            logWriter: logger, wineRuntimeProvider: wine
        )
        await manager.initialize()
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: game.type.rawValue, version: "3.3.0",
            files: ["ZenlessZoneZero.exe": SHA256.hash(data: executable).lowercaseHexString,
                    "resource.blk": SHA256.hash(data: resource).lowercaseHexString,
                    "mhypbase.dll": officialHash],
            fileSizes: ["ZenlessZoneZero.exe": Int64(executable.count), "resource.blk": Int64(resource.count),
                        "mhypbase.dll": 26_730_848]
        )
        let verifier = FileIntegrityVerifier(fileSystemRepository: fileSystem, manifests: [.zenlessZoneZero: manifest])
        let validator = PreLaunchValidator(fileSystemRepository: fileSystem,
            systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
            wineRuntimeProvider: wine, wineVersionManager: manager, integrityVerifier: verifier, logWriter: logger)

        func validateThenStage() async throws {
            let prepared = await validator.validateForLaunch(game: game)
            XCTAssertTrue(prepared.result.isPassed, prepared.result.errors.map(\.localizedDescription).joined(separator: "\n"))
            let lease = try XCTUnwrap(prepared.lease)
            let replacement = try XCTUnwrap(prepared.replacement)
            XCTAssertEqual(lease.access, .install)
            XCTAssertEqual(try hash(target), officialHash, "Validation must finish before session-owned staging")
            try await replacement.policy.applyAfterVerification(root: root)
            XCTAssertNotNil(try compatibilityStore.pendingRestoration(for: game, root: root))
            withExtendedLifetime(lease) {}
            XCTAssertEqual(try hash(target), replacementHash)
            XCTAssertEqual(try hash(backup), officialHash)
        }
        try await validateThenStage()
        let rawResult = try await verifier.verify(gameType: .zenlessZoneZero, installPath: root.path, expectedVersion: "3.3.0")
        XCTAssertEqual(rawResult.status, .failed)
        XCTAssertEqual(rawResult.corruptedFiles, ["mhypbase.dll"])
        try await validateThenStage()

        try Data("damaged resource".utf8).write(to: root.appendingPathComponent("resource.blk"))
        let damaged = await validator.validate(game: game)
        XCTAssertFalse(damaged.isPassed)
        XCTAssertTrue(damaged.errors.contains {
            if case .invalidFileState = $0 { return true }
            return false
        })
        XCTAssertEqual(try hash(target), officialHash, "A failed verification must leave the restored official DLL in place")
        XCTAssertEqual(try hash(backup), officialHash)

        var nextVersion = game
        nextVersion.version = "3.4.0"
        let updatedOfficial = Data("official DLL for the next fixture version".utf8)
        try updatedOfficial.write(to: target)
        try Data("[General]\ngame_version=3.4.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: root.appendingPathComponent("config.ini"))
        let updatedMD5 = Insecure.MD5.hash(data: updatedOfficial).lowercaseHexString
        try Data("{\"remoteName\":\"mhypbase.dll\",\"fileSize\":\(updatedOfficial.count),\"md5\":\"\(updatedMD5)\"}\n".utf8)
            .write(to: root.appendingPathComponent("pkg_version"))
        let updatedPolicy = try XCTUnwrap(compatibilityStore.configured(for: nextVersion, root: root))
        XCTAssertEqual(updatedPolicy.replacementSHA256, replacementHash, "A new game version must retain the selected library")
        XCTAssertNotEqual(updatedPolicy.backupURL, backup, "Each official DLL must keep its own verified backup")
        try await updatedPolicy.applyAfterVerification(root: root)
        XCTAssertEqual(try hash(target), replacementHash)
        let didRestoreUpdatedDLL = try await updatedPolicy.restoreOfficial(root: root)
        XCTAssertTrue(didRestoreUpdatedDLL)
        XCTAssertEqual(try Data(contentsOf: target), updatedOfficial)
        XCTAssertEqual(try hash(backup), officialHash, "Updating a game must not overwrite the prior official backup")
    }

    func testGenshinPreparationDrainsWithoutStartingRegistryUtilities() async throws {
        let events = try await recordedLaunchPreparation(for: .genshinImpact)
        XCTAssertEqual(events, ["drain", "stage", "launch"])
    }

    func testPerGameDLLSelectionKeepsOfficialPreflightAndRestoresAfterRemoval() async throws {
        let externalPath = ProcessInfo.processInfo.environment["MIPLAY_EXFAT_TEST_ROOT"]
        for gameType in GameType.allCases {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let installationParent = externalPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? directory
            guard try installationParent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileNoSuchFile)
            }
            let root = installationParent.appendingPathComponent("MiPlay-DLL-Tests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let support = directory.appendingPathComponent("Support")
            let imported = directory.appendingPathComponent("mhypbase.dll")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            var selectedBytes = Data(repeating: 0, count: 96)
            selectedBytes[0] = 0x4d
            selectedBytes[1] = 0x5a
            selectedBytes[60] = 64
            selectedBytes.replaceSubrange(64..<70, with: [0x50, 0x45, 0, 0, 0x64, 0x86])
            selectedBytes[87] = 0x20
            selectedBytes[88] = 0x0b
            selectedBytes[89] = 0x02
            selectedBytes.append(Data(gameType.rawValue.utf8))
            try selectedBytes.write(to: imported)
            let compatibilityStore = GameDLLReplacementStore(support: support)
            let otherGame = try XCTUnwrap(GameType.allCases.first { $0 != gameType })
            _ = try await compatibilityStore.importLibrary(from: imported, for: otherGame)

            let official = Data("official fixture DLL for \(gameType.rawValue)".utf8)
            let executable = Data("fixture executable".utf8)
            let executableName = gameType.executableNames[0]
            let target = root.appendingPathComponent("mhypbase.dll")
            try official.write(to: target)
            try executable.write(to: root.appendingPathComponent(executableName))
            try Data("[General]\ngame_version=9.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
                .write(to: root.appendingPathComponent("config.ini"))
            let entry = VersionChecker.PkgVersionEntry(remoteName: "mhypbase.dll", fileSize: Int64(official.count),
                md5: Insecure.MD5.hash(data: official).lowercaseHexString)
            try JSONEncoder().encode(entry).write(to: root.appendingPathComponent("pkg_version"))
            let fileSystem = GameFileSystemRepository(appSupportDirectory: support, bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in Data([2]) },
                startAccessing: { _ in true }, stopAccessing: { _ in }))
            let game = Game(id: gameType.rawValue, type: gameType,
                location: GameLocation(gameID: gameType.rawValue, bookmarkData: Data([1]), lastKnownPath: root.path,
                    scope: .readWrite, resolutionState: .resolvable),
                state: .installed, version: "9.0.0", lastLaunchDate: nil, solutionApplications: [])
            let store = PersistenceStore(baseURL: directory.appendingPathComponent("Store"))
            let pair = try makeFixedWineRuntimePair(appSupport: support)
            try await store.writeAppData(AppData(games: [game], managedWineRuntime: pair.runtime, sharedWinePrefix: pair.prefix))
            let logger = LogWriter(fileSystemRepository: fileSystem)
            let process = ProcessManager()
            let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
            let manager = WineVersionManager(networkProvider: NetworkDownloadProvider(), fileSystemRepository: fileSystem,
                persistenceStore: store, wineVersionDownloader: WineVersionDownloader(networkProvider: NetworkDownloadProvider(),
                    fileSystemRepository: fileSystem, processManager: process, logWriter: logger),
                logWriter: logger, wineRuntimeProvider: wine)
            await manager.initialize()
            let verifier = FileIntegrityVerifier(fileSystemRepository: fileSystem, manifests: [gameType: .init(
                gameID: gameType.rawValue, version: game.version,
                files: [executableName: SHA256.hash(data: executable).lowercaseHexString,
                        "mhypbase.dll": SHA256.hash(data: official).lowercaseHexString],
                fileSizes: [executableName: Int64(executable.count), "mhypbase.dll": Int64(official.count)])])
            let validator = PreLaunchValidator(fileSystemRepository: fileSystem,
                systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
                wineRuntimeProvider: wine, wineVersionManager: manager, integrityVerifier: verifier, logWriter: logger)
            do {
                let prepared = await validator.validateForLaunch(game: game)
                XCTAssertTrue(prepared.result.isPassed, prepared.result.errors.map(\.localizedDescription).joined(separator: "\n"))
                XCTAssertNil(prepared.replacement, "Another game's imported DLL must never affect this game")
                XCTAssertEqual(prepared.lease?.access, gameType == .honkaiStarRail ? .install : .play)
            }
            _ = try await compatibilityStore.importLibrary(from: imported, for: gameType)
            let armGenshin = gameType == .genshinImpact && WineRuntimeVariant.wine1122ARM64.isAvailable()
            if armGenshin {
                let disabled = await validator.validateForLaunch(game: game, graphicsSettings: .init(
                    runtimeVariant: .wine1122ARM64, compatibilityDLLReplacementEnabled: false))
                XCTAssertTrue(disabled.result.isPassed)
                XCTAssertNil(disabled.replacement)
                XCTAssertEqual(try Data(contentsOf: target), official)
            }
            do {
                let prepared = await validator.validateForLaunch(game: game,
                    graphicsSettings: armGenshin ? .init(runtimeVariant: .wine1122ARM64) : nil)
                XCTAssertTrue(prepared.result.isPassed, prepared.result.errors.map(\.localizedDescription).joined(separator: "\n"))
                let replacement = try XCTUnwrap(prepared.replacement)
                XCTAssertEqual(prepared.lease?.access, .install)
                XCTAssertEqual(try Data(contentsOf: target), official, "Official bytes must pass validation before any replacement")
                try await replacement.policy.applyAfterVerification(root: root)
                XCTAssertEqual(try Data(contentsOf: target), selectedBytes)
                try compatibilityStore.removeSelection(for: gameType)
                XCTAssertNotNil(try compatibilityStore.pendingRestoration(for: game, root: root),
                                "Removing a selected library must preserve the restoration plan")
                withExtendedLifetime(prepared.lease) {}
            }
            do {
                let prepared = await validator.validateForLaunch(game: game)
                XCTAssertTrue(prepared.result.isPassed, prepared.result.errors.map(\.localizedDescription).joined(separator: "\n"))
                XCTAssertNil(prepared.replacement)
                XCTAssertEqual(try Data(contentsOf: target), official)
                XCTAssertNil(try compatibilityStore.pendingRestoration(for: game, root: root))
                XCTAssertNotNil(try compatibilityStore.selection(for: otherGame), "Other games' selections must remain unchanged")
            }
        }
    }

    /// Only the local shell Wine fixture is executed. Real DLL bytes provide
    /// the production policy identity while all writes stay under this fixture.
    func testZZZDLLRestoresAfterExitCancellationAndPreparationFailure() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let replacementPath = environment["MIPLAY_ZZZ_COMPATIBILITY_DLL"],
              let officialPath = environment["MIPLAY_ZZZ_OFFICIAL_DLL"] else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_ZZZ_COMPATIBILITY_DLL and TEST_RUNNER_MIPLAY_ZZZ_OFFICIAL_DLL to opt in")
        }
        let officialHash = "cb96b55bb398fc4ecd6947f55dd184d9fed8a603618a3d89b7ee72e148237f84"
        let replacementHash = "941558c9761eadecfebe13f5aeef131e35abf11370e0eb798cbc2d1e356f04f1"
        func hash(_ url: URL) throws -> String {
            let reader = try StreamingFileHasher<SHA256>(path: url.path)
            defer { reader.close() }
            return try reader.hash().digest
        }
        for scenario in ["normal", "abnormal", "cancel", "taskCancellation", "preparationFailure", "restoreFailure"] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let root = directory.appendingPathComponent("Game")
            let support = directory.appendingPathComponent("Support")
            let target = root.appendingPathComponent("mhypbase.dll")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: officialPath), to: target)
            let compatibilityStore = GameDLLReplacementStore(support: support)
            let selection = try await compatibilityStore.importLibrary(from: URL(fileURLWithPath: replacementPath), for: .zenlessZoneZero)
            XCTAssertEqual(selection.sha256, replacementHash)
            let executable = Data("""
            game_directory=$(dirname "$0")
            printf ready > "$game_directory/child-started"
            while [ ! -f "$game_directory/exit-now" ]; do sleep 0.05; done
            exit \(scenario == "abnormal" ? "7" : "0")
            """.utf8)
            try executable.write(to: root.appendingPathComponent("ZenlessZoneZero.exe"))
            try Data("[General]\ngame_version=3.3.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
                .write(to: root.appendingPathComponent("config.ini"))
            try Data("{\"remoteName\":\"mhypbase.dll\",\"fileSize\":26730848,\"md5\":\"a07d519724f83f328d20f5daaee8155c\"}\n".utf8)
                .write(to: root.appendingPathComponent("pkg_version"))
            let fileSystem = GameFileSystemRepository(appSupportDirectory: support,
                bookmarkResolver: BookmarkResolver(
                    resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in Data([2]) },
                    startAccessing: { _ in true }, stopAccessing: { _ in }))
            let game = Game(id: GameType.zenlessZoneZero.rawValue, type: .zenlessZoneZero,
                location: GameLocation(gameID: GameType.zenlessZoneZero.rawValue, bookmarkData: Data([1]),
                    lastKnownPath: root.path, scope: .readWrite, resolutionState: .resolvable),
                state: .installed, version: "3.3.0", lastLaunchDate: nil, solutionApplications: [])
            let backup = try XCTUnwrap(compatibilityStore.configured(for: game, root: root)).backupURL
            let store = PersistenceStore(baseURL: directory.appendingPathComponent("Store"))
            let pair = try makeFixedWineRuntimePair(appSupport: support)
            let registryBlocked = directory.appendingPathComponent("registry-blocked")
            let releaseRegistry = directory.appendingPathComponent("release-registry")
            if scenario == "taskCancellation" {
                func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                let binary = URL(fileURLWithPath: pair.runtime.binaryPath)
                let script = try String(contentsOf: binary, encoding: .utf8)
                let gate = """
                reg)
                  printf waiting > \(quoted(registryBlocked.path))
                  while [ ! -f \(quoted(releaseRegistry.path)) ]; do sleep 0.05; done
                  exit 0
                  ;;
                """
                XCTAssertTrue(script.contains("reg) exit 0 ;;"))
                try script.replacingOccurrences(of: "reg) exit 0 ;;", with: gate)
                    .write(to: binary, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            }
            var data = AppData(games: [game], managedWineRuntime: pair.runtime, sharedWinePrefix: pair.prefix)
            if scenario == "preparationFailure" {
                data.perGameSettings[game.id] = PerGameSettings(gameID: game.id, graphicsBackend: .gptk)
            }
            try await store.writeAppData(data)
            let logger = LogWriter(fileSystemRepository: fileSystem)
            let process = ProcessManager()
            let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
            let manager = WineVersionManager(networkProvider: NetworkDownloadProvider(),
                fileSystemRepository: fileSystem, persistenceStore: store,
                wineVersionDownloader: WineVersionDownloader(networkProvider: NetworkDownloadProvider(),
                    fileSystemRepository: fileSystem, processManager: process, logWriter: logger),
                logWriter: logger, wineRuntimeProvider: wine)
            await manager.initialize()
            let registry = GameRegistry(persistenceStore: store, fileSystemRepository: fileSystem,
                stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(), logWriter: logger)
            await registry.initialize()
            let verifier = FileIntegrityVerifier(fileSystemRepository: fileSystem, manifests: [.zenlessZoneZero: .init(
                gameID: game.type.rawValue, version: game.version,
                files: ["ZenlessZoneZero.exe": SHA256.hash(data: executable).lowercaseHexString, "mhypbase.dll": officialHash],
                fileSizes: ["ZenlessZoneZero.exe": Int64(executable.count), "mhypbase.dll": 26_730_848])])
            let validator = PreLaunchValidator(fileSystemRepository: fileSystem,
                systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
                wineRuntimeProvider: wine, wineVersionManager: manager, integrityVerifier: verifier,
                gameRegistry: registry, logWriter: logger)
            let launch = LaunchOrchestrator(preLaunchValidator: validator, wineRuntimeProvider: wine,
                wineVersionManager: manager, processManager: process,
                performanceOptionManager: PerformanceOptionManager(persistenceStore: store, logWriter: logger),
                gameRegistry: registry, fileSystemRepository: fileSystem, logWriter: logger)
            do {
                let result: LaunchOrchestrator.LaunchResult
                if scenario == "taskCancellation" {
                    let launchTask = Task { await launch.launch(game: game) }
                    let stagedDeadline = ContinuousClock.now + .seconds(8)
                    while !FileManager.default.fileExists(atPath: registryBlocked.path), ContinuousClock.now < stagedDeadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let reachedRegistry = FileManager.default.fileExists(atPath: registryBlocked.path)
                    let stagedHash = try hash(target)
                    launchTask.cancel()
                    try Data().write(to: releaseRegistry)
                    result = await launchTask.value
                    XCTAssertTrue(reachedRegistry, "Cancellation must occur while a fixture registry command holds launch preparation")
                    XCTAssertEqual(stagedHash, replacementHash, "The DLL must have been replaced before cancelling the launch task")
                    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("child-started").path),
                                   "A cancelled preparation must not reach the game fixture")
                } else {
                    result = await launch.launch(game: game)
                }
                if scenario == "preparationFailure" || scenario == "taskCancellation" {
                    guard case .failure = result else {
                        await launch.cancelLaunch()
                        return XCTFail("Expected preparation failure for \(scenario)")
                    }
                } else {
                    guard case .success = result else {
                        await launch.cancelLaunch()
                        return XCTFail("Shell fixture launch failed in \(scenario): \(result)")
                    }
                    let marker = root.appendingPathComponent("child-started")
                    let startedDeadline = ContinuousClock.now + .seconds(5)
                    while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < startedDeadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), scenario)
                    XCTAssertEqual(try hash(target), replacementHash, "Replacement must remain installed while the game runs")
                    XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: root, access: .install), scenario)
                    if scenario == "restoreFailure" {
                        try Data("damaged official backup".utf8).write(to: backup, options: .atomic)
                    }
                    if scenario == "cancel" { await launch.cancelLaunch() }
                    else { try Data().write(to: root.appendingPathComponent("exit-now")) }
                }
                if scenario == "restoreFailure" {
                    var pendingRecord: RecoveryRecord?
                    let recoveryDeadline = ContinuousClock.now + .seconds(8)
                    while pendingRecord == nil, ContinuousClock.now < recoveryDeadline {
                        pendingRecord = await registry.pendingRecoveryRecords(gameID: game.id)
                            .first { $0.kind == "processExit" }
                        if pendingRecord == nil { try await Task.sleep(for: .milliseconds(20)) }
                    }
                    XCTAssertEqual(try hash(target), replacementHash, "A failed restore must preserve the running-session DLL")
                    XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: root, access: .install),
                                 "The failed restoration must retain exclusive installation ownership")
                    try Data(contentsOf: URL(fileURLWithPath: officialPath)).write(to: backup, options: .atomic)
                    let record = try XCTUnwrap(pendingRecord, "A failed exit restore must create a retryable recovery record")
                    try await launch.retryProcessExitRecovery(recordID: record.id)
                    let recovered = try await store.readAppData().recoveryRecords.first { $0.id == record.id }
                    XCTAssertNotNil(recovered?.resolvedAt, "Successful restoration must resolve its recovery record")
                }
                var restoredAndReleased = false
                let finishedDeadline = ContinuousClock.now + .seconds(8)
                while ContinuousClock.now < finishedDeadline {
                    if try hash(target) == officialHash,
                       let lease = try GameInstallationLease.acquireIfAvailable(at: root, access: .install) {
                        withExtendedLifetime(lease) {}
                        restoredAndReleased = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(restoredAndReleased, "Official DLL and released installation lock expected after \(scenario)")
                XCTAssertEqual(try hash(target), officialHash, scenario)
                XCTAssertEqual(try hash(backup), officialHash, scenario)
                XCTAssertNil(try compatibilityStore.pendingRestoration(for: game, root: root), scenario)
                let persisted = try await store.readAppData()
                XCTAssertFalse(persisted.recoveryRecords.contains { $0.resolvedAt == nil }, scenario)
                await launch.cancelLaunch()
            } catch {
                await launch.cancelLaunch()
                throw error
            }
        }
    }

    func testZenlessRegistryPreparationFinishesBeforeFinalPrefixDrain() async throws {
        let events = try await recordedLaunchPreparation(for: .zenlessZoneZero)
        XCTAssertEqual(events, [
            "reg query HKCU\\Software\\miHoYo\\绝区零",
            "reg delete HKCU\\Software\\miHoYo\\绝区零 /v HOYO_WEBVIEW_RENDER_METHOD_ABTEST_test /f",
            "reg query HKCU\\Software\\miHoYo\\ZenlessZoneZero",
            "drain", "stage", "launch"
        ])
    }

    func testStarRailWebviewAndVendorRegistryFinishBeforeFinalPrefixDrain() async throws {
        let events = try await recordedLaunchPreparation(for: .honkaiStarRail)
        XCTAssertEqual(Array(events.prefix(3)), [
            "reg query HKCU\\Software\\miHoYo\\崩坏：星穹铁道",
            "reg delete HKCU\\Software\\miHoYo\\崩坏：星穹铁道 /v HOYO_WEBVIEW_RENDER_METHOD_ABTEST_test /f",
            "reg query HKCU\\Software\\Cognosphere\\Star Rail"
        ])
        let vendorEvents = events.dropFirst(3).prefix(3)
        XCTAssertEqual(vendorEvents.count, 3)
        XCTAssertTrue(vendorEvents.allSatisfy { $0.hasPrefix("reg add ") })
        XCTAssertTrue(vendorEvents.contains { $0.contains("NVIDIA Corporation\\Global /v {41FCC608-8496-4DEF-B43E-7D9BD675A6FF}") })
        XCTAssertTrue(vendorEvents.contains { $0.contains("ControlSet001\\Services\\nvlddmkm") })
        XCTAssertTrue(vendorEvents.contains { $0.contains("NGXCore /v FullPath /t REG_SZ /d C:\\Windows\\System32 /f") })
        XCTAssertEqual(Array(events.suffix(3)), ["drain", "stage", "launch"])
        XCTAssertEqual(events.count, 9)
    }

    func testPetitPlanetWebviewRepairBeforeDrain() async throws {
        for region in [GameClientRegion.cn, .channel, .global, .unknown] {
            let events = try await recordedLaunchPreparation(for: .petitPlanet, region: region)
            let key = "HKCU\\Software\\miHoYo\\" + (region == .global ? "PetitPlanet" : "星布谷地")
            let cleanup = region == .unknown ? [] : [
                "reg query \(key)",
                "reg delete \(key) /v MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267 /f",
                "reg delete \(key) /v HOYO_WEBVIEW_RENDER_METHOD_ABTEST_test /f"
            ]
            XCTAssertEqual(events, cleanup + ["drain", "stage", "launch"])
        }
    }

    func testKnownClientRegionOnlyQueriesItsWebviewRegistryKey() async throws {
        for (gameType, mainland, international) in [
            (GameType.zenlessZoneZero, "HKCU\\Software\\miHoYo\\绝区零", "HKCU\\Software\\miHoYo\\ZenlessZoneZero"),
            (.honkaiStarRail, "HKCU\\Software\\miHoYo\\崩坏：星穹铁道", "HKCU\\Software\\Cognosphere\\Star Rail")
        ] {
            let events = try await recordedLaunchPreparation(for: gameType, region: .global)
            XCTAssertEqual(events.filter { $0.hasPrefix("reg query ") }, ["reg query \(international)"])
            XCTAssertEqual(Array(events.suffix(3)), ["drain", "stage", "launch"])
            XCTAssertEqual(GameLaunchPreparation.webviewRegistryKeys(for: gameType, region: .cn), [mainland])
            XCTAssertEqual(GameLaunchPreparation.webviewRegistryKeys(for: gameType, region: .channel), [mainland])
        }
    }

    func testRegistryPreparationFailureCannotReachGraphicsDeploymentBoundary() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try makePreparationWineRecorder(at: root)
        try Data().write(to: root.appendingPathComponent("fail-registry"))
        let record = root.appendingPathComponent("calls")
        do {
            try await GameLaunchPreparation.prepareRegistryAndDrainPrefix(
                gameType: .zenlessZoneZero, wineBinary: binary.path, prefix: root.path,
                enableVendorExtensions: false, processManager: ProcessManager()
            ) {
                try Self.appendPreparationEvent("drain", to: record)
            }
            XCTFail("Failed registry preparation must stop launch before graphics staging")
        } catch ProcessManager.ProcessError.exitWithError(let code, _, _) {
            XCTAssertEqual(code, 42)
        }
        XCTAssertEqual(try preparationEvents(at: record), ["reg query HKCU\\Software\\miHoYo\\绝区零"])
    }

    func testFinalPrefixDrainFailureCannotReachGraphicsDeploymentBoundary() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try makePreparationWineRecorder(at: root)
        let record = root.appendingPathComponent("calls")
        do {
            try await GameLaunchPreparation.prepareRegistryAndDrainPrefix(
                gameType: .genshinImpact, wineBinary: binary.path, prefix: root.path,
                enableVendorExtensions: false, processManager: ProcessManager()
            ) {
                try Self.appendPreparationEvent("drain-failed", to: record)
                throw CocoaError(.fileWriteUnknown)
            }
            XCTFail("An undrained utility server must block renderer deployment and game launch")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteUnknown)
        }
        XCTAssertEqual(try preparationEvents(at: record), ["drain-failed"])
    }

    func testLegacyDualSenseOverrideRestoresOriginalValueBeforeDrainAndKeepsBackupUntilItSucceeds() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try makePreparationWineRecorder(at: root)
        let value = root.appendingPathComponent("dualsense-hidraw")
        let backup = root.appendingPathComponent(".miplay-dualsense-xinput.json")
        let record = root.appendingPathComponent("calls")
        let key = "HKLM\\System\\CurrentControlSet\\Services\\WineBus\\Devices\\054c/0ce6"
        try Data("0".utf8).write(to: value)
        try Data(#"{"hidraw":1}"#.utf8).write(to: backup)

        do {
            try await prepareLegacyDualSenseOverride(at: root, using: binary, drainFails: true)
            XCTFail("Failed drain must surface the error")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteUnknown)
        }
        XCTAssertEqual(try String(contentsOf: value, encoding: .utf8), "1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        // Simulate wineserver restarting without having persisted the restored value.
        try Data("0".utf8).write(to: value)
        try await prepareLegacyDualSenseOverride(at: root, using: binary)
        XCTAssertEqual(try String(contentsOf: value, encoding: .utf8), "1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try preparationEvents(at: record), [
            "reg query \(key) /v Hidraw", "reg add \(key) /v Hidraw /t REG_DWORD /d 1 /f", "drain-failed",
            "reg query \(key) /v Hidraw", "reg add \(key) /v Hidraw /t REG_DWORD /d 1 /f", "drain"
        ])
    }

    func testLegacyDualSenseOverrideRemovesOnlyItsOwnValue() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try makePreparationWineRecorder(at: root)
        let value = root.appendingPathComponent("dualsense-hidraw")
        let backup = root.appendingPathComponent(".miplay-dualsense-xinput.json")
        let record = root.appendingPathComponent("calls")

        try Data("0".utf8).write(to: value)
        try Data("{}".utf8).write(to: backup)
        try await prepareLegacyDualSenseOverride(at: root, using: binary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: value.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))

        try Data("1".utf8).write(to: value)
        try Data("{}".utf8).write(to: backup)
        try await prepareLegacyDualSenseOverride(at: root, using: binary)
        XCTAssertEqual(try String(contentsOf: value, encoding: .utf8), "1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try preparationEvents(at: record).filter { $0.hasPrefix("reg delete ") }.count, 1)
    }

    private func prepareLegacyDualSenseOverride(at root: URL, using binary: URL, drainFails: Bool = false) async throws {
        let record = root.appendingPathComponent("calls")
        let utilityServer = root.appendingPathComponent("utility-server")
        try await GameLaunchPreparation.prepareRegistryAndDrainPrefix(
            gameType: .genshinImpact, wineBinary: binary.path, prefix: root.path,
            enableVendorExtensions: false, processManager: ProcessManager()
        ) {
            try Self.appendPreparationEvent(drainFails ? "drain-failed" : "drain", to: record)
            if drainFails { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.removeItem(at: utilityServer)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: utilityServer.path))
    }

    private func recordedLaunchPreparation(for gameType: GameType, region: GameClientRegion = .unknown) async throws -> [String] {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try makePreparationWineRecorder(at: root)
        let record = root.appendingPathComponent("calls")
        let utilityServer = root.appendingPathComponent("utility-server")
        // Simulate the server already started by prepareGamePrefix/wineboot.
        try Data().write(to: utilityServer)
        try await GameLaunchPreparation.prepareRegistryAndDrainPrefix(
            gameType: gameType, region: region, wineBinary: binary.path, prefix: root.path,
            enableVendorExtensions: true, processManager: ProcessManager()
        ) {
            try FileManager.default.removeItem(at: utilityServer)
            try Self.appendPreparationEvent("drain", to: record)
        }
        // Registry utilities recreate the marker. A late command would leave
        // the utility server alive when staging and the game become reachable.
        XCTAssertFalse(FileManager.default.fileExists(atPath: utilityServer.path))
        try Self.appendPreparationEvent("stage", to: record)
        try Self.appendPreparationEvent("launch", to: record)
        return try preparationEvents(at: record)
    }

    private func makePreparationWineRecorder(at root: URL) throws -> URL {
        let binary = root.appendingPathComponent("fake-wine")
        let script = #"""
        #!/bin/sh
        printf '%s\n' "$*" >> "$WINEPREFIX/calls"
        : > "$WINEPREFIX/utility-server"
        if [ -f "$WINEPREFIX/fail-registry" ]; then exit 42; fi
        if [ "$2" = query ]; then
          case "$3" in
            *星布谷地|*PetitPlanet)
              printf '    MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267    REG_BINARY    49535200\r\n'
              printf '    OtherSetting    REG_SZ    keep\r\n' ;;
          esac
        fi
        if [ "$3" = 'HKLM\System\CurrentControlSet\Services\WineBus\Devices\054c/0ce6' ] && [ "$5" = 'Hidraw' ]; then
          value="$WINEPREFIX/dualsense-hidraw"
          case "$2" in
            query) [ -f "$value" ] || exit 1; printf '    Hidraw    REG_DWORD    0x%x\n' "$(cat "$value")" ;;
            add) printf '%s' "$9" > "$value" ;;
            delete) rm "$value" ;;
          esac
          exit $?
        fi
        if [ "$2" = "query" ]; then
          case "$3" in
            *ZenlessZoneZero|*'Star Rail') exit 1 ;;
          esac
          printf '    HOYO_WEBVIEW_RENDER_METHOD_ABTEST_test    REG_DWORD    0x1\n'
        fi
        exit 0
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return binary
    }

    private func preparationEvents(at record: URL) throws -> [String] {
        try String(contentsOf: record, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
    }

    nonisolated private static func appendPreparationEvent(_ event: String, to record: URL) throws {
        let content = Data((event + "\n").utf8)
        if !FileManager.default.fileExists(atPath: record.path) {
            try content.write(to: record)
            return
        }
        let handle = try FileHandle(forWritingTo: record)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: content)
    }
}
