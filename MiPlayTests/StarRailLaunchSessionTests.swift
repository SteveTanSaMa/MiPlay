import CryptoKit
import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    func testStarRailSessionStagesBeforeLaunchAndRestoresAfterExitOrCancel() async throws {
        let externalPath = ProcessInfo.processInfo.environment["MIPLAY_EXFAT_TEST_ROOT"]
        for scenario in ["normal", "cancel"] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let installationParent = externalPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? directory
            guard try installationParent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileNoSuchFile)
            }
            let root = installationParent.appendingPathComponent("MiPlay-HSR-Session-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let support = directory.appendingPathComponent("Support")
            let plugins = root.appendingPathComponent("StarRail_Data/Plugins/x86_64")
            try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
            let pluginBytes: [String: Data] = [
                "vulkan-1.dll": Data("official fixture Vulkan loader".utf8)
            ]
            let childStarted = root.appendingPathComponent("child-started")
            let executable = Data("""
            game_directory=$(dirname "$0")
            [ ! -f "$game_directory/StarRail_Data/Plugins/x86_64/vulkan-1.dll" ] || exit 63
            printf '%s\\n' "$@" > "$game_directory/received-arguments"
            printf ready > "$game_directory/child-started"
            while [ ! -f "$game_directory/exit-now" ]; do sleep 0.05; done
            exit 0
            """.utf8)
            try executable.write(to: root.appendingPathComponent("StarRail.exe"))
            try Data("[General]\ngame_version=9.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
                .write(to: root.appendingPathComponent("config.ini"))
            var files = ["StarRail.exe": executable]
            for (name, bytes) in pluginBytes {
                try bytes.write(to: plugins.appendingPathComponent(name))
                files["StarRail_Data/Plugins/x86_64/\(name)"] = bytes
            }
            let entries = try files.sorted(by: { $0.key < $1.key }).map { path, bytes in
                try JSONEncoder().encode(VersionChecker.PkgVersionEntry(
                    remoteName: path, fileSize: Int64(bytes.count),
                    md5: Insecure.MD5.hash(data: bytes).lowercaseHexString
                ))
            }
            try entries.reduce(into: Data()) { $0.append($1); $0.append(0x0a) }
                .write(to: root.appendingPathComponent("pkg_version"))

            let fileSystem = GameFileSystemRepository(appSupportDirectory: support, bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: root, isStale: false) }, refresh: { _, _ in Data([2]) },
                startAccessing: { _ in true }, stopAccessing: { _ in }
            ))
            let game = Game(id: GameType.honkaiStarRail.rawValue, type: .honkaiStarRail,
                location: GameLocation(gameID: GameType.honkaiStarRail.rawValue, bookmarkData: Data([1]),
                    lastKnownPath: root.path, scope: .readWrite, resolutionState: .resolvable),
                state: .updateAvailable, version: "9.0.0", lastLaunchDate: nil, solutionApplications: [])
            let pair = try makeFixedWineRuntimePair(appSupport: support)
            let wineBinary = URL(fileURLWithPath: pair.runtime.binaryPath)
            let fixtureWine = try String(contentsOf: wineBinary, encoding: .utf8)
            let jadeiteRoute = #"""
              *jadeite.exe)
                shift
                target="${1#Z:}"
                shift
                target=$(printf '%s' "$target" | /usr/bin/tr '\\' '/')
                [ "$1" != -- ] || shift
                exec /bin/sh "$target" "$@"
                ;;
            """#
            try fixtureWine.replacingOccurrences(of: "  *) exec /bin/sh \"$@\" ;;", with: jadeiteRoute + "\n  *) exec /bin/sh \"$@\" ;;")
                .write(to: wineBinary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wineBinary.path)
            let store = PersistenceStore(baseURL: directory.appendingPathComponent("Store"))
            try await store.writeAppData(AppData(games: [game], managedWineRuntime: pair.runtime, sharedWinePrefix: pair.prefix))
            let logger = LogWriter(fileSystemRepository: fileSystem)
            let process = ProcessManager()
            let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
            let manager = WineVersionManager(networkProvider: NetworkDownloadProvider(), fileSystemRepository: fileSystem,
                persistenceStore: store, wineVersionDownloader: WineVersionDownloader(networkProvider: NetworkDownloadProvider(),
                    fileSystemRepository: fileSystem, processManager: process, logWriter: logger),
                logWriter: logger, wineRuntimeProvider: wine)
            await manager.initialize()
            let registry = GameRegistry(persistenceStore: store, fileSystemRepository: fileSystem,
                stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(), logWriter: logger)
            await registry.initialize()
            let verifier = FileIntegrityVerifier(fileSystemRepository: fileSystem, manifests: [.honkaiStarRail: .init(
                gameID: game.id, version: game.version,
                files: files.mapValues { SHA256.hash(data: $0).lowercaseHexString },
                fileSizes: files.mapValues { Int64($0.count) }
            )])
            let validator = PreLaunchValidator(fileSystemRepository: fileSystem,
                systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
                wineRuntimeProvider: wine, wineVersionManager: manager, integrityVerifier: verifier,
                gameRegistry: registry, logWriter: logger)
            let session = GameLaunchSession(gameID: game.id, preLaunchValidator: validator,
                wineRuntimeProvider: wine, wineVersionManager: manager, processManager: process,
                performanceOptionManager: PerformanceOptionManager(persistenceStore: store, logWriter: logger),
                gameRegistry: registry, fileSystemRepository: fileSystem, logWriter: logger)
            do {
                let result = await session.launch(game: game)
                guard case .success = result else {
                    await session.cancelLaunch()
                    return XCTFail("Synthetic Star Rail launch failed: \(result)")
                }
                let startedDeadline = ContinuousClock.now + .seconds(5)
                while !FileManager.default.fileExists(atPath: childStarted.path), ContinuousClock.now < startedDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: childStarted.path))
                XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("received-arguments"), encoding: .utf8),
                               "-disable-gpu-skinning\n")
                XCTAssertEqual(LaunchCompatibilityEnvironment.pendingGameFileRestorations(gameType: .honkaiStarRail,
                    gameDirectory: root).count, 1)
                XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: root, access: .install))
                if scenario == "cancel" { await session.cancelLaunch() }
                else { try Data().write(to: root.appendingPathComponent("exit-now")) }
                let finishedDeadline = ContinuousClock.now + .seconds(8)
                while await session.hasActiveSession(), ContinuousClock.now < finishedDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let remainsActive = await session.hasActiveSession()
                XCTAssertFalse(remainsActive)
                for (name, bytes) in pluginBytes {
                    XCTAssertEqual(try Data(contentsOf: plugins.appendingPathComponent(name)), bytes)
                }
                XCTAssertTrue(LaunchCompatibilityEnvironment.pendingGameFileRestorations(gameType: .honkaiStarRail,
                    gameDirectory: root).isEmpty)
                XCTAssertNotNil(try GameInstallationLease.acquireIfAvailable(at: root, access: .install))
                let pendingRecovery = try await store.readAppData().recoveryRecords.filter { $0.resolvedAt == nil }
                XCTAssertTrue(pendingRecovery.isEmpty)
                let restored = await registry.getGame(by: game.id)
                XCTAssertEqual(restored?.state, .updateAvailable)
                XCTAssertNil(restored?.lastLaunchFailure)
                await session.cancelLaunch()
            } catch {
                await session.cancelLaunch()
                throw error
            }
        }
    }
}
