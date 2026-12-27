// Source: Implementation maintenance split -> Wine task lifecycle, cancellation, and readiness
import CryptoKit
import Darwin
import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    private struct WineStartupFixture {
        let root: URL
        let support: URL
        let runtime: URL
        let prefix: URL
        let commands: URL
        let persistence: PersistenceStore
    }

    private func makeWineStartupFixture() async throws -> WineStartupFixture {
        let root = try makeTemporaryDirectory()
        let support = root.appendingPathComponent("Support", isDirectory: true)
        var pair = try makeFixedWineRuntimePair(appSupport: support)
        pair.runtime.revision = "committed-before-restart"
        pair.runtime.verifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        pair.prefix.verifiedAt = Date(timeIntervalSince1970: 1_700_000_001)
        let runtime = URL(fileURLWithPath: pair.runtime.rootPath, isDirectory: true)
        let prefix = URL(fileURLWithPath: pair.prefix.absolutePath, isDirectory: true)
        let wine = #"""
        #!/bin/sh
        printf 'wine:%s\n' "$1" >> "$(dirname "$0")/../commands.log"
        case "$1" in
          --version) printf 'wine-startup-fixture\n' ;;
          wineboot) mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/dosdevices" ;;
          reg) exit 0 ;;
          *) exit 51 ;;
        esac
        """#
        let server = #"""
        #!/bin/sh
        printf 'wineserver:%s\n' "$1" >> "$(dirname "$0")/../commands.log"
        exit 0
        """#
        for (name, script) in [("wine", wine), ("wineserver", server)] {
            let url = runtime.appendingPathComponent("bin/\(name)")
            try Data(script.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try Data("preserve-existing-user-settings\n".utf8).write(to: prefix.appendingPathComponent("user.reg"))
        let persistence = PersistenceStore(baseURL: root.appendingPathComponent("State", isDirectory: true))
        var data = AppData()
        data.managedWineRuntime = pair.runtime
        data.sharedWinePrefix = pair.prefix
        try await persistence.writeAppData(data)
        return WineStartupFixture(root: root, support: support, runtime: runtime, prefix: prefix,
                                  commands: runtime.appendingPathComponent("commands.log"), persistence: persistence)
    }

    private func makeWineStartupManager(_ fixture: WineStartupFixture) async -> (
        manager: WineVersionManager, provider: WineRuntimeProvider
    ) {
        let files = GameFileSystemRepository(appSupportDirectory: fixture.support)
        let logger = LogWriter(fileSystemRepository: files)
        let process = ProcessManager()
        let network = NetworkDownloadProvider()
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: files,
                                           logWriter: logger, persistenceStore: fixture.persistence)
        let manager = WineVersionManager(
            networkProvider: network, fileSystemRepository: files, persistenceStore: fixture.persistence,
            wineVersionDownloader: WineVersionDownloader(networkProvider: network, fileSystemRepository: files,
                                                         processManager: process, logWriter: logger),
            logWriter: logger, wineRuntimeProvider: provider
        )
        await manager.initialize()
        return (manager, provider)
    }

    private func wineStartupCommands(_ fixture: WineStartupFixture) throws -> [String] {
        guard FileManager.default.fileExists(atPath: fixture.commands.path) else { return [] }
        return try String(contentsOf: fixture.commands, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func testCommittedWineStartupReusesPairWithoutMutatingSeed() async throws {
        let fixture = try await makeWineStartupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try await fixture.persistence.readAppData()
        let registryBefore = try Data(contentsOf: fixture.prefix.appendingPathComponent("user.reg"))
        // A completed setup must remain usable even if an unrelated later
        // AppData write would fail. This detects accidental recommit attempts.
        await fixture.persistence.injectWriteFailure("Read-only startup must not write AppData")
        let first = await makeWineStartupManager(fixture)
        let ready = await first.manager.checkStartupReadiness()
        XCTAssertEqual(ready, .ready(versionPath: fixture.runtime.resolvingSymlinksInPath().path))
        let firstReuse = try await first.manager.setupExistingManagedRuntimeIfPresent()
        let secondReuse = try await first.manager.setupExistingManagedRuntimeIfPresent()
        XCTAssertTrue(firstReuse)
        XCTAssertTrue(secondReuse)
        XCTAssertEqual(try wineStartupCommands(fixture), ["wine:--version"])

        // A fresh provider models another app launch: one fresh executable
        // probe remains mandatory, without booting or stopping a Wine session.
        let restarted = await makeWineStartupManager(fixture)
        let restartedReuse = try await restarted.manager.setupExistingManagedRuntimeIfPresent()
        XCTAssertTrue(restartedReuse)
        XCTAssertEqual(try wineStartupCommands(fixture), ["wine:--version", "wine:--version"])
        let after = try await fixture.persistence.readAppData()
        XCTAssertEqual(after.managedWineRuntime, before.managedWineRuntime)
        XCTAssertEqual(after.sharedWinePrefix, before.sharedWinePrefix)
        XCTAssertEqual(try Data(contentsOf: fixture.prefix.appendingPathComponent("user.reg")), registryBefore)
    }

    func testWineStartupRepairsInvalidRecordsAndMissingPrefix() async throws {
        for missingPrefix in [false, true] {
            let fixture = try await makeWineStartupFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            if missingPrefix {
                try FileManager.default.removeItem(at: fixture.prefix)
            } else {
                try await fixture.persistence.updateAppData { data in
                    data.managedWineRuntime?.rootPath = "/stale/runtime"
                    data.sharedWinePrefix?.absolutePath = "/stale/prefix"
                }
            }
            let session = await makeWineStartupManager(fixture)
            let before = await session.manager.checkStartupReadiness()
            XCTAssertEqual(before, .prefixNotReady(gameID: nil))
            let repaired = try await session.manager.setupExistingManagedRuntimeIfPresent()
            XCTAssertTrue(repaired)
            let after = await session.manager.checkStartupReadiness()
            XCTAssertEqual(after, .ready(versionPath: fixture.runtime.resolvingSymlinksInPath().path))
            let persisted = try await fixture.persistence.readAppData()
            XCTAssertEqual(persisted.managedWineRuntime?.rootPath, fixture.runtime.resolvingSymlinksInPath().path)
            XCTAssertEqual(persisted.sharedWinePrefix?.absolutePath, fixture.prefix.resolvingSymlinksInPath().path)
            XCTAssertNotEqual(persisted.managedWineRuntime?.revision, "committed-before-restart")
            let commands = try wineStartupCommands(fixture)
            XCTAssertTrue(commands.contains("wineserver:-k"), "Repair must retain owned-prefix cleanup")
            XCTAssertEqual(commands.contains("wine:wineboot"), missingPrefix)
        }
    }

    func testWineStartupJournalRequiresRecoveryWithoutBlockingLegacyReadiness() async throws {
        let fixture = try await makeWineStartupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = fixture.prefix.appendingPathComponent(".miplay-graphics-deployment", isDirectory: true)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        let session = await makeWineStartupManager(fixture)
        let startup = await session.manager.checkStartupReadiness()
        XCTAssertEqual(startup, .prefixNotReady(gameID: nil))
        let ordinary = await session.manager.checkReadiness()
        XCTAssertEqual(ordinary, .ready(versionPath: fixture.runtime.resolvingSymlinksInPath().path))
        // Legacy recovery must still obtain its observation lease before it
        // can restore the journal; rejecting that path would make it permanent.
        let lease = try await session.manager.acquireSharedPrefixLease()
        try await session.provider.releaseSharedPrefixLease(lease)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertEqual(try wineStartupCommands(fixture), ["wine:--version"])
    }

    func testWineStartupRejectsUnfinishedSetupRecordsAndGuards() async throws {
        for useGuard in [false, true] {
            for target in [WineVersionManager.fixedRuntimeTag, WineVersionManager.sharedPrefixIdentity] {
                let fixture = try await makeWineStartupFixture()
                defer { try? FileManager.default.removeItem(at: fixture.root) }
                let record = RecoveryRecord(kind: "wineRuntimeSetup", target: target, phase: "runtimePairCommit",
                                            detail: "Interrupted fixture setup", payload: ["runtimePath": fixture.runtime.path])
                if useGuard { try await fixture.persistence.writeRecoveryGuard(record) }
                else { try await fixture.persistence.appendRecoveryRecord(record) }
                let before = try await fixture.persistence.readAppData()
                let session = await makeWineStartupManager(fixture)
                let readiness = await session.manager.checkStartupReadiness()
                guard case .error(let message) = readiness else {
                    XCTFail("Unfinished setup must block startup: \(readiness)")
                    continue
                }
                let blockedMessage = L10n.text("固定 Wine runtime/shared prefix 存在未完成恢复事实")
                XCTAssertTrue(message.contains(blockedMessage))
                do {
                    _ = try await session.manager.setupExistingManagedRuntimeIfPresent()
                    XCTFail("Direct setup must not bypass the recovery guard")
                } catch WineVersionManager.VersionManagerError.recoveryRequired(let detail) {
                    XCTAssertEqual(detail, blockedMessage)
                }
                XCTAssertEqual(try wineStartupCommands(fixture), [], "Recovery gate must run before any Wine process")
                let after = try await fixture.persistence.readAppData()
                XCTAssertEqual(after.managedWineRuntime, before.managedWineRuntime)
                XCTAssertEqual(after.sharedWinePrefix, before.sharedWinePrefix)
                let pending = useGuard ? try await fixture.persistence.readRecoveryGuards() : after.recoveryRecords
                XCTAssertTrue(pending.contains { $0.id == record.id && $0.resolvedAt == nil })
            }
        }
    }

    func testExistingManagedRuntimeIsPreparedWithoutCatalogNetwork() async throws {
        let appSupport = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let persistenceURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: persistenceURL) }

        let runtimeRoot = appSupport
            .appendingPathComponent("WineVersions", isDirectory: true)
            .appendingPathComponent(WineVersionManager.fixedRuntimeTag, isDirectory: true)
        let binDirectory = runtimeRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        let wine = binDirectory.appendingPathComponent("wine")
        let wineScript = """
        #!/bin/sh
        case "$1" in
          --version) printf 'wine-11.0\\n' ;;
          wineboot)
            mkdir -p "$WINEPREFIX/drive_c" "$WINEPREFIX/dosdevices"
            ;;
          *) exit 0 ;;
        esac
        """
        try Data(wineScript.utf8).write(to: wine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wine.path)
        let wineserver = binDirectory.appendingPathComponent("wineserver")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: wineserver)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wineserver.path)

        let fileSystem = GameFileSystemRepository(appSupportDirectory: appSupport)
        let persistence = PersistenceStore(baseURL: persistenceURL)
        try await persistence.writeAppData(AppData())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let provider = WineRuntimeProvider(
            processManager: process,
            fileSystemRepository: fileSystem,
            logWriter: logger
        )
        let manager = WineVersionManager(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            persistenceStore: persistence,
            wineVersionDownloader: WineVersionDownloader(
                networkProvider: NetworkDownloadProvider(),
                fileSystemRepository: fileSystem,
                processManager: process,
                logWriter: logger
            ),
            logWriter: logger,
            wineRuntimeProvider: provider
        )
        await manager.initialize()

        let didPrepare = try await manager.setupExistingManagedRuntimeIfPresent()
        XCTAssertTrue(didPrepare)

        let prefixURL = appSupport
            .appendingPathComponent("WinePrefixes", isDirectory: true)
            .appendingPathComponent("shared", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prefixURL.appendingPathComponent("drive_c").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prefixURL.appendingPathComponent("dosdevices").path))

        let persisted = try await persistence.readAppData()
        XCTAssertEqual(persisted.managedWineRuntime?.identity, WineVersionManager.fixedRuntimeTag)
        XCTAssertEqual(persisted.sharedWinePrefix?.identity, WineVersionManager.sharedPrefixIdentity)
        XCTAssertEqual(persisted.sharedWinePrefix?.absolutePath, prefixURL.path)
        let readiness = await manager.checkReadiness()
        XCTAssertEqual(readiness, .ready(versionPath: runtimeRoot.path))

        // Reproduce a Wine 12 install interrupted after committing the runtime
        // while the existing shared seed still belongs to Wine 11.22.
        let tag = "wineforge-12.0-rc2-0.6.11"
        let nextRoot = runtimeRoot.deletingLastPathComponent().appendingPathComponent(tag)
        try FileManager.default.copyItem(at: runtimeRoot, to: nextRoot)
        try await manager.markVersionInstalled(tagName: tag)
        let failure = RecoveryRecord(kind: "wineRuntimeSetup", target: tag,
            phase: "runtimePairCommit", detail: "expired lease",
            payload: ["prefixIdentity": WineVersionManager.sharedPrefixIdentity,
                      "runtimePath": nextRoot.resolvingSymlinksInPath().path])
        try await persistence.appendRecoveryRecord(failure)
        let repaired = try await manager.setupExistingManagedRuntimeIfPresent(tagName: tag)
        XCTAssertTrue(repaired)
        let updated = try await persistence.readAppData()
        XCTAssertEqual(updated.sharedWinePrefix?.runtimeIdentity, tag)
        XCTAssertNotNil(updated.recoveryRecords.first { $0.id == failure.id }?.resolvedAt)
        let lease = try await manager.acquireSharedPrefixLease()
        XCTAssertEqual(lease.prefix.runtimeIdentity, tag)
        try await provider.releaseSharedPrefixLease(lease)

    }

    func testPreLaunchValidatorRequiresIntegrityManifestBeforeLaunch() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("exe".utf8).write(to: directory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=7.0.0\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))

        let supportDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let fileSystem = GameFileSystemRepository(
            appSupportDirectory: supportDirectory,
            bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: directory, isStale: false) },
                refresh: { _, _ in Data([2]) },
                startAccessing: { _ in true },
                stopAccessing: { _ in }
            )
        )
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let pair = try makeFixedWineRuntimePair(appSupport: supportDirectory)
        try await store.writeAppData(AppData(
            games: [
                Game(
                    id: GameType.genshinImpact.rawValue,
                    type: .genshinImpact,
                    location: GameLocation(
                        gameID: GameType.genshinImpact.rawValue,
                        bookmarkData: Data([1]),
                        lastKnownPath: directory.path,
                        resolutionState: .resolvable
                    ),
                    state: .installed,
                    version: "7.0.0",
                    lastLaunchDate: nil,
                    solutionApplications: []
                )
            ],
            managedWineRuntime: pair.runtime,
            sharedWinePrefix: pair.prefix
        ))

        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector { _ in
                (free: UInt64.max, total: UInt64.max)
            },
            logWriter: logger
        )
        await registry.initialize()
        let wineDownloader = WineVersionDownloader(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            processManager: process,
            logWriter: logger
        )
        let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
        let manager = WineVersionManager(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            persistenceStore: store,
            wineVersionDownloader: wineDownloader,
            logWriter: logger,
            wineRuntimeProvider: wine
        )
        await manager.initialize()
        let validator = PreLaunchValidator(
            fileSystemRepository: fileSystem,
            systemDetector: SystemEnvironmentDetector { _ in
                (free: UInt64.max, total: UInt64.max)
            },
            wineRuntimeProvider: wine,
            wineVersionManager: manager,
            integrityVerifier: FileIntegrityVerifier(fileSystemRepository: fileSystem),
            gameRegistry: registry
        )

        guard let registeredGame = await registry.getGame(by: GameType.genshinImpact.rawValue) else {
            return XCTFail("Expected registered game")
        }
        let result = await validator.validate(game: registeredGame)
        XCTAssertFalse(result.isPassed)
        XCTAssertTrue(result.errors.contains {
            if case .integrityUnsupported = $0 { return true }
            return false
        })

        // The same incomplete installation on a genuinely full volume must
        // fail on headroom before the verifier is asked to read any files.
        let fullVolume = PreLaunchValidator(
            fileSystemRepository: fileSystem, systemDetector: SystemEnvironmentDetector { _ in (free: 0, total: 100) },
            wineRuntimeProvider: wine, wineVersionManager: manager,
            integrityVerifier: FileIntegrityVerifier(fileSystemRepository: fileSystem), gameRegistry: registry
        )
        let full = await fullVolume.validate(game: registeredGame)
        guard full.errors.count == 1, case .diskSpaceInsufficient(_, _, 0) = full.errors[0] else {
            return XCTFail("Expected the launch space check to fail before integrity verification")
        }
    }

    private func makeLaunchDLLFixture() throws -> (directory: URL, gameRoot: URL, official: Data,
                                                   replacement: Data, policy: GameLaunchDLLReplacement) {
        let directory = try makeTemporaryDirectory()
        let gameRoot = directory.appendingPathComponent("Game", isDirectory: true)
        let replacementURL = directory.appendingPathComponent("Compatibility/replacement/mhypbase.dll")
        let backupURL = directory.appendingPathComponent("Compatibility/official/mhypbase.dll")
        try FileManager.default.createDirectory(at: gameRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacementURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let official = Data("official game library contents".utf8)
        let replacement = Data("local compatibility library".utf8)
        try official.write(to: gameRoot.appendingPathComponent("mhypbase.dll"))
        try replacement.write(to: replacementURL)
        let policy = GameLaunchDLLReplacement(replacementURL: replacementURL, backupURL: backupURL,
            officialSHA256: SHA256.hash(data: official).lowercaseHexString, officialSize: UInt64(official.count),
            replacementSHA256: SHA256.hash(data: replacement).lowercaseHexString, replacementSize: UInt64(replacement.count))
        return (directory, gameRoot, official, replacement, policy)
    }

    private func importedDLLFixtureBytes(_ marker: UInt8 = 1) -> Data {
        var bytes = Data(repeating: 0, count: 128)
        bytes[0] = 0x4d; bytes[1] = 0x5a; bytes[60] = 64
        bytes[64] = 0x50; bytes[65] = 0x45; bytes[68] = 0x64; bytes[69] = 0x86
        bytes[87] = 0x20; bytes[88] = 0x0b; bytes[89] = 0x02; bytes[127] = marker
        return bytes
    }

    private func writeDLLManifest(_ bytes: Data, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try bytes.write(to: root.appendingPathComponent("mhypbase.dll"))
        let entry = VersionChecker.PkgVersionEntry(remoteName: "mhypbase.dll", fileSize: Int64(bytes.count),
                                                   md5: Insecure.MD5.hash(data: bytes).lowercaseHexString)
        try JSONEncoder().encode(entry).write(to: root.appendingPathComponent("pkg_version"))
    }

    private func dllGame(_ type: GameType, root: URL, version: String = "1.0.0") -> Game {
        Game(id: type.rawValue, type: type, installPath: root.path, state: .installed, version: version,
             lastLaunchDate: nil, solutionApplications: [])
    }

    func testImportedLaunchDLLSelectionIsIndependentForAllGames() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        var selections: [GameType: GameDLLReplacementStore.Selection] = [:]
        for (index, type) in GameType.allCases.enumerated() {
            let replacement = importedDLLFixtureBytes(UInt8(index + 1))
            try replacement.write(to: source)
            let selected = try await store.importLibrary(from: source, for: type)
            selections[type] = selected
            let root = directory.appendingPathComponent(type.rawValue)
            let official = Data("official \(type.rawValue)".utf8)
            try writeDLLManifest(official, root: root)
            let game = dllGame(type, root: root)
            let policy = try XCTUnwrap(store.configured(for: game, root: root))
            XCTAssertEqual(policy.replacementSHA256, selected.sha256)
            XCTAssertTrue(try store.hasWork(for: game, root: root))
            try await policy.applyAfterVerification(root: root)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("mhypbase.dll")), replacement)
            XCTAssertNotNil(try store.pendingRestoration(for: game, root: root))
            let restored = try await policy.restoreOfficial(root: root)
            XCTAssertTrue(restored)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("mhypbase.dll")), official)
            XCTAssertNil(try store.pendingRestoration(for: game, root: root))
        }
        let reopened = GameDLLReplacementStore(support: store.support)
        for type in GameType.allCases { XCTAssertEqual(try reopened.selection(for: type), selections[type]) }
        XCTAssertEqual(Set(selections.values.map(\.sha256)).count, GameType.allCases.count)
    }

    func testImportedLaunchDLLRecoverySurvivesReimportRemovalAndDeletedPayload() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Game")
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        try importedDLLFixtureBytes().write(to: source)
        _ = try await store.importLibrary(from: source, for: .honkaiStarRail)
        let official = Data("official HSR library".utf8)
        try writeDLLManifest(official, root: root)
        let game = dllGame(.honkaiStarRail, root: root)
        let first = try XCTUnwrap(store.configured(for: game, root: root))
        try await first.applyAfterVerification(root: root)
        try importedDLLFixtureBytes(2).write(to: source)
        let second = try await store.importLibrary(from: source, for: game.type)
        XCTAssertNotEqual(first.replacementSHA256, second.sha256)
        try store.removeSelection(for: game.type)
        try FileManager.default.removeItem(at: first.replacementURL)
        XCTAssertNil(try store.selection(for: game.type))
        XCTAssertTrue(try store.hasWork(for: game, root: root))
        let reopened = GameDLLReplacementStore(support: store.support)
        let recovery = try XCTUnwrap(reopened.pendingRestoration(for: game, root: root))
        XCTAssertEqual(recovery.replacementSHA256, first.replacementSHA256)
        let restored = try await recovery.restoreOfficial(root: root)
        XCTAssertTrue(restored)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("mhypbase.dll")), official)
        XCTAssertNil(try reopened.pendingRestoration(for: game, root: root))
        XCTAssertFalse(try reopened.hasWork(for: game, root: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.backupURL.path))
    }

    func testImportedLaunchDLLRecoveryIsBoundToInstallationAndOfficialManifest() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Game")
        let otherRoot = directory.appendingPathComponent("OtherGame")
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        try importedDLLFixtureBytes().write(to: source)
        _ = try await store.importLibrary(from: source, for: .genshinImpact)
        try writeDLLManifest(Data("first official".utf8), root: root)
        try writeDLLManifest(Data("other official".utf8), root: otherRoot)
        let game = dllGame(.genshinImpact, root: root)
        let policy = try XCTUnwrap(store.configured(for: game, root: root))
        try await policy.applyAfterVerification(root: root)
        XCTAssertNil(try store.pendingRestoration(for: game, root: otherRoot))
        do {
            _ = try await policy.restoreOfficial(root: otherRoot)
            XCTFail("A restore snapshot must not apply to another installation")
        } catch {}
        let updated = Data("second official after independent update".utf8)
        try writeDLLManifest(updated, root: root)
        XCTAssertNil(try store.pendingRestoration(for: game, root: root))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("mhypbase.dll")), updated)
        let next = try XCTUnwrap(store.configured(for: dllGame(game.type, root: root, version: "2.0.0"), root: root))
        XCTAssertNotEqual(next.backupURL, policy.backupURL)
        try await next.applyAfterVerification(root: root)
        _ = try await next.restoreOfficial(root: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: policy.backupURL.path))
        XCTAssertEqual(try Data(contentsOf: next.backupURL), updated)
    }

    func testImportedLaunchDLLRejectsUnknownOfficialAndChangedManifest() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Game")
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        try importedDLLFixtureBytes().write(to: source)
        _ = try await store.importLibrary(from: source, for: .genshinImpact)
        let official = Data("official verified library".utf8)
        try writeDLLManifest(official, root: root)
        let game = dllGame(.genshinImpact, root: root)
        let policy = try XCTUnwrap(store.configured(for: game, root: root))
        let manifest = root.appendingPathComponent("pkg_version")
        var changed = try Data(contentsOf: manifest)
        changed.append(0x0a)
        try changed.write(to: manifest)
        do {
            try await policy.applyAfterVerification(root: root)
            XCTFail("Manifest changes since verification must prevent replacement")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("mhypbase.dll")), official)
        XCTAssertNil(try store.pendingRestoration(for: game, root: root))
        let fresh = try XCTUnwrap(store.configured(for: game, root: root))
        try await fresh.applyAfterVerification(root: root)
        let unknown = Data("unknown external mutation".utf8)
        try unknown.write(to: root.appendingPathComponent("mhypbase.dll"))
        XCTAssertThrowsError(try store.configured(for: game, root: root))
        let recovery = try XCTUnwrap(store.pendingRestoration(for: game, root: root))
        do {
            _ = try await recovery.restoreOfficial(root: root)
            XCTFail("An unrecognized target must remain untouched")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("mhypbase.dll")), unknown)
        XCTAssertNotNil(try store.pendingRestoration(for: game, root: root))
    }

    func testImportedLaunchDLLRejectsInvalidPEAndUnverifiedLegacyPayload() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        try Data("not a DLL".utf8).write(to: source)
        do {
            _ = try await store.importLibrary(from: source, for: .genshinImpact)
            XCTFail("An arbitrary file must not become a selected DLL")
        } catch {}
        XCTAssertNil(try store.selection(for: .genshinImpact))
        let legacy = store.support.appendingPathComponent("GameCompatibility/ZenlessZoneZero/3.3.0/replacement/mhypbase.dll")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try importedDLLFixtureBytes().write(to: legacy)
        XCTAssertThrowsError(try store.selection(for: .zenlessZoneZero))
        try store.removeSelection(for: .zenlessZoneZero)
        XCTAssertNil(try store.selection(for: .zenlessZoneZero), "A removed selection must not migrate again")
    }

    func testConcurrentIdenticalLaunchDLLImportsReuseOneImmutablePayload() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        try importedDLLFixtureBytes().write(to: source)
        let selections = try await withThrowingTaskGroup(of: GameDLLReplacementStore.Selection.self) { group in
            for _ in 0..<8 {
                group.addTask { try await store.importLibrary(from: source, for: .honkaiStarRail) }
            }
            var result: [GameDLLReplacementStore.Selection] = []
            for try await selected in group { result.append(selected) }
            return result
        }
        XCTAssertEqual(selections.count, 8)
        XCTAssertEqual(Set(selections.map(\.sha256)).count, 1)
        XCTAssertEqual(try store.selection(for: .honkaiStarRail), selections.first)
        try store.removeSelection(for: .honkaiStarRail)
        XCTAssertNil(try store.selection(for: .honkaiStarRail))
    }

    func testCancelledLaunchDLLImportKeepsThePreviousSelection() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GameDLLReplacementStore(support: directory.appendingPathComponent("Support"))
        let source = directory.appendingPathComponent("mhypbase.dll")
        try importedDLLFixtureBytes().write(to: source)
        let original = try await store.importLibrary(from: source, for: .genshinImpact)
        try importedDLLFixtureBytes(2).write(to: source)
        let task = Task { try await store.importLibrary(from: source, for: .genshinImpact) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("An already cancelled import must not change the selection")
        } catch is CancellationError {}
        XCTAssertEqual(try store.selection(for: .genshinImpact), original)
    }

    func testLaunchDLLReplacementBacksUpOfficialAndRestoresBeforeNextVerification() async throws {
        let fixture = try makeLaunchDLLFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let target = fixture.gameRoot.appendingPathComponent("mhypbase.dll")
        let initial = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
        XCTAssertFalse(initial)
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
        XCTAssertEqual(try Data(contentsOf: target), fixture.replacement)
        XCTAssertEqual(try Data(contentsOf: fixture.policy.backupURL), fixture.official)
        let backupBefore = try FileManager.default.attributesOfItem(atPath: fixture.policy.backupURL.path)

        let restored = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
        XCTAssertTrue(restored)
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
        XCTAssertEqual(try Data(contentsOf: target), fixture.replacement)
        XCTAssertEqual(try Data(contentsOf: fixture.policy.backupURL), fixture.official)
        let backupAfter = try FileManager.default.attributesOfItem(atPath: fixture.policy.backupURL.path)
        XCTAssertEqual(backupBefore[.systemFileNumber] as? NSNumber, backupAfter[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(backupBefore[.modificationDate] as? Date, backupAfter[.modificationDate] as? Date)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.gameRoot.path)
            .contains { $0.hasPrefix(".miplay-launch-dll-") })
    }

    func testLaunchDLLReplacementPreservesFilesWhenSourceBackupOrTargetIsInvalid() async throws {
        let fixture = try makeLaunchDLLFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let target = fixture.gameRoot.appendingPathComponent("mhypbase.dll")
        let wrongSource = Data(repeating: 0, count: fixture.replacement.count)
        try wrongSource.write(to: fixture.policy.replacementURL)
        do {
            try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
            XCTFail("A same-size replacement with the wrong hash must fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.policy.backupURL.path))

        try fixture.replacement.write(to: fixture.policy.replacementURL)
        let unknown = Data("unknown installed data".utf8)
        try unknown.write(to: target)
        let unrecognized = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
        XCTAssertFalse(unrecognized)
        XCTAssertEqual(try Data(contentsOf: target), unknown)
        do {
            try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
            XCTFail("An unverified installed DLL must not be backed up or replaced")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), unknown)

        try fixture.replacement.write(to: target)
        do {
            _ = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
            XCTFail("A missing official backup must prevent restoration")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.replacement)
        try FileManager.default.createDirectory(at: fixture.policy.backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let badBackup = Data(repeating: 0, count: fixture.official.count)
        try badBackup.write(to: fixture.policy.backupURL)
        do {
            _ = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
            XCTFail("An invalid official backup must prevent restoration")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.replacement)
        try fixture.official.write(to: target)
        do {
            try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
            XCTFail("An existing invalid backup must be preserved and reported")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        XCTAssertEqual(try Data(contentsOf: fixture.policy.backupURL), badBackup)

        try FileManager.default.removeItem(at: target)
        let missing = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
        XCTAssertFalse(missing)
        do {
            try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
            XCTFail("The helper must not repair an absent installed file")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testLaunchDLLRestorationSurvivesRemovedSourceAndPreservesUnknownFiles() async throws {
        let fixture = try makeLaunchDLLFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let target = fixture.gameRoot.appendingPathComponent("mhypbase.dll")
        try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
        try FileManager.default.removeItem(at: fixture.policy.replacementURL)
        let restored = try await fixture.policy.restoreOfficial(root: fixture.gameRoot)
        XCTAssertTrue(restored)
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        let repeated = try await fixture.policy.restoreOfficial(root: fixture.gameRoot)
        XCTAssertFalse(repeated)

        let unknown = Data("independently changed game library".utf8)
        try unknown.write(to: target)
        do {
            _ = try await fixture.policy.restoreOfficial(root: fixture.gameRoot)
            XCTFail("Exit restoration must preserve a library changed by another writer")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), unknown)
        XCTAssertEqual(try Data(contentsOf: fixture.policy.backupURL), fixture.official)

        try fixture.replacement.write(to: target)
        try Data(repeating: 0, count: fixture.official.count).write(to: fixture.policy.backupURL)
        do {
            _ = try await fixture.policy.restoreOfficial(root: fixture.gameRoot)
            XCTFail("An invalid official backup must fail without destroying the installed replacement")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.replacement)
    }

    func testLaunchDLLReplacementRejectsSymlinkedLibraries() async throws {
        let fixture = try makeLaunchDLLFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let target = fixture.gameRoot.appendingPathComponent("mhypbase.dll")
        let other = fixture.directory.appendingPathComponent("other.dll")
        try fixture.replacement.write(to: other)
        try FileManager.default.removeItem(at: fixture.policy.replacementURL)
        try FileManager.default.createSymbolicLink(at: fixture.policy.replacementURL, withDestinationURL: other)
        do {
            try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
            XCTFail("A symlinked replacement must fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        try FileManager.default.removeItem(at: fixture.policy.replacementURL)
        try fixture.replacement.write(to: fixture.policy.replacementURL)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: other)
        do {
            _ = try await fixture.policy.prepareForVerification(root: fixture.gameRoot)
            XCTFail("A symlinked installed DLL must fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: other), fixture.replacement)
        try FileManager.default.removeItem(at: target)
        try fixture.official.write(to: target)
        try fixture.official.write(to: other)
        try FileManager.default.createDirectory(at: fixture.policy.backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fixture.policy.backupURL, withDestinationURL: other)
        do {
            try await fixture.policy.applyAfterVerification(root: fixture.gameRoot)
            XCTFail("A symlinked official backup must fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: target), fixture.official)
        XCTAssertEqual(try Data(contentsOf: other), fixture.official)
    }

    func testPreLaunchValidatorStaleWritebackFailureBlocksValidation() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("exe".utf8).write(to: directory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=1.2.3\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))

        let counters = LockedBookmarkCounters()
        let resolver = BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) },
            refresh: { _, _ in counters.incrementRefresh(); return Data([2]) },
            startAccessing: { _ in counters.incrementStart(); return true },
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
                resolutionState: .stale
            ),
            state: .installed,
            version: "1.2.3",
            lastLaunchDate: nil,
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: logger
        )
        await registry.initialize()
        await store.injectWriteFailure("stale bookmark 写回失败")

        let process = ProcessManager()
        let wineManager = WineVersionManager(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            persistenceStore: store,
            wineVersionDownloader: WineVersionDownloader(
                networkProvider: NetworkDownloadProvider(),
                fileSystemRepository: fileSystem,
                processManager: process,
                logWriter: logger
            ),
            logWriter: logger
        )
        let validator = PreLaunchValidator(
            fileSystemRepository: fileSystem,
            systemDetector: SystemEnvironmentDetector(),
            wineRuntimeProvider: WineRuntimeProvider(
                processManager: process,
                fileSystemRepository: fileSystem
            ),
            wineVersionManager: wineManager,
            gameRegistry: registry
        )

        let result = await validator.validate(game: game)
        guard case .failed(let errors) = result else {
            return XCTFail("Expected stale bookmark writeback failure")
        }
        XCTAssertTrue(errors.contains { $0.localizedDescription.contains("stale bookmark 写回失败") })
        let counts = counters.snapshot()
        XCTAssertEqual(counts.0, counts.1)
        XCTAssertEqual(counts.2, 1)
        let persisted = try await store.readAppData()
        XCTAssertEqual(persisted.games.first?.location?.bookmarkData, Data([1]))
        XCTAssertEqual(persisted.games.first?.state, .installed)
    }

    func testLaunchOrchestratorRefreshesStaleBookmarkAndCommitsExitState() async throws {
        try await exerciseLaunchExit(cancelAndRelaunch: false)
    }

    func testCancellationWaitsForExitCommitAndAllowsConsecutiveRelaunch() async throws {
        try await exerciseLaunchExit(cancelAndRelaunch: true)
    }

    private func exerciseLaunchExit(cancelAndRelaunch: Bool) async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("YuanShen.exe")
        try Data(
            "printf '%s' \"$0\" > \"$WINEPREFIX/launch-arg\"\nsleep \(cancelAndRelaunch ? "30" : "0.2")\nexit 0\n".utf8
        ).write(to: executable)
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))

        let counters = LockedBookmarkCounters()
        let resolver = BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) },
            refresh: { _, _ in counters.incrementRefresh(); return Data([2]) },
            startAccessing: { _ in counters.incrementStart(); return true },
            stopAccessing: { _ in counters.incrementStop() }
        )
        let supportDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let fileSystem = GameFileSystemRepository(
            appSupportDirectory: supportDirectory,
            bookmarkResolver: resolver
        )
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()

        let pair = try makeFixedWineRuntimePair(appSupport: supportDirectory)
        let wine = WineRuntimeProvider(
            processManager: process,
            fileSystemRepository: fileSystem
        )

        let hash = try await fileSystem.calculateSHA256(of: executable.path)
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: GameType.genshinImpact,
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
        try await store.writeAppData(AppData(
            games: [game],
            managedWineRuntime: pair.runtime,
            sharedWinePrefix: pair.prefix
        ))
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: logger
        )
        await registry.initialize()

        let wineManager = WineVersionManager(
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
            wineRuntimeProvider: wine
        )
        await wineManager.initialize()
        let verifier = FileIntegrityVerifier(
            fileSystemRepository: fileSystem,
            manifests: [.genshinImpact: .init(
                gameID: GameType.genshinImpact.rawValue,
                version: "1.2.3",
                files: ["YuanShen.exe": hash]
            )],
            gameRegistry: registry
        )
        let validator = PreLaunchValidator(
            fileSystemRepository: fileSystem,
            systemDetector: SystemEnvironmentDetector { _ in
                (free: UInt64.max, total: UInt64.max)
            },
            wineRuntimeProvider: wine,
            wineVersionManager: wineManager,
            integrityVerifier: verifier,
            gameRegistry: registry
        )
        let launch = LaunchOrchestrator(
            preLaunchValidator: validator,
            wineRuntimeProvider: wine,
            wineVersionManager: wineManager,
            processManager: process,
            performanceOptionManager: PerformanceOptionManager(
                persistenceStore: store,
                logWriter: logger
            ),
            gameRegistry: registry,
            fileSystemRepository: fileSystem,
            logWriter: logger
        )

        let result = await launch.launch(game: game)
        guard case .success = result else {
            return XCTFail("Expected Wine binary launch, got \(result)")
        }
        let environmentSnapshot = try await wine.gameEnvironmentSnapshot(gameID: game.id)
        let privatePrefix = try XCTUnwrap(environmentSnapshot).prefix.url
        if cancelAndRelaunch {
            // The supervising helper is acknowledged before its Wine child
            // executes. Exercise cancellation of a started child here; an
            // immediate cancellation may correctly prevent this marker write.
            let marker = privatePrefix.appendingPathComponent("launch-arg").path
            let childDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < childDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard FileManager.default.fileExists(atPath: marker) else {
                await launch.cancelLaunch()
                return XCTFail("Synthetic Wine child did not reach its readiness marker")
            }
            async let firstStop: Void = launch.cancelLaunch()
            async let duplicateStop: Void = launch.cancelLaunch()
            _ = await (firstStop, duplicateStop)
            let second = await launch.launch(game: game)
            guard case .success = second else { return XCTFail("Relaunch after cancellation failed: \(second)") }
            await launch.cancelLaunch()
            let data = try await store.readAppData()
            XCTAssertFalse(data.recoveryRecords.contains { $0.kind == "processExit" && $0.resolvedAt == nil })
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await registry.getGame(by: game.id)?.state == .installed { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let finalState = await registry.getGame(by: game.id)?.state
        XCTAssertEqual(finalState, GameBusinessState.installed)
        XCTAssertEqual(
            try String(contentsOf: privatePrefix.appendingPathComponent("launch-arg"), encoding: .utf8),
            executable.path
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: pair.prefix.absolutePath).appendingPathComponent("launch-arg").path),
                       "Game children must never execute against the legacy shared seed")
        let persisted = try await store.readAppData()
        XCTAssertEqual(persisted.games.first?.location?.bookmarkData, Data([2]))
        let counts = counters.snapshot()
        XCTAssertEqual(counts.0, counts.1)
        XCTAssertGreaterThanOrEqual(counts.0, 2)
    }

    func testLaunchPreflightFailureRetainsRegisteredStateAndDiagnostic() async throws {
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: nil,
            state: .installed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        let fixture = try await makeScheduler(games: [game])
        let taskID = try await fixture.scheduler.enqueue(
            type: .gameLaunch,
            gameId: game.id
        )
        let task = try await waitForTask(taskID, scheduler: fixture.scheduler)

        XCTAssertEqual(task.state, .failed)
        let updatedGame = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(updatedGame?.state, .installed)
        XCTAssertEqual(task.outcome, LaunchRecoveryKind.directoryAuthorization.rawValue)
        XCTAssertEqual(updatedGame?.lastLaunchRecoveryKind, .directoryAuthorization)
        XCTAssertTrue(
            updatedGame?.lastLaunchFailure?
                .contains(L10n.text("没有有效 security-scoped bookmark")) == true
        )
    }

    func testWineSchedulerReturnsOneReceiptAndRejectsResourceConflict() async throws {
        let network = try makeWineNetwork(metadataDelay: 0.5)
        let fixture = try await makeScheduler(networkProvider: network)
        let first = try await fixture.scheduler.enqueueReceipt(
            type: .wineRuntimeSetup,
            gameId: nil,
            context: ["runtimeIdentity": WineVersionManager.fixedRuntimeTag]
        )
        let duplicate = try await fixture.scheduler.enqueueReceipt(
            type: .wineRuntimeSetup,
            gameId: nil,
            context: ["runtimeIdentity": WineVersionManager.fixedRuntimeTag]
        )

        XCTAssertEqual(first.taskID, duplicate.taskID)
        XCTAssertEqual(first.resourceKeys, ["sharedWinePrefix", "wineRuntime"])
        XCTAssertEqual(first.persistence, .committed)

        do {
            _ = try await fixture.scheduler.enqueueReceipt(
                type: .wineRuntimeSetup,
                gameId: nil,
                context: ["runtimeIdentity": "wine-devel-9.0"]
            )
            XCTFail("Expected fixed runtime validation failure")
        } catch let error as TaskScheduler.SchedulerError {
            guard case .invalidRequest = error else {
                return XCTFail("Unexpected scheduler error: \(error)")
            }
        }

        try await fixture.scheduler.cancel(taskId: first.taskID)
        let cancelled = try await waitForTask(first.taskID, scheduler: fixture.scheduler)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.outcome, "cancelledBeforeStart")
    }

    func testWineDownloadCancellationCancelsURLSessionAndCleansStaging() async throws {
        let archive = try makeWineArchive(fillerBytes: 1_000)
        let network = try makeWineNetwork(archive: archive, metadataDelay: 2, chunkDelay: 0.05)
        let fixture = try await makeScheduler(networkProvider: network)
        let receipt = try await fixture.scheduler.enqueueReceipt(
            type: .wineRuntimeSetup,
            gameId: nil,
            context: ["runtimeIdentity": WineVersionManager.fixedRuntimeTag]
        )

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let task = try? await fixture.scheduler.taskSnapshot(id: receipt.taskID),
               task.state == .running,
               ["正在获取 Wine 版本信息", "正在下载 Wine", "正在解压 Wine"].contains(task.phaseDescription) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        try await fixture.scheduler.cancel(taskId: receipt.taskID)
        let result = try await waitForTask(receipt.taskID, scheduler: fixture.scheduler)
        XCTAssertEqual(result.state, .cancelled, result.error ?? result.recovery ?? "no detail")
        XCTAssertEqual(result.outcome, "cleanupVerified", result.error ?? result.recovery ?? "no detail")

        let exportedLogs = try await fixture.logger.exportLogs()
        XCTAssertTrue(exportedLogs.contains("\"eventName\":\"wine.asset.cancel\""))
        XCTAssertTrue(exportedLogs.contains("\"wineTag\":\"\(WineVersionManager.fixedRuntimeTag)\""))
        XCTAssertTrue(exportedLogs.contains("\"taskID\":\"\(receipt.taskID.id)\""))

        let versionsDirectory = await fixture.wineManager.wineVersionsDirectory()
        let stagingDirectory = versionsDirectory.appendingPathComponent(".staging")
        let remainingStaging = (try? FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path)) ?? []
        XCTAssertTrue(remainingStaging.isEmpty, "remaining staging entries: \(remainingStaging)")
    }

    // The fixed Wine runtime now installs from a pinned signed disk image.
    // Extraction cannot be synthesized in a unit test, so download/extraction
    // progress plumbing is covered by the transport tests and the opt-in
    // MIPLAY_TEST_WINEFORGE_DMG integration check.

    /// The commit boundary normalizes an executable bit stripped by extraction;
    /// the pinned DMG itself is covered by the opt-in integration test.
    func testWineRuntimeCommitNormalizesBinaryPermissions() async throws {
        let fixture = try await makeScheduler()
        let repository = await fixture.registry.fileSystemRepository
        let support = await repository.appSupportDirectory()
        let pair = try makeFixedWineRuntimePair(appSupport: support)
        let binaryURL = URL(fileURLWithPath: pair.runtime.binaryPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: binaryURL.path)

        try await fixture.wineManager.markVersionInstalled(tagName: WineVersionManager.fixedRuntimeTag)

        let mode = try FileManager.default.attributesOfItem(atPath: binaryURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode.map { $0.intValue & 0o111 }, 0o111)
        let record = try await fixture.persistence.readAppData().managedWineRuntime
        XCTAssertEqual(record?.identity, WineVersionManager.fixedRuntimeTag)
        XCTAssertEqual(record?.binaryPath, binaryURL.path)
    }

    func testWineInterruptedTaskBecomesRecoveryRequiredWithoutAutomaticRetry() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let record = PersistedTaskRecord(
            id: "wine-interrupted",
            type: ScheduledTaskType.wineRuntimeSetup.rawValue,
            gameID: nil,
            status: ScheduledTaskState.running.rawValue,
            phase: "正在下载 Wine",
            progress: 0.4,
            outcome: nil,
            error: nil,
            recovery: nil,
            createdAt: Date(),
            context: ["runtimeIdentity": WineVersionManager.fixedRuntimeTag, "stagingPath": "/tmp/does-not-retry"],
            resourceKeys: ["sharedWinePrefix", "wineRuntime"]
        )
        try await store.writeAppData(AppData(taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)

        await fixture.scheduler.initialize()
        let repaired = try await fixture.scheduler.taskSnapshot(id: ScheduledTaskID("wine-interrupted"))
        let data = try await store.readAppData()

        XCTAssertEqual(repaired.state, .failed)
        XCTAssertFalse(repaired.recovery?.isEmpty ?? true)
        XCTAssertTrue(data.recoveryRecords.contains {
            $0.kind == "wineRuntimeSetup" && $0.target == WineVersionManager.fixedRuntimeTag && $0.resolvedAt == nil
        })
        XCTAssertEqual(data.taskHistory.first?.status, ScheduledTaskState.failed.rawValue)
    }

    /// A failed runtime-record write must not commit the install, and a retry
    /// after the failure clears must succeed.
    func testWineInstallDoesNotCompleteWhenPersistenceFailsAndCanRetry() async throws {
        let fixture = try await makeScheduler()
        let repository = await fixture.registry.fileSystemRepository
        let support = await repository.appSupportDirectory()
        _ = try makeFixedWineRuntimePair(appSupport: support)

        await fixture.persistence.injectWriteFailure("安装记录写入失败")
        do {
            try await fixture.wineManager.markVersionInstalled(tagName: WineVersionManager.fixedRuntimeTag)
            XCTFail("A failed persistence write must not complete the install")
        } catch { }
        let failedData = try await fixture.persistence.readAppData()
        XCTAssertNil(failedData.managedWineRuntime)

        await fixture.persistence.clearWriteFailure()
        try await fixture.wineManager.markVersionInstalled(tagName: WineVersionManager.fixedRuntimeTag)
        let completedData = try await fixture.persistence.readAppData()
        XCTAssertEqual(completedData.managedWineRuntime?.identity, WineVersionManager.fixedRuntimeTag)
    }

    func testScheduledTaskCancellationPoliciesMatchSideEffectBoundaries() {
        XCTAssertEqual(
            ScheduledTask(type: .versionCheck, gameId: "g").cancellationPolicy,
            .beforeSideEffect
        )
        XCTAssertEqual(
            ScheduledTask(type: .solutionApply, gameId: "g").cancellationPolicy,
            .cleanupAfterSideEffect
        )
        XCTAssertEqual(
            ScheduledTask(type: .solutionRevert, gameId: "g").cancellationPolicy,
            .notCancellable
        )
    }

    func testBackgroundMediaLoadRunsThroughScheduler() async throws {
        let fixture = try await makeScheduler()
        let gameID = GameType.genshinImpact.rawValue
        let imageURL = try makeTemporaryDirectory().appendingPathComponent("background.png")
        try Data("background fixture".utf8).write(to: imageURL)

        await fixture.backgroundMediaService.setBackgroundMode(
            for: gameID,
            mode: .custom,
            customPath: imageURL.path
        )
        let taskID = try await fixture.scheduler.enqueue(
            type: .backgroundMediaLoad,
            gameId: gameID
        )
        let task = try await waitForTask(taskID, scheduler: fixture.scheduler)

        XCTAssertEqual(task.state, .completed)
        XCTAssertEqual(task.outcome, "mediaReady")
        if case .ready(let path, let isVideo) = fixture.backgroundMediaService.getMediaState(for: gameID) {
            XCTAssertEqual(path, imageURL.path)
            XCTAssertFalse(isVideo)
        } else {
            XCTFail("Expected custom background media to be ready")
        }
    }

    func testTaskSchedulerRejectsUnsupportedAndMalformedRequests() async throws {
        let fixture = try await makeScheduler()

        do {
            _ = try await fixture.scheduler.enqueue(
                type: .wineRuntimeSetup,
                gameId: "g",
                context: ["runtimeIdentity": WineVersionManager.fixedRuntimeTag]
            )
            XCTFail("Expected malformed Wine setup request")
        } catch let error as TaskScheduler.SchedulerError {
            guard case .invalidRequest = error else {
                return XCTFail("Unexpected scheduler error: \(error)")
            }
        }

        do {
            _ = try await fixture.scheduler.enqueue(type: .versionCheck, gameId: nil)
            XCTFail("Expected missing game ID")
        } catch let error as TaskScheduler.SchedulerError {
            guard case .invalidRequest = error else {
                return XCTFail("Unexpected scheduler error: \(error)")
            }
        }

        do {
            _ = try await fixture.scheduler.enqueue(type: .solutionApply, gameId: "g")
            XCTFail("Expected missing solution ID")
        } catch let error as TaskScheduler.SchedulerError {
            guard case .invalidRequest = error else {
                return XCTFail("Unexpected scheduler error: \(error)")
            }
        }
    }

    func testRepairUsesConcreteCurrentEvidenceAndRequiresMatchingWriteAuthorization() async throws {
        let root = try makeTemporaryDirectory()
        let other = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: other) }
        let id = GameType.zenlessZoneZero.rawValue
        let bookmark = Data([1])
        let location = GameLocation(gameID: id, bookmarkData: bookmark, lastKnownPath: root.path,
                                    scope: .readOnly, resolutionState: .resolvable)
        let game = Game(id: id, type: .zenlessZoneZero, location: location, state: .installed,
                        version: "3.3.0", lastLaunchDate: nil, solutionApplications: [])
        let name = "ZenlessZoneZero.exe"
        let bytes = Data("official file".utf8)
        try bytes.write(to: root.appendingPathComponent(name))
        try Data("[General]\ngame_version=3.3.0\n".utf8).write(to: root.appendingPathComponent("config.ini"))
        let lines = try [name, "bad.blk", "missing.blk"].map { path in
            String(decoding: try JSONEncoder().encode(VersionChecker.PkgVersionEntry(
                remoteName: path, fileSize: Int64(bytes.count), md5: SophonMetadataClient.md5(bytes))), as: UTF8.self)
        }.joined(separator: "\n")
        try Data(lines.utf8).write(to: root.appendingPathComponent("pkg_version"))
        try Data(repeating: 0, count: bytes.count).write(to: root.appendingPathComponent("bad.blk"))
        let resolver = BookmarkResolver(resolve: { data in .init(url: data == bookmark ? root : other, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver)
        do {
            _ = try await fixture.scheduler.enqueue(type: .gameRepair, gameId: id, context: ["paths": "injected.blk"])
            XCTFail("Caller-provided paths must not enable repair before a scan")
        } catch let error as TaskScheduler.SchedulerError {
            guard case .invalidRequest = error else { return XCTFail("Expected an evidence failure") }
        }

        let verify = try await fixture.scheduler.enqueue(type: .integrityVerification, gameId: id)
        let done = try await waitForTask(verify, scheduler: fixture.scheduler)
        XCTAssertEqual(done.state, .completed)
        let scanned = await fixture.registry.getGame(by: id)
        var checked = try XCTUnwrap(scanned)
        let report = try XCTUnwrap(checked.lastIntegrity)
        XCTAssertEqual(report.repairPaths(for: checked), ["bad.blk", "missing.blk"])
        checked.version = "3.4.0"
        XCTAssertTrue(report.repairPaths(for: checked).isEmpty)
        checked.version = game.version
        checked.location?.bookmarkData = Data([2])
        XCTAssertTrue(report.repairPaths(for: checked).isEmpty)

        for context in [[:], ["repairWriteBookmark": Data([2]).base64EncodedString()]] {
            let repair = try await fixture.scheduler.enqueue(type: .gameRepair, gameId: id, context: context)
            let terminal = try await waitForTask(repair, scheduler: fixture.scheduler)
            XCTAssertEqual(terminal.state, .failed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("missing.blk").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [])
    }

    func testReadOnlyEvidenceTasksDoNotBlockMediaOrLaunchResources() async throws {
        let fixture = try await makeScheduler(games: [])
        let scheduler = fixture.scheduler

        let versionCheck = ScheduledTask(type: .versionCheck, gameId: "g")
        let integrity = ScheduledTask(type: .integrityVerification, gameId: "g")
        let mediaLoad = ScheduledTask(type: .backgroundMediaLoad, gameId: "g")
        let launch = ScheduledTask(type: .gameLaunch, gameId: "g")

        let checkKeys = await scheduler.resourceKeys(for: versionCheck)
        let integrityKeys = await scheduler.resourceKeys(for: integrity)
        let mediaKeys = await scheduler.resourceKeys(for: mediaLoad)
        let launchKeys = await scheduler.resourceKeys(for: launch)

        // A running version/integrity check must not block the game's media
        // load or launch; those waits used to leave installed games without a
        // background for the duration of a multi-minute pkg_version scan.
        XCTAssertTrue(checkKeys.contains("game:g:evidence"))
        XCTAssertTrue(checkKeys.isDisjoint(with: mediaKeys))
        XCTAssertTrue(checkKeys.isDisjoint(with: launchKeys))
        XCTAssertTrue(mediaKeys.isDisjoint(with: integrityKeys))
        // 同一游戏的重复媒体加载按 per-game 键去重；不同游戏之间互不阻塞，
        // 三款游戏的下载与转码因此可以并行、相互重叠。
        XCTAssertTrue(mediaKeys.contains("game:g:media"))
        XCTAssertFalse(mediaKeys.contains("backgroundMedia"))
        let otherMediaLoad = ScheduledTask(type: .backgroundMediaLoad, gameId: "h")
        let otherMediaKeys = await scheduler.resourceKeys(for: otherMediaLoad)
        XCTAssertTrue(mediaKeys.isDisjoint(with: otherMediaKeys))
        XCTAssertFalse(mediaKeys.contains("game:g:lifecycle"))
        XCTAssertTrue(launchKeys.contains("game:g:lifecycle"))
        let repair = ScheduledTask(type: .gameRepair, gameId: "g")
        let repairKeys = await scheduler.resourceKeys(for: repair)
        XCTAssertFalse(repairKeys.isDisjoint(with: launchKeys))
        XCTAssertFalse(repairKeys.isDisjoint(with: integrityKeys))
        XCTAssertTrue(repairKeys.isDisjoint(with: otherMediaKeys))

    }

    func testLaunchCompatibilityEnvironmentStagesAssetsAndRestoresGameFiles() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileManager = FileManager.default

        let gameDirectory = root.appendingPathComponent("Genshin Impact", isDirectory: true)
        let pluginsDirectory = gameDirectory.appendingPathComponent("YuanShen_Data/Plugins", isDirectory: true)
        try fileManager.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        try Data("driver".utf8).write(to: gameDirectory.appendingPathComponent("HoYoKProtect.sys"))
        let vulkanURL = pluginsDirectory.appendingPathComponent("vulkan-1.dll")
        try Data("bundled-vulkan".utf8).write(to: vulkanURL)
        let personalBackup = vulkanURL.appendingPathExtension("bak")
        try Data("unrelated backup".utf8).write(to: personalBackup)

        let prefix = root.appendingPathComponent("prefix", isDirectory: true)
        let system32 = prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
        let syswow64 = prefix.appendingPathComponent("drive_c/windows/syswow64", isDirectory: true)
        try fileManager.createDirectory(at: system32, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: syswow64, withIntermediateDirectories: true)

        let runtimeRoot = root.appendingPathComponent("runtime", isDirectory: true)
        let windowsLib = runtimeRoot.appendingPathComponent("lib/wine/x86_64-windows", isDirectory: true)
        let unixLib = runtimeRoot.appendingPathComponent("lib/wine/x86_64-unix", isDirectory: true)
        try fileManager.createDirectory(at: windowsLib, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: unixLib, withIntermediateDirectories: true)
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "nvapi64.dll", "nvngx.dll"] {
            try Data("build-\(name)".utf8).write(to: windowsLib.appendingPathComponent(name))
        }
        try Data("build-winemetal.so".utf8).write(to: unixLib.appendingPathComponent("winemetal.so"))

        let assets = root.appendingPathComponent("assets", isDirectory: true)
        let dxmt = assets.appendingPathComponent("dxmt", isDirectory: true)
        let protonextras = assets.appendingPathComponent("protonextras", isDirectory: true)
        try fileManager.createDirectory(at: dxmt, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: protonextras, withIntermediateDirectories: true)
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"] {
            try Data("dxmt-\(name)".utf8).write(to: dxmt.appendingPathComponent(name))
        }
        try Data("dxmt-winemetal.so".utf8).write(to: dxmt.appendingPathComponent("winemetal.so"))
        for name in ["steam64.exe", "steam32.exe", "lsteamclient64.dll", "lsteamclient32.dll"] {
            try Data("protonextras-\(name)".utf8).write(to: protonextras.appendingPathComponent(name))
        }

        let staging = LaunchCompatibilityEnvironment.stage(
            gameType: .genshinImpact,
            gameDirectory: gameDirectory,
            prefixURL: prefix,
            runtimeRootURL: runtimeRoot,
            assetRootURL: assets,
            fileManager: fileManager
        )

        XCTAssertTrue(staging.missingAssetNames.isEmpty)
        XCTAssertEqual(staging.stagedGameFiles.count, 1)
        XCTAssertEqual(
            try String(contentsOfFile: system32.appendingPathComponent("HoYoKProtect.sys").path, encoding: .utf8),
            "driver"
        )
        XCTAssertEqual(
            try String(contentsOfFile: windowsLib.appendingPathComponent("d3d11.dll").path, encoding: .utf8),
            "dxmt-d3d11.dll"
        )
        XCTAssertEqual(
            try String(contentsOfFile: windowsLib.appendingPathComponent("d3d11.dll.bak").path, encoding: .utf8),
            "build-d3d11.dll"
        )
        XCTAssertEqual(
            try String(contentsOfFile: system32.appendingPathComponent("d3d11.dll").path, encoding: .utf8),
            "build-d3d11.dll"
        )
        XCTAssertEqual(
            try String(contentsOfFile: system32.appendingPathComponent("winemetal.dll").path, encoding: .utf8),
            "dxmt-winemetal.dll"
        )
        XCTAssertEqual(
            try String(contentsOfFile: unixLib.appendingPathComponent("winemetal.so").path, encoding: .utf8),
            "dxmt-winemetal.so"
        )
        XCTAssertEqual(
            try String(contentsOfFile: system32.appendingPathComponent("steam.exe").path, encoding: .utf8),
            "protonextras-steam64.exe"
        )
        XCTAssertFalse(fileManager.fileExists(atPath: vulkanURL.path))
        XCTAssertTrue(fileManager.fileExists(atPath: vulkanURL.path + ".miplay-launch-bak"))

        let invocation = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .genshinImpact,
            executablePath: "/games/YuanShen.exe",
            prefixURL: prefix,
            fileManager: fileManager
        )
        // 国服 7.2.0 实测：HoYoKProtect 经 Steam 存根仍会加载内核驱动，云端参数
        // 经存根转发后不再走驱动加载（WineForge 11.22 无 WDFLDR 错误）。
        XCTAssertEqual(invocation.program, "C:\\windows\\system32\\steam.exe")
        XCTAssertEqual(invocation.arguments, [
            "Z:\\games\\YuanShen.exe",
            "-platform_type", "CLOUD_THIRD_PARTY_PC", "-is_cloud", "1",
        ])
        XCTAssertEqual(
            LaunchCompatibilityEnvironment.additionalEnvironment(for: .genshinImpact)["WINEESYNC"],
            "1"
        )

        LaunchCompatibilityEnvironment.restore(staging.stagedGameFiles, fileManager: fileManager)
        XCTAssertEqual(
            try String(contentsOfFile: vulkanURL.path, encoding: .utf8),
            "bundled-vulkan"
        )
        XCTAssertFalse(fileManager.fileExists(atPath: vulkanURL.path + ".miplay-launch-bak"))
        XCTAssertEqual(try String(contentsOf: personalBackup, encoding: .utf8), "unrelated backup")
    }

    func testLaunchAppBundleStagesNamedApplicationForManagedRuntime() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileManager = FileManager.default

        let assetRoot = root.appendingPathComponent("RuntimeAssets", isDirectory: true)
        let launcherResource = root.appendingPathComponent("GameLauncher")
        try Data("launcher fixture".utf8).write(to: launcherResource)

        let bundle = GameAppRegistration.prepareAppBundle(
            gameType: .genshinImpact,
            assetRootURL: assetRoot,
            launcherResourceURL: launcherResource
        )
        let staged = try XCTUnwrap(bundle)
        XCTAssertTrue(fileManager.fileExists(atPath: staged.bundleURL.path))

        let executable = staged.bundleURL.appendingPathComponent("Contents/MacOS/GenshinImpact")
        XCTAssertTrue(fileManager.fileExists(atPath: executable.path))
        XCTAssertTrue(fileManager.isExecutableFile(atPath: executable.path))

        let plistURL = staged.bundleURL.appendingPathComponent("Contents/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        XCTAssertEqual(plist?["CFBundleName"] as? String, GameType.genshinImpact.displayName)
        XCTAssertEqual(plist?["CFBundleExecutable"] as? String, "GenshinImpact")
        XCTAssertEqual(plist?["CFBundleIdentifier"] as? String, "dev.miplay.game.GenshinImpact")

        XCTAssertTrue(staged.logURL.path.hasPrefix(staged.bundleURL.path))
        XCTAssertTrue(staged.statusURL.path.hasPrefix(staged.bundleURL.path))
    }

    func testLaunchCompatibilityEnvironmentReportsMissingAssetsAndDirectInvocation() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileManager = FileManager.default

        let gameDirectory = root.appendingPathComponent("ZenlessZoneZero Game", isDirectory: true)
        let pluginsDirectory = gameDirectory.appendingPathComponent("ZenlessZoneZero_Data/Plugins/x86_64", isDirectory: true)
        try fileManager.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        try Data("driver".utf8).write(to: gameDirectory.appendingPathComponent("HoYoKProtect.sys"))
        let vulkanURL = pluginsDirectory.appendingPathComponent("vulkan-1.dll")
        try Data("bundled-vulkan".utf8).write(to: vulkanURL)

        let prefix = root.appendingPathComponent("prefix", isDirectory: true)
        try fileManager.createDirectory(
            at: prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true),
            withIntermediateDirectories: true
        )
        let runtimeRoot = root.appendingPathComponent("runtime", isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)

        let staging = LaunchCompatibilityEnvironment.stage(
            gameType: .zenlessZoneZero,
            gameDirectory: gameDirectory,
            prefixURL: prefix,
            runtimeRootURL: runtimeRoot,
            assetRootURL: assets,
            fileManager: fileManager
        )

        XCTAssertEqual(staging.missingAssetNames.count, 9)
        XCTAssertEqual(LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: .zenlessZoneZero, staging: staging).count, 4)
        // ZZZ no longer stages its bundled Vulkan loader; that path is
        // recovery-only for interrupted older sessions.
        XCTAssertEqual(staging.stagedGameFiles.count, 0)
        XCTAssertTrue(fileManager.fileExists(atPath: vulkanURL.path))

        let invocation = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .zenlessZoneZero,
            executablePath: "/games/ZenlessZoneZero.exe",
            prefixURL: prefix,
            fileManager: fileManager
        )
        XCTAssertEqual(invocation.program, "/games/ZenlessZoneZero.exe")
        XCTAssertTrue(invocation.arguments.isEmpty)
        XCTAssertEqual(
            LaunchCompatibilityEnvironment.additionalEnvironment(for: .zenlessZoneZero)["WINEMSYNC"],
            "1"
        )

        LaunchCompatibilityEnvironment.restore(staging.stagedGameFiles, fileManager: fileManager)
        XCTAssertTrue(fileManager.fileExists(atPath: vulkanURL.path))
    }

}

// Opt-in real-game acceptance. Never runs as part of ordinary unit tests.
@MainActor extension MiPlayCoreTests {
    func testZZZFreshRuntimeAcceptance() async throws {
        guard let requestedRoot = ProcessInfo.processInfo.environment["MIPLAY_ZZZ_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_ZZZ_ACCEPTANCE_ROOT for explicit real-game testing")
        }
        let root = URL(fileURLWithPath: requestedRoot, isDirectory: true)
        let support = root.appendingPathComponent("FreshSupport", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.path), "Must start with an empty runtime/prefix")
        let fs = GameFileSystemRepository(appSupportDirectory: support)
        let logs = LogWriter(fileSystemRepository: fs)
        let store = PersistenceStore(baseURL: support, logWriter: logs)
        let process = ProcessManager(logWriter: logs)
        let network = NetworkDownloadProvider()
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: fs, logWriter: logs, persistenceStore: store)
        let downloader = WineVersionDownloader(networkProvider: network, fileSystemRepository: fs, processManager: process, logWriter: logs)
        let manager = WineVersionManager(networkProvider: network, fileSystemRepository: fs, persistenceStore: store, wineVersionDownloader: downloader, logWriter: logs, wineRuntimeProvider: provider)
        await manager.initialize()
        var complete = false
        let transferredArchive = root.appendingPathComponent("Downloads/wine.tar.xz")
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("Downloads/transfer-complete.json").path) {
            // An explicitly recorded external transfer can bypass TLS failures;
            // extraction/tree validation and prefix preparation still use production code.
            let stagingRoot = support.appendingPathComponent("WineVersions/.staging")
            let staging = try WineVersionDownloader.ManagedStaging(rootURL: stagingRoot, directoryURL: stagingRoot.appendingPathComponent("fresh"))
            try FileManager.default.createDirectory(at: staging.directoryURL, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: transferredArchive, to: staging.archiveURL)
            _ = try await downloader.extractArchive(archive: staging.archiveURL, staging: staging, wineTag: WineVersionManager.fixedRuntimeTag)
            if FileManager.default.fileExists(atPath: staging.archiveURL.path) {
                try FileManager.default.removeItem(at: staging.archiveURL)
            }
            let final = support.appendingPathComponent("WineVersions/\(WineVersionManager.fixedRuntimeTag)")
            try FileManager.default.moveItem(at: staging.directoryURL, to: final)
            complete = try await manager.setupExistingManagedRuntimeIfPresent()
            print("ZZZ_ACCEPTANCE external fresh transfer + production extraction/validation/setup")
        } else {
            let versions = try await manager.fetchAvailableVersions()
            let version = try XCTUnwrap(versions.first)
            print("ZZZ_ACCEPTANCE downloading \(version.assetName)")
            for await phase in await manager.downloadAndInstall(version: version) {
                switch phase {
                case .completed: complete = true
                case .failed(let reason), .recoveryRequired(let reason): XCTFail(reason); return
                case .failedWithFailure(let error): XCTFail(error.localizedDescription); return
                default: break
                }
            }
        }
        XCTAssertTrue(complete)
        guard complete, let runtime = await manager.validatedRuntime() else { return }
        if ProcessInfo.processInfo.environment["MIPLAY_ZZZ_DIAGNOSTICS"] == "1" {
            try await runIsolatedZZZDiagnostics(root: root, runtime: runtime, manager: manager, provider: provider, process: process)
            return
        }
        let game = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/CrossOver/Bottles/Mihoyo/drive_c/Program Files/miHoYo Launcher/games/ZenlessZoneZero Game", isDirectory: true)
        let executable = try XCTUnwrap(GameType.zenlessZoneZero.firstExistingExecutable(at: game.path))
        let launcher = ApplicationLauncher()
        let bundle = try XCTUnwrap(GameAppRegistration.prepareAppBundle(gameType: .zenlessZoneZero, assetRootURL: support.appendingPathComponent("RuntimeAssets")))
        for iteration in 1...5 {
            let lease = try await manager.acquireSharedPrefixLease()
            let prefix = try await provider.prepareSharedPrefix(runtime: runtime, lease: lease)
            let staging = LaunchCompatibilityEnvironment.stage(gameType: .zenlessZoneZero, gameDirectory: game, prefixURL: prefix.url, runtimeRootURL: runtime.rootURL)
            try await GameLaunchPreparation.fixWebview(gameType: .zenlessZoneZero, wineBinary: runtime.binaryURL.path, prefix: prefix.url.path, processManager: process)
            let invocation = LaunchCompatibilityEnvironment.launchInvocation(gameType: .zenlessZoneZero, executablePath: executable, prefixURL: prefix.url)
            var overrides = LaunchCompatibilityEnvironment.additionalEnvironment(for: .zenlessZoneZero)
            overrides.merge(["WINEPREFIX": prefix.url.path, "WINEDLLOVERRIDES": "winemenubuilder.exe=d", "MTL_HUD_ENABLED": "1", "DXMT_ENABLE_NVEXT": "0", "MIPLAY_LAUNCH_LOG": bundle.logURL.path, "MIPLAY_LAUNCH_STATUS": bundle.statusURL.path, "MIPLAY_LAUNCH_CWD": game.path]) { _, new in new }
            let start = ContinuousClock.now
            overrides["MIPLAY_WAIT_WINESERVER"] = runtime.rootURL.appendingPathComponent("bin/wineserver").path
            let pid = try await launcher.launch(bundleURL: bundle.bundleURL, arguments: [runtime.binaryURL.path, invocation.program] + invocation.arguments, environment: ProcessManager.childEnvironment(overrides: overrides), logURL: bundle.logURL, statusURL: bundle.statusURL)
            print("ZZZ_ACCEPTANCE launch \(iteration) pid=\(pid)")
            var passed = true
            for seconds in [40, 140] {
                while ContinuousClock.now < start.advanced(by: .seconds(seconds)) {
                    try await Task.sleep(for: .seconds(1))
                }
                let alive = launcher.isRunning(pid: pid)
                let image = root.appendingPathComponent("run-\(iteration)-t\(seconds).png")
                // Full desktop evidence is visually checked; a desktop-only shot never counts as game success.
                // A separately authorized terminal observer captures with screencapture:
                // screen-recording permission belongs to the responsible process.
                // Images must still be visually checked before this counts as success.
                let request = root.appendingPathComponent("run-\(iteration)-t\(seconds).request.json")
                let response = root.appendingPathComponent("run-\(iteration)-t\(seconds).capture.json")
                try JSONSerialization.data(withJSONObject: ["iteration": iteration, "seconds": seconds, "pid": Int(pid), "alive": alive, "requestedAt": Date().timeIntervalSince1970]).write(to: request, options: .atomic)
                let captureDeadline = ContinuousClock.now.advanced(by: .seconds(10))
                while alive && !FileManager.default.fileExists(atPath: response.path) && ContinuousClock.now < captureDeadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let captured = FileManager.default.fileExists(atPath: image.path)
                print("ZZZ_ACCEPTANCE screenshot \(iteration) t=\(seconds) alive=\(alive) captured=\(captured)")
                passed = passed && alive && captured
                if !alive { break }
            }
            let evidenceLog = root.appendingPathComponent("run-\(iteration).log")
            if FileManager.default.fileExists(atPath: bundle.logURL.path) {
                try FileManager.default.copyItem(at: bundle.logURL, to: evidenceLog)
            }
            if launcher.isRunning(pid: pid) { try await launcher.terminate(pid: pid, force: false) }
            try await provider.shutdownSharedPrefix(runtime: runtime, lease: lease)
            try await provider.releaseSharedPrefixLease(lease)
            LaunchCompatibilityEnvironment.restore(staging.stagedGameFiles)
            XCTAssertTrue(passed, "Consecutive series failed at launch \(iteration); stop without selecting retries")
            if !passed { return }
        }
    }
}

@MainActor extension MiPlayCoreTests {
    private func runIsolatedZZZDiagnostics(root: URL, runtime: ManagedWineRuntime, manager: WineVersionManager, provider: WineRuntimeProvider, process: ProcessManager) async throws {
        let fm = FileManager.default
        let originals = root.appendingPathComponent("OriginalNV")
        try fm.createDirectory(at: originals, withIntermediateDirectories: true)
        for name in ["nvapi64.dll", "nvngx.dll"] {
            try fm.copyItem(at: runtime.rootURL.appendingPathComponent("lib/wine/x86_64-windows/\(name)"), to: originals.appendingPathComponent(name))
        }
        let game = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/CrossOver/Bottles/Mihoyo/drive_c/Program Files/miHoYo Launcher/games/ZenlessZoneZero Game")
        let executable = try XCTUnwrap(GameType.zenlessZoneZero.firstExistingExecutable(at: game.path))
        let appLauncher = ApplicationLauncher()
        let bundle = try XCTUnwrap(GameAppRegistration.prepareAppBundle(gameType: .zenlessZoneZero, assetRootURL: root.appendingPathComponent("FreshSupport/RuntimeAssets")))
        let baseline = root.appendingPathComponent("BaselinePrefix")
        // NVEXT stays off. Only DLL pair and launch parent vary; each case gets
        // the same cold prefix snapshot. System/game caches remain shared.
        let cases = [("original-nv-launchservices", false, true), ("original-nv-direct-helper", false, false), ("dxmt-nv-launchservices", true, true)]
        for (offset, configuration) in cases.enumerated() {
            let iteration = offset + 1
            let (name, extensionFiles, launchServices) = configuration
            let lease = try await manager.acquireSharedPrefixLease()
            let prefix = try await provider.prepareSharedPrefix(runtime: runtime, lease: lease)
            try await provider.shutdownSharedPrefix(runtime: runtime, lease: lease)
            if fm.fileExists(atPath: baseline.path) {
                try fm.removeItem(at: prefix.url)
                try fm.copyItem(at: baseline, to: prefix.url)
            } else {
                try fm.copyItem(at: prefix.url, to: baseline)
            }
            let staging = LaunchCompatibilityEnvironment.stage(gameType: .zenlessZoneZero, gameDirectory: game, prefixURL: prefix.url, runtimeRootURL: runtime.rootURL, enableVendorExtensions: extensionFiles)
            defer { LaunchCompatibilityEnvironment.restore(staging.stagedGameFiles) }
            if !extensionFiles {
                for dll in ["nvapi64.dll", "nvngx.dll"] {
                    for destination in [runtime.rootURL.appendingPathComponent("lib/wine/x86_64-windows/\(dll)"), prefix.url.appendingPathComponent("drive_c/windows/system32/\(dll)")] {
                        try fm.removeItem(at: destination)
                        try fm.copyItem(at: originals.appendingPathComponent(dll), to: destination)
                    }
                }
            }
            try await GameLaunchPreparation.fixWebview(gameType: .zenlessZoneZero, wineBinary: runtime.binaryURL.path, prefix: prefix.url.path, processManager: process)
            let invocation = LaunchCompatibilityEnvironment.launchInvocation(gameType: .zenlessZoneZero, executablePath: executable, prefixURL: prefix.url)
            let arguments = [runtime.binaryURL.path, invocation.program] + invocation.arguments
            var environment = LaunchCompatibilityEnvironment.additionalEnvironment(for: .zenlessZoneZero)
            environment.merge(["WINEPREFIX": prefix.url.path, "WINEDLLOVERRIDES": "", "WINEDEBUG": "fixme-all,err-unwind,+timestamp", "MTL_HUD_ENABLED": "1", "DXMT_ENABLE_NVEXT": "0", "DXMT_LOG_PATH": root.path, "DXMT_CONFIG_FILE": root.appendingPathComponent("absent-dxmt.conf").path, "MIPLAY_WAIT_WINESERVER": runtime.rootURL.appendingPathComponent("bin/wineserver").path, "MIPLAY_LAUNCH_LOG": bundle.logURL.path, "MIPLAY_LAUNCH_STATUS": bundle.statusURL.path, "MIPLAY_LAUNCH_CWD": game.path]) { _, new in new }
            let fullEnvironment = ProcessManager.childEnvironment(overrides: environment)
            // Exclude secrets from parent environment; record every Wine/DXMT/Metal
            // variable and the exact executable/argument boundary sent to launch.
            let recordedEnvironment = fullEnvironment.filter { key, _ in ["PATH", "HOME", "TMPDIR"].contains(key) || ["WINE", "DXMT", "MTL_", "METAL_", "MIPLAY_", "GST_", "DYLD_"].contains(where: key.hasPrefix) }
            var evidence: [String: Any] = ["case": name, "iteration": iteration, "argv": arguments, "environment": recordedEnvironment, "cwd": game.path, "launchServices": launchServices, "debugger": false]
            let start = ContinuousClock.now
            var managedID: UUID?
            let pid: Int32
            if launchServices {
                pid = try await appLauncher.launch(bundleURL: bundle.bundleURL, arguments: arguments, environment: fullEnvironment, logURL: bundle.logURL, statusURL: bundle.statusURL)
            } else {
                try? fm.removeItem(at: bundle.logURL)
                try? fm.removeItem(at: bundle.statusURL)
                let helper = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
                let id = try await process.launch(executablePath: helper.path, arguments: arguments, environment: fullEnvironment, workingDirectory: game.path)
                managedID = id
                guard case .running(let processPID) = await process.status(processID: id) else { throw LaunchOrchestrator.LaunchError.processLaunchFailed("Diagnostic helper not running") }
                pid = processPID
            }
            evidence["pid"] = Int(pid)
            evidence["startedAt"] = Date().timeIntervalSince1970
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("run-\(iteration)-launch.json"), options: .atomic)
            print("ZZZ_DIAGNOSTIC \(name) pid=\(pid)")
            for seconds in [40, 140] {
                while ContinuousClock.now < start.advanced(by: .seconds(seconds)) { try await Task.sleep(for: .milliseconds(200)) }
                let alive: Bool
                if let id = managedID { alive = await process.isRunning(processID: id) } else { alive = appLauncher.isRunning(pid: pid) }
                try JSONSerialization.data(withJSONObject: ["iteration": iteration, "seconds": seconds, "pid": Int(pid), "alive": alive, "requestedAt": Date().timeIntervalSince1970]).write(to: root.appendingPathComponent("run-\(iteration)-t\(seconds).request.json"), options: .atomic)
                try await Task.sleep(for: .seconds(1))
                print("ZZZ_DIAGNOSTIC \(name) t=\(seconds) alive=\(alive)")
                if !alive { break }
            }
            if fm.fileExists(atPath: bundle.logURL.path) { try fm.copyItem(at: bundle.logURL, to: root.appendingPathComponent("run-\(iteration).log")) }
            if fm.fileExists(atPath: bundle.statusURL.path) { try fm.copyItem(at: bundle.statusURL, to: root.appendingPathComponent("run-\(iteration).status")) }
            if let id = managedID {
                if await process.isRunning(processID: id) { _ = try await process.terminateAndWait(processID: id, force: true, timeout: 5) }
            } else if appLauncher.isRunning(pid: pid) { try await appLauncher.terminate(pid: pid, force: true) }
            try await provider.shutdownSharedPrefix(runtime: runtime, lease: lease)
            try await provider.releaseSharedPrefixLease(lease)
        }
    }
}

@MainActor extension MiPlayCoreTests {
    /// Opt-in real-game driver. Uses the production orchestrator; an external
    /// observer must independently verify game PID, gameplay, window and 180 s.
    /// A test-framework pass alone is never a game acceptance result.
    func testZZZProductionAcceptance() async throws {
        guard let path = ProcessInfo.processInfo.environment["MIPLAY_ZZZ_PRODUCTION_ROOT"] else {
            throw XCTSkip("Explicit real-game acceptance only")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let source = try await PersistenceStore().readAppData()
        var game = try XCTUnwrap(source.games.first { $0.type == .zenlessZoneZero })
        game.state = .installed
        let fs = GameFileSystemRepository(appSupportDirectory: support)
        // Security-scoped bookmarks belong to their creating app identity.
        // This independently built test host creates its own bookmark; it does
        // not rewrite the signed production app's stored authorization.
        let gamePath = try XCTUnwrap(game.location?.lastKnownPath)
        game.location = try fs.makeGameLocation(gameID: game.id, for: URL(fileURLWithPath: gamePath), scope: .readWrite)
        let logs = LogWriter(fileSystemRepository: fs)
        let store = PersistenceStore(baseURL: support, logWriter: logs)
        var data = AppData(games: [game])
        data.gameEnvironmentSettings = source.gameEnvironmentSettings
        data.gameEnvironmentSettings.dlssCompatibility = false
        data.gameEnvironmentSettings.metalHUD = true
        try await store.writeAppData(data)
        let process = ProcessManager(logWriter: logs)
        let network = NetworkDownloadProvider()
        let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fs, logWriter: logs, persistenceStore: store)
        let downloader = WineVersionDownloader(networkProvider: network, fileSystemRepository: fs, processManager: process, logWriter: logs)
        let manager = WineVersionManager(networkProvider: network, fileSystemRepository: fs, persistenceStore: store, wineVersionDownloader: downloader, logWriter: logs, wineRuntimeProvider: wine)
        await manager.initialize()
        let ready = try await manager.setupExistingManagedRuntimeIfPresent()
        guard ready else { XCTFail("Isolated runtime not installed"); return }
        let registry = GameRegistry(persistenceStore: store, fileSystemRepository: fs, stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(), logWriter: logs)
        await registry.initialize()
        let validator = PreLaunchValidator(fileSystemRepository: fs, systemDetector: SystemEnvironmentDetector(), wineRuntimeProvider: wine, wineVersionManager: manager, integrityVerifier: FileIntegrityVerifier(fileSystemRepository: fs))
        let orchestrator = LaunchOrchestrator(preLaunchValidator: validator, wineRuntimeProvider: wine, wineVersionManager: manager, processManager: process, performanceOptionManager: PerformanceOptionManager(persistenceStore: store, logWriter: logs), gameRegistry: registry, fileSystemRepository: fs, logWriter: logs)
        for iteration in 1...5 {
            let directory = root.appendingPathComponent("round-\(iteration)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let result = await orchestrator.launch(game: game)
            guard case .success = result else {
                try String(describing: result).write(to: directory.appendingPathComponent("launch-failure.txt"), atomically: true, encoding: .utf8)
                await orchestrator.cancelLaunch()
                XCTFail("Production launch failed; consecutive series reset")
                return
            }
            do {
                try JSONSerialization.data(withJSONObject: ["iteration": iteration, "launchReturnedAt": Date().timeIntervalSince1970, "acceptanceClockStarted": false]).write(to: directory.appendingPathComponent("observe.json"), options: .atomic)
                let response = directory.appendingPathComponent("observer-result.json")
                // Leave time for visual review and user messages without terminating a healthy game.
                let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
                while !FileManager.default.fileExists(atPath: response.path) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .seconds(1))
                }
                let evidence = try JSONSerialization.jsonObject(with: Data(contentsOf: response)) as? [String: Any]
                await orchestrator.cancelLaunch()
                guard evidence?["passed"] as? Bool == true else {
                    XCTFail("External game acceptance failed or blocked; consecutive series reset")
                    return
                }
            } catch {
                await orchestrator.cancelLaunch()
                throw error
            }
        }
    }
}

extension MiPlayCoreTests {
    func testSharedPrefixLeaseRejectsReentrantAndOtherProviderOwners() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = GameFileSystemRepository(appSupportDirectory: root)
        let first = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: files)
        let second = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: files)
        async let attemptA = try? first.acquireSharedPrefixLease()
        async let attemptB = try? first.acquireSharedPrefixLease()
        let attempts = await [attemptA, attemptB].compactMap { $0 }
        XCTAssertEqual(attempts.count, 1)
        let held = try XCTUnwrap(attempts.first)
        do {
            _ = try await second.acquireSharedPrefixLease()
            XCTFail("Another provider/process must not deploy into the leased shared prefix")
        } catch WineRuntimeProvider.WineError.prefixBusy { }
        try await first.releaseSharedPrefixLease(held)
        let next = try await second.acquireSharedPrefixLease()
        try await second.releaseSharedPrefixLease(next)
    }
}


@MainActor extension MiPlayCoreTests {
    private func isolatedWineFixture() async throws -> (support: URL, source: ManagedWineRuntime, shared: URL, provider: WineRuntimeProvider) {
        let support = try makeTemporaryDirectory()
        let pair = try makeFixedWineRuntimePair(appSupport: support)
        let source = ManagedWineRuntime(tagName: WineVersionManager.fixedRuntimeTag, rootURL: URL(fileURLWithPath: pair.runtime.rootPath))
        let shared = URL(fileURLWithPath: pair.prefix.absolutePath)
        let wine = """
        #!/bin/sh
        case "$1" in
          --version) echo 'wine-isolation-test';;
          wineboot) mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/dosdevices";;
          *) exit 0;;
        esac
        """
        try Data(wine.utf8).write(to: source.binaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.binaryURL.path)
        try Data("language=zh_CN\nvoice=Chinese\n".utf8).write(to: shared.appendingPathComponent("user.reg"))
        let provider = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support))
        return (support, source, shared, provider)
    }

    func testGameWineEnvironmentsCloneWithoutSharedWritableFilesAndPreserveSettings() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let sourceDLL = f.source.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
        let sourceBytes = try Data(contentsOf: sourceDLL)
        let prefixDLL = f.shared.appendingPathComponent("drive_c/windows/system32/d3d11.dll")
        try FileManager.default.createSymbolicLink(atPath: prefixDLL.path, withDestinationPath: sourceDLL.path)
        try FileManager.default.createSymbolicLink(atPath: f.shared.appendingPathComponent("dosdevices/c:").path, withDestinationPath: "../drive_c")
        try FileManager.default.createSymbolicLink(atPath: f.shared.appendingPathComponent("dosdevices/z:").path, withDestinationPath: "/")
        let framework = f.source.rootURL.appendingPathComponent("lib/Fake.framework/Versions/A")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        try Data("framework".utf8).write(to: framework.appendingPathComponent("Fake"))
        try FileManager.default.createSymbolicLink(atPath: framework.deletingLastPathComponent().appendingPathComponent("Current").path, withDestinationPath: "A")
        let user = f.shared.appendingPathComponent("drive_c/users/crossover")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: user.appendingPathComponent("Documents").path, withDestinationPath: "/Users/Shared")
        let originalRegistry = try Data(contentsOf: f.shared.appendingPathComponent("user.reg"))
        async let acquireA = f.provider.acquireGameEnvironment(gameID: "GenshinImpact", runtime: f.source)
        async let acquireB = f.provider.acquireGameEnvironment(gameID: "ZenlessZoneZero", runtime: f.source)
        let (a, b) = try await (acquireA, acquireB)
        XCTAssertNotEqual(a.runtime.rootURL, b.runtime.rootURL)
        XCTAssertLessThanOrEqual(a.runtime.rootURL.deletingLastPathComponent().lastPathComponent.count, 36,
                                 "Keep Unix DLL paths below Wine's legacy MAX_PATH buffers")
        XCTAssertNotEqual(a.prefix.url, b.prefix.url)
        XCTAssertEqual(a.runtime.gameID, "GenshinImpact")
        let aDLL = a.runtime.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
        let bDLL = b.runtime.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
        let sourceInode = try FileManager.default.attributesOfItem(atPath: sourceDLL.path)[.systemFileNumber] as? NSNumber
        let aInode = try FileManager.default.attributesOfItem(atPath: aDLL.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotEqual(sourceInode, aInode, "APFS clones must have independent inodes, never hard links")
        try Data("A renderer".utf8).write(to: aDLL)
        try Data("language=custom\n".utf8).write(to: a.prefix.url.appendingPathComponent("user.reg"))
        XCTAssertEqual(try Data(contentsOf: sourceDLL), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: bDLL), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: f.shared.appendingPathComponent("user.reg")), originalRegistry)
        XCTAssertEqual(try Data(contentsOf: b.prefix.url.appendingPathComponent("user.reg")), originalRegistry)
        XCTAssertEqual(a.prefix.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll").resolvingSymlinksInPath(), aDLL)
        XCTAssertEqual(b.prefix.url.appendingPathComponent("drive_c/windows/system32/d3d11.dll").resolvingSymlinksInPath(), bDLL)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: a.prefix.url.appendingPathComponent("dosdevices/c:").path), "../drive_c")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: a.runtime.rootURL.appendingPathComponent("lib/Fake.framework/Versions/Current").path), "A")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: a.prefix.url.appendingPathComponent("drive_c/users/crossover/Documents").path), "/Users/Shared")
        _ = try await f.provider.load(runtime: a.runtime)
        try await f.provider.releaseGamePrefixLease(a.lease)
        try await f.provider.releaseGamePrefixLease(b.lease)
    }

    func testGameWineLeaseLocksSameGameAcrossProvidersAndAllowsOtherGames() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let second = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: GameFileSystemRepository(appSupportDirectory: f.support))
        let a = try await f.provider.acquireGameEnvironment(gameID: "game-a", runtime: f.source)
        do {
            _ = try await second.acquireGameEnvironment(gameID: "game-a", runtime: f.source)
            XCTFail("The same game must be locked across providers/processes")
        } catch WineRuntimeProvider.WineError.prefixBusy { }
        let b = try await second.acquireGameEnvironment(gameID: "game-b", runtime: f.source)
        try await second.releaseGamePrefixLease(b.lease)
        try await f.provider.releaseGamePrefixLease(a.lease)
        let repeated = try await second.acquireGameEnvironment(gameID: "game-a", runtime: f.source)
        XCTAssertEqual(repeated.runtime.rootURL, a.runtime.rootURL)
        XCTAssertEqual(repeated.prefix.url, a.prefix.url)
        try await second.releaseGamePrefixLease(repeated.lease)
        let existing = try await f.provider.acquireExistingGameEnvironment(gameID: "game-a")
        XCTAssertEqual(existing?.runtime, a.runtime)
        try await f.provider.releaseGamePrefixLease(try XCTUnwrap(existing).lease)
    }

    func testGameWineReusesLegacyGenerationAfterFinderMetadataChanges() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let gameID = "finder-metadata"
        let sourceDLL = f.source.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
        let link = f.source.rootURL.appendingPathComponent("lib/linked-d3d11.dll")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: sourceDLL.path)
        XCTAssertEqual(lchmod(link.path, 0o644), 0)
        let initial = try await f.provider.acquireGameEnvironment(gameID: gameID, runtime: f.source)
        let registry = initial.prefix.url.appendingPathComponent("user.reg")
        let settings = Data("user-selected-language=Chinese\n".utf8)
        try settings.write(to: registry)
        try await f.provider.releaseGamePrefixLease(initial.lease)

        let generation = initial.runtime.rootURL.deletingLastPathComponent()
        let manifestURL = generation.appendingPathComponent("environment.json")
        let roots = try WineGameEnvironmentStorage.roots(support: f.support, gameID: gameID)
        let selectionURL = roots.game.appendingPathComponent("current.json")
        let initialSelection = try Data(contentsOf: selectionURL)
        let oldFingerprint = String(repeating: "0", count: 64)
        var legacyManifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        legacyManifest.removeValue(forKey: "sourceStamp")
        legacyManifest["sourceFingerprint"] = oldFingerprint
        try JSONSerialization.data(withJSONObject: legacyManifest).write(to: manifestURL, options: .atomic)

        func verifyReuse() async throws {
            let reused = try await f.provider.acquireGameEnvironment(gameID: gameID, runtime: f.source)
            XCTAssertEqual(reused.runtime.rootURL, initial.runtime.rootURL)
            XCTAssertEqual(reused.prefix.url, initial.prefix.url)
            try await f.provider.releaseGamePrefixLease(reused.lease)
        }

        let finderMetadata = f.source.rootURL.appendingPathComponent("lib/wine/.DS_Store")
        try Data("Finder view settings".utf8).write(to: finderMetadata)
        try await verifyReuse()
        let upgradedManifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        XCTAssertNotNil(upgradedManifest["sourceStamp"])
        XCTAssertNotEqual(upgradedManifest["sourceFingerprint"] as? String, oldFingerprint)

        try Data("new Finder view settings".utf8).write(to: finderMetadata)
        try await verifyReuse()
        try FileManager.default.removeItem(at: finderMetadata)
        try await verifyReuse()

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: sourceDLL.path)
        try await verifyReuse()
        XCTAssertEqual(try Data(contentsOf: selectionURL), initialSelection)
        XCTAssertEqual(try Data(contentsOf: registry), settings)
    }

    func testGameWineSameTagUpgradeMigratesLatestPrefixAndRetainsPriorGeneration() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let sourceDLL = f.source.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
        let modificationDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: sourceDLL.path)
        let old = try await f.provider.acquireGameEnvironment(gameID: "upgrade", runtime: f.source)
        try Data("user-selected-language=Chinese\n".utf8).write(to: old.prefix.url.appendingPathComponent("user.reg"))
        try await f.provider.releaseGamePrefixLease(old.lease)
        var updatedDLL = try Data(contentsOf: sourceDLL)
        let originalByte = try XCTUnwrap(updatedDLL.first)
        updatedDLL[0] = originalByte ^ 0xff
        try updatedDLL.write(to: sourceDLL)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: sourceDLL.path)
        let updated = try await f.provider.acquireGameEnvironment(gameID: "upgrade", runtime: f.source)
        XCTAssertNotEqual(updated.runtime.rootURL, old.runtime.rootURL)
        XCTAssertEqual(try String(contentsOf: updated.prefix.url.appendingPathComponent("user.reg"), encoding: .utf8), "user-selected-language=Chinese\n")
        XCTAssertEqual(try Data(contentsOf: updated.runtime.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")), updatedDLL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.runtime.rootURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.prefix.url.path))
        XCTAssertEqual(try String(contentsOf: f.shared.appendingPathComponent("user.reg"), encoding: .utf8), "language=zh_CN\nvoice=Chinese\n")
        try await f.provider.releaseGamePrefixLease(updated.lease)
    }

    func testGameWineMigrationRejectsEscapingLinksAndKeepsSelectedGenerationAtomic() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let old = try await f.provider.acquireGameEnvironment(gameID: "safe", runtime: f.source)
        try await f.provider.releaseGamePrefixLease(old.lease)
        let roots = try WineGameEnvironmentStorage.roots(support: f.support, gameID: "safe")
        let pointer = try Data(contentsOf: roots.game.appendingPathComponent("current.json"))
        try FileManager.default.createSymbolicLink(atPath: f.source.rootURL.appendingPathComponent("lib/escape").path, withDestinationPath: "/tmp")
        do {
            _ = try await f.provider.acquireGameEnvironment(gameID: "safe", runtime: f.source)
            XCTFail("Runtime links cannot share writable external files")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("Wine 迁移拒绝共享可写符号链接: %@", "lib/escape")))
        }
        XCTAssertEqual(try Data(contentsOf: roots.game.appendingPathComponent("current.json")), pointer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: roots.game.path).filter { $0.hasPrefix(".staging-") }, [])
        let existing = try await f.provider.acquireExistingGameEnvironment(gameID: "safe")
        XCTAssertEqual(existing?.runtime, old.runtime)
        try await f.provider.releaseGamePrefixLease(try XCTUnwrap(existing).lease)
        try FileManager.default.removeItem(at: f.source.rootURL.appendingPathComponent("lib/escape"))
        try FileManager.default.createSymbolicLink(atPath: f.shared.appendingPathComponent("drive_c/windows/escaped").path, withDestinationPath: "/tmp")
        do {
            _ = try await f.provider.acquireGameEnvironment(gameID: "new-game", runtime: f.source)
            XCTFail("A system directory outside the managed prefix cannot be copied")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("Wine 迁移拒绝共享可写符号链接: %@", "drive_c/windows/escaped")))
        }
        let snapshot = try await f.provider.gameEnvironmentSnapshot(gameID: "new-game")
        XCTAssertNil(snapshot)
    }

    func testGameWineMigrationWaitsForSeedAndNeverKillsTheOldGame() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let server = f.source.rootURL.appendingPathComponent("bin/wineserver")
        let log = f.support.appendingPathComponent("server-calls")
        let script = "#!/bin/sh\necho \"$1\" >> \(shellQuote(log.path))\ncase \"$1\" in -w) exec /bin/sleep 5;; *) exit 42;; esac\n"
        try Data(script.utf8).write(to: server)
        do {
            _ = try await f.provider.acquireGameEnvironment(gameID: "waiting", runtime: f.source)
            XCTFail("An unconfirmed seed must not be cloned")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("旧 Wine 会话尚未确认结束，请先正常退出游戏后重试：%@", "")))
        }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init), ["-w"])
        let snapshot = try await f.provider.gameEnvironmentSnapshot(gameID: "waiting")
        XCTAssertNil(snapshot)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: server)
        let completed = try await f.provider.acquireGameEnvironment(gameID: "waiting", runtime: f.source)
        try await f.provider.releaseGamePrefixLease(completed.lease)
    }

    func testGameWineMigrationRequiresLegacyJournalRecoveryAndCleansAbandonedStaging() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let journal = f.shared.appendingPathComponent(".miplay-graphics-deployment")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        do {
            _ = try await f.provider.acquireGameEnvironment(gameID: "journal", runtime: f.source)
            XCTFail("Legacy journals must be restored by verified shared recovery first")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("请先恢复旧 Wine 图形部署事务，再建立独立游戏环境")))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        try FileManager.default.removeItem(at: journal)
        let roots = try WineGameEnvironmentStorage.roots(support: f.support, gameID: "journal")
        let abandoned = roots.game.appendingPathComponent(".staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Data("unpublished".utf8).write(to: abandoned.appendingPathComponent("payload"))
        let valid = try await f.provider.acquireGameEnvironment(gameID: "journal", runtime: f.source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        try await f.provider.releaseGamePrefixLease(valid.lease)
    }

    func testGameWineSnapshotsRejectTamperingAndUseSafeGamePaths() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let missing = try await f.provider.gameEnvironmentSnapshot(gameID: "missing")
        XCTAssertNil(missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.support.appendingPathComponent("WineEnvironments").path))
        let id = "../../游戏/A"
        let environment = try await f.provider.acquireGameEnvironment(gameID: id, runtime: f.source)
        XCTAssertTrue(environment.runtime.rootURL.path.hasPrefix(f.support.resolvingSymlinksInPath().appendingPathComponent("WineEnvironments").path + "/"))
        try await f.provider.releaseGamePrefixLease(environment.lease)
        try Data("tampered binary".utf8).write(to: environment.runtime.binaryURL)
        do {
            _ = try await f.provider.gameEnvironmentSnapshot(gameID: id)
            XCTFail("An isolated runtime must verify its published launcher")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("独立 Wine binary 校验失败")))
        }
    }

    func testGameWineStorageAllowsMissingDirectoryHintsButRejectsManagedAliases() throws {
        let support = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let roots = try WineGameEnvironmentStorage.roots(support: support, gameID: "absent")
        XCTAssertEqual(roots.support.path, support.resolvingSymlinksInPath().standardizedFileURL.path)
        XCTAssertNoThrow(try WineGameEnvironmentStorage.requireUnaliased(roots.game, beneath: roots.support))
        let outside = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(atPath: support.appendingPathComponent("WineEnvironments").path, withDestinationPath: outside.path)
        XCTAssertThrowsError(try WineGameEnvironmentStorage.roots(support: support, gameID: "must-reject"))
    }

    func testGameWineMigrationRebasesWineRegistryHostPathsWithoutChangingLanguage() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        func windows(_ url: URL, escaped: Bool) -> String {
            let path = "Z:" + url.path.replacingOccurrences(of: "/", with: "\\")
            return escaped ? path.replacingOccurrences(of: "\\", with: "\\\\") : path
        }
        let original = """
        \"Language\"=\"zh_CN\"
        \"Voice\"=\"Chinese\"
        \"Font\"=\"\(windows(f.source.rootURL, escaped: true))\\\\share\\\\fonts\\\\test.ttf\"
        \"Mono\"=\"\(windows(f.source.rootURL.resolvingSymlinksInPath(), escaped: false))\\share\\mono\"
        \"Profile\"=\"\(windows(f.shared, escaped: true))\\\\drive_c\\\\users\"
        \"Unix\"=\"\(f.shared.path)/drive_c/users\"
        """
        try Data(original.utf8).write(to: f.shared.appendingPathComponent("user.reg"))
        let game = try await f.provider.acquireGameEnvironment(gameID: "registry", runtime: f.source)
        let migrated = try String(contentsOf: game.prefix.url.appendingPathComponent("user.reg"), encoding: .utf8)
        XCTAssertTrue(migrated.contains("\"Language\"=\"zh_CN\""))
        XCTAssertTrue(migrated.contains("\"Voice\"=\"Chinese\""))
        XCTAssertTrue(migrated.contains(windows(game.runtime.rootURL, escaped: true)))
        XCTAssertTrue(migrated.contains(windows(game.runtime.rootURL, escaped: false)))
        XCTAssertTrue(migrated.contains(windows(game.prefix.url, escaped: true)))
        XCTAssertTrue(migrated.contains(game.prefix.url.path + "/drive_c/users"))
        XCTAssertFalse(migrated.contains(windows(f.source.rootURL, escaped: true)))
        XCTAssertEqual(try String(contentsOf: f.shared.appendingPathComponent("user.reg"), encoding: .utf8), original)
        try await f.provider.releaseGamePrefixLease(game.lease)
    }

    func testGameWinePreparationRunsWinebootOnceForEachRuntimeGeneration() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let script = """
        #!/bin/sh
        case "$1" in
          --version) echo 'wine-isolation-test';;
          wineboot)
            echo boot >> "$WINEPREFIX/boot-events"
            mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/dosdevices";;
          *) exit 0;;
        esac
        """
        try Data(script.utf8).write(to: f.source.binaryURL)
        let first = try await f.provider.acquireGameEnvironment(gameID: "prepare", runtime: f.source)
        _ = try await f.provider.prepareGamePrefix(runtime: first.runtime, lease: first.lease)
        _ = try await f.provider.prepareGamePrefix(runtime: first.runtime, lease: first.lease)
        XCTAssertEqual(try String(contentsOf: first.prefix.url.appendingPathComponent("boot-events"), encoding: .utf8), "boot\n")
        XCTAssertEqual(try String(contentsOf: first.prefix.url.appendingPathComponent("user.reg"), encoding: .utf8), "language=zh_CN\nvoice=Chinese\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.prefix.url.appendingPathComponent(WineGameEnvironmentStorage.preparedMarkerName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.shared.appendingPathComponent(WineGameEnvironmentStorage.preparedMarkerName).path))
        try await f.provider.shutdownGamePrefix(runtime: first.runtime, lease: first.lease)
        try await f.provider.releaseGamePrefixLease(first.lease)
        try Data("updated builtin".utf8).write(to: f.source.rootURL.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll"))
        let updated = try await f.provider.acquireGameEnvironment(gameID: "prepare", runtime: f.source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: updated.prefix.url.appendingPathComponent(WineGameEnvironmentStorage.preparedMarkerName).path))
        _ = try await f.provider.prepareGamePrefix(runtime: updated.runtime, lease: updated.lease)
        _ = try await f.provider.prepareGamePrefix(runtime: updated.runtime, lease: updated.lease)
        XCTAssertEqual(try String(contentsOf: updated.prefix.url.appendingPathComponent("boot-events"), encoding: .utf8), "boot\nboot\n")
        XCTAssertEqual(try String(contentsOf: updated.prefix.url.appendingPathComponent("user.reg"), encoding: .utf8), "language=zh_CN\nvoice=Chinese\n")
        try await f.provider.shutdownGamePrefix(runtime: updated.runtime, lease: updated.lease)
        try await f.provider.releaseGamePrefixLease(updated.lease)
    }

    func testGameWineLongGenerationRemainsRecoverableAndMigratesToShortLayout() async throws {
        let f = try await isolatedWineFixture()
        defer { try? FileManager.default.removeItem(at: f.support) }
        let first = try await f.provider.acquireGameEnvironment(gameID: "long-layout", runtime: f.source)
        try Data("latest-user-settings".utf8).write(to: first.prefix.url.appendingPathComponent("user.reg"))
        try await f.provider.releaseGamePrefixLease(first.lease)
        let roots = try WineGameEnvironmentStorage.roots(support: f.support, gameID: "long-layout")
        let longID = String(repeating: "a", count: 64) + "-" + UUID().uuidString.lowercased()
        let legacyGeneration = roots.generations.appendingPathComponent(longID, isDirectory: true)
        try FileManager.default.moveItem(at: first.runtime.rootURL.deletingLastPathComponent(), to: legacyGeneration)
        try JSONEncoder().encode(WineGameEnvironmentStorage.Selection(generation: longID))
            .write(to: roots.game.appendingPathComponent("current.json"), options: .atomic)
        let old = try await f.provider.acquireExistingGameEnvironment(gameID: "long-layout")
        XCTAssertEqual(try XCTUnwrap(old).runtime.rootURL.deletingLastPathComponent().lastPathComponent.count, 101,
                       "Recovery must still read schema-1 generations from the first isolation layout")
        try await f.provider.releaseGamePrefixLease(try XCTUnwrap(old).lease)
        let migrated = try await f.provider.acquireGameEnvironment(gameID: "long-layout", runtime: f.source)
        XCTAssertLessThanOrEqual(migrated.runtime.rootURL.deletingLastPathComponent().lastPathComponent.count, 36)
        XCTAssertEqual(try String(contentsOf: migrated.prefix.url.appendingPathComponent("user.reg"), encoding: .utf8), "latest-user-settings")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyGeneration.path), "Migration retains the stopped prior generation")
        try await f.provider.releaseGamePrefixLease(migrated.lease)
    }
}
