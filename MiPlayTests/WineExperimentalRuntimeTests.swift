import Darwin
import Foundation
import XCTest
@testable import MiPlay

@MainActor final class WineExperimentalRuntimeTests: XCTestCase {
    private func temporarySupport() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MiPlay-WineExperiment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    private func runtime(support: URL, variant: WineRuntimeVariant) throws -> ManagedWineRuntime {
        let root = variant.descriptor.sourceRoot(support: support)
        let loader = root.appendingPathComponent("Wine.app/Contents/MacOS/wine")
        try FileManager.default.createDirectory(at: loader.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        case "$1" in
          --version) echo 'wine-experimental-fixture';;
          wineboot)
            mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/dosdevices"
            echo "$WINEDLLOVERRIDES" > "$WINEPREFIX/bootstrap-overrides";;
        esac
        exit 0
        """
        try Data(script.utf8).write(to: loader)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: loader.path)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("bin/wine").path,
                                                 withDestinationPath: "../Wine.app/Contents/MacOS/wine")
        let server = root.appendingPathComponent("bin/wineserver")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        if variant.isExperimental {
            let record: [String: Any] = ["schema": 1, "tag": variant.runtimeTag,
                                         "archiveSHA256": variant.descriptor.assetSHA256,
                                         "wineSHA256": try WineGameEnvironmentStorage.digest(root.appendingPathComponent("bin/wine"))]
            try JSONSerialization.data(withJSONObject: record).write(to: root.deletingLastPathComponent().appendingPathComponent("installation.json"))
        }
        return ManagedWineRuntime(tagName: variant.runtimeTag, rootURL: root)
    }

    func testOnlyWineForgeSkipsInteractiveOptionalInstallersDuringFreshPrefixBootstrap() async throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let provider = WineRuntimeProvider(processManager: ProcessManager(),
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support))
        for variant in WineRuntimeVariant.selectableCases where variant.isAvailable() {
            let source = try runtime(support: support, variant: variant)
            let session = try await provider.acquireGameEnvironment(gameID: "custom-zzz", runtime: source)
            let prefix = try await provider.prepareGamePrefix(runtime: session.runtime, lease: session.lease)
            let overrides = try String(contentsOf: prefix.url.appendingPathComponent("bootstrap-overrides"), encoding: .utf8)
            XCTAssertEqual(overrides.contains("mscoree,mshtml=d"), variant == .wine1122X86_64)
            try await provider.releaseGamePrefixLease(session.lease)
        }
    }

    func testWineForgeDMGIsPinnedAndUsesAnIndependentX86Environment() throws {
        let descriptor = WineRuntimeDescriptor.wine1122X86_64
        XCTAssertEqual(WineRuntimeDescriptor.approved(tag: descriptor.tag), descriptor)
        XCTAssertEqual(descriptor.assetURL.absoluteString,
                       "https://github.com/Alien4042x/WineForge/releases/download/0.6.0.9/WineForge.dmg")
        XCTAssertEqual(descriptor.assetSize, 230_930_013)
        XCTAssertEqual(descriptor.assetSHA256, "9a0140199fc39cb6d2f618fdf4a76fc06d2acb61c2b793c3e448cb57288d96d6")
        XCTAssertEqual(descriptor.variant.nativeArchitecture, "x86_64")
        XCTAssertFalse(descriptor.variant.usesARM64Graphics)
        XCTAssertFalse(descriptor.variant.isAvailable(on: .init(majorVersion: 15, minorVersion: 7, patchVersion: 0)))
        XCTAssertTrue(descriptor.variant.isAvailable(on: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)))
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let x86 = try WineGameEnvironmentStorage.roots(support: support, gameID: "ZenlessZoneZero", variant: descriptor.variant)
        for other in [WineRuntimeVariant.stable, .wine1122ARM64] {
            let roots = try WineGameEnvironmentStorage.roots(support: support, gameID: "ZenlessZoneZero", variant: other)
            XCTAssertEqual(x86.lock, roots.lock)
            XCTAssertNotEqual(x86.generations, roots.generations)
        }
    }

    func testRetiredARM64ReleaseIsStillRecognizedForRecovery() throws {
        let variant = WineRuntimeVariant.wine1122ARM64
        XCTAssertEqual(variant.runtimeTag, "wine-11-22-alpha1")
        XCTAssertEqual(variant.descriptor.assetSize, 106_382_964)
        XCTAssertEqual(variant.descriptor.assetSHA256, "45480533a1b4bb7cbf6d1dc2ae05dee4546b2e655dd064b661621c3efd506ba1")
        XCTAssertEqual(WineRuntimeVariant.selectableCases, [.stable, .wine1122X86_64])
        XCTAssertEqual(WineRuntimeDescriptor.approved(tag: variant.runtimeTag)?.variant, variant)
        XCTAssertNil(WineRuntimeDescriptor.approved(tag: "wine-11-22-alpha2"))
        XCTAssertEqual(WineRuntimeVariant.stable.runtimeTag, WineVersionManager.fixedRuntimeTag)
    }

    func testFreshExperimentalPrefixPreservesStableSelectionAndUsesIndependentFiles() throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let stable = try runtime(support: support, variant: .stable)
        let experimental = try runtime(support: support, variant: .wine1122ARM64)
        let shared = support.appendingPathComponent("WinePrefixes/shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try Data("stable-language-and-settings".utf8).write(to: shared.appendingPathComponent("user.reg"))
        let gameID = "ZenlessZoneZero"
        let stableStored = try WineGameEnvironmentStorage.publish(
            support: support, gameID: gameID, sourceRuntime: stable,
            fingerprint: WineGameEnvironmentStorage.fingerprint(runtime: stable.rootURL),
            sourceStamp: WineGameEnvironmentStorage.stamp(runtime: stable.rootURL), previous: nil, sharedPrefix: shared)
        let stableSelection = try WineGameEnvironmentStorage.roots(support: support, gameID: gameID).game.appendingPathComponent("current.json")
        let selectionBytes = try Data(contentsOf: stableSelection)
        let stored = try WineGameEnvironmentStorage.publish(
            support: support, gameID: gameID, sourceRuntime: experimental,
            fingerprint: WineGameEnvironmentStorage.fingerprint(runtime: experimental.rootURL),
            sourceStamp: WineGameEnvironmentStorage.stamp(runtime: experimental.rootURL), previous: nil,
            sharedPrefix: shared) // Even an accidentally supplied stable seed must not be copied.
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.snapshot.prefix.url.appendingPathComponent("user.reg").path))
        XCTAssertEqual(try Data(contentsOf: stableSelection), selectionBytes)
        XCTAssertEqual(try String(contentsOf: shared.appendingPathComponent("user.reg"), encoding: .utf8), "stable-language-and-settings")
        XCTAssertNotEqual(stableStored.snapshot.runtime.rootURL, stored.snapshot.runtime.rootURL)
        // Wine 11.22's bundle loader failed to initialize at the previous
        // experiment path length. Keep the generation suffix compact.
        let generationSuffix = stored.generationURL.path.dropFirst(support.resolvingSymlinksInPath().path.count)
        XCTAssertLessThan(generationSuffix.utf8.count, 105)
        let sourceInode = try FileManager.default.attributesOfItem(atPath: experimental.binaryURL.resolvingSymlinksInPath().path)[.systemFileNumber] as? NSNumber
        let copiedInode = try FileManager.default.attributesOfItem(atPath: stored.snapshot.runtime.binaryURL.resolvingSymlinksInPath().path)[.systemFileNumber] as? NSNumber
        XCTAssertNotEqual(sourceInode, copiedInode, "APFS clones/copies must have separate inodes")
        let ownerURL = stored.snapshot.prefix.url.appendingPathComponent(WineGameEnvironmentStorage.experimentalMarkerName)
        let owner = try JSONDecoder().decode(WineGameEnvironmentStorage.ExperimentalPrefixOwner.self, from: Data(contentsOf: ownerURL))
        XCTAssertEqual(owner.runtimePath, stored.snapshot.runtime.rootURL.path)
        XCTAssertEqual(owner.tag, WineRuntimeVariant.wine1122ARM64.runtimeTag)
        XCTAssertEqual(try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID)?.snapshot, stableStored.snapshot)
        XCTAssertEqual(try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID, variant: .wine1122ARM64)?.snapshot, stored.snapshot)
    }

    func testVariantNamespacesShareTheSameGameKernelLock() throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let stable = try WineGameEnvironmentStorage.roots(support: support, gameID: "custom-zzz")
        let experimental = try WineGameEnvironmentStorage.roots(support: support, gameID: "custom-zzz", variant: .wine1122ARM64)
        XCTAssertEqual(stable.lock, experimental.lock)
        let lease = try XCTUnwrap(WineGameEnvironmentStorage.GameLease.acquireIfAvailable(gameID: "custom-zzz", support: support))
        XCTAssertNil(try WineGameEnvironmentStorage.GameLease.acquireIfAvailable(gameID: "custom-zzz", support: support))
        withExtendedLifetime(lease) { }
        // Explicit release through scope is covered by the provider test below.
        _ = lease
    }

    func testProviderSupportsNewWineAcrossGamesAndRejectsSharedExperimentalWineboot() async throws {
        try XCTSkipUnless(WineRuntimeVariant.wine1122X86_64.isAvailable())
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let source = try runtime(support: support, variant: .wine1122X86_64)
        let files = GameFileSystemRepository(appSupportDirectory: support)
        let first = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: files)
        let second = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: files)
        do {
            _ = try await first.prepareSharedPrefix(runtime: source)
            XCTFail("Experimental Wine must never initialize the stable shared seed")
        } catch WineRuntimeProvider.WineError.environmentNotReady { }
        let environment = try await first.acquireGameEnvironment(gameID: "custom-zzz", runtime: source)
        let genshin = try await second.acquireGameEnvironment(gameID: GameType.genshinImpact.rawValue, runtime: source)
        let starRail = try await second.acquireGameEnvironment(gameID: GameType.honkaiStarRail.rawValue, runtime: source)
        XCTAssertEqual(genshin.runtime.tagName, source.tagName)
        XCTAssertEqual(starRail.runtime.tagName, source.tagName)
        XCTAssertNotEqual(genshin.lease.prefix.url, starRail.lease.prefix.url)
        XCTAssertNotEqual(environment.lease.prefix.url, genshin.lease.prefix.url)
        try await second.releaseGamePrefixLease(genshin.lease)
        try await second.releaseGamePrefixLease(starRail.lease)
        do {
            _ = try await second.acquireExistingGameEnvironment(gameID: "custom-zzz", variant: .stable)
            XCTFail("Switching variant must retain the same game lock")
        } catch WineRuntimeProvider.WineError.prefixBusy { }
        _ = try await first.prepareGamePrefix(runtime: environment.runtime, lease: environment.lease)
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("WinePrefixes/shared").path))
        try await first.releaseGamePrefixLease(environment.lease)
        let existing = try await second.acquireExistingGameEnvironment(gameID: "custom-zzz", variant: .wine1122X86_64)
        let again = try XCTUnwrap(existing)
        XCTAssertEqual(again.runtime, environment.runtime)
        try await second.releaseGamePrefixLease(again.lease)
    }

    func testInactiveWineForgePruningPreservesPrefixAndRestoresSameGeneration() async throws {
        let variant = WineRuntimeVariant.wine1122X86_64
        try XCTSkipUnless(variant.isAvailable())
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let source = try runtime(support: support, variant: variant)
        let store = PersistenceStore(baseURL: support)
        try await store.writeAppData(AppData(wineRuntimeVariant: variant))
        let provider = WineRuntimeProvider(processManager: ProcessManager(),
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support), persistenceStore: store)
        let gameID = GameType.zenlessZoneZero.rawValue
        let leased = try await provider.acquireGameEnvironment(gameID: gameID, runtime: source)
        let prefix = try await provider.prepareGamePrefix(runtime: leased.runtime, lease: leased.lease)
        let settings = prefix.url.appendingPathComponent("game-settings.json")
        let settingsData = Data(#"{"resolution":"3456x2234"}"#.utf8)
        try settingsData.write(to: settings)
        let ino = try FileManager.default.attributesOfItem(atPath: prefix.url.path)[.systemFileNumber] as? NSNumber

        let selected = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { true })
        XCTAssertFalse(selected)
        try await store.updateAppData { $0.wineRuntimeVariant = .stable }
        let locked = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { true })
        XCTAssertFalse(locked, "A running game's own lease protects its runtime")
        try await provider.releaseGamePrefixLease(leased.lease)

        do {
            let lease = try await WineRuntimeColdStorage.acquireUse(for: variant.descriptor, support: support)
            defer { withExtendedLifetime(lease) {} }
            let pending = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { true })
            XCTAssertFalse(pending, "Source resolution must block cold pruning until game lease acquisition")
        }
        let experiment = variant.descriptor.experimentRoot(support: support)
        let staging = experiment.appendingPathComponent(".staging")
        let abandoned = staging.appendingPathComponent(UUID().uuidString.lowercased())
        let unknown = staging.appendingPathComponent("keep")
        let alias = staging.appendingPathComponent(UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try settingsData.write(to: unknown)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: prefix.url.path)
        let noArchive = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { false })
        XCTAssertFalse(noArchive)
        XCTAssertFalse(WineGameEnvironmentStorage.exists(abandoned))
        XCTAssertTrue(WineGameEnvironmentStorage.exists(alias))
        XCTAssertEqual(try Data(contentsOf: unknown), settingsData)
        let executable = experiment.appendingPathComponent("lifecycle-test-sleeper")
        let sleeperSource = support.appendingPathComponent("lifecycle-test-sleeper.c")
        try Data("""
            #include <unistd.h>
            int main(void) {
                char byte;
                return read(STDIN_FILENO, &byte, 1) < 0;
            }
            """.utf8).write(to: sleeperSource)
        let tools = ProcessManager()
        _ = try await tools.launchAndWait(executablePath: "/usr/bin/xcrun",
            arguments: ["clang", sleeperSource.path, "-o", executable.path], timeout: 20)
        _ = try await tools.launchAndWait(executablePath: "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", executable.path], timeout: 20)
        do {
            let orphan = Process()
            let hold = Pipe()
            orphan.executableURL = executable
            orphan.standardInput = hold
            try orphan.run()
            defer {
                try? hold.fileHandleForWriting.close()
                if orphan.isRunning { orphan.terminate() }
                orphan.waitUntilExit()
            }
            for _ in 0..<20 {
                if try WineRuntimeColdStorage.hasLiveExecutable(in: experiment) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard orphan.isRunning, try WineRuntimeColdStorage.hasLiveExecutable(in: experiment) else {
                return XCTFail("The signed fixture must be running before testing the live-process guard")
            }
            let processActive = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { true })
            XCTAssertTrue(orphan.isRunning, "The fixture must remain alive while maintenance checks it")
            XCTAssertFalse(processActive, "A surviving executable must protect the runtime even without a game lease")
        }
        try FileManager.default.removeItem(at: executable)

        let pendingRecovery = RecoveryRecord(kind: "processExit", gameID: gameID, phase: "restore",
                                             detail: "protect isolated fixture")
        try await store.updateAppData { $0.recoveryRecords.append(pendingRecovery) }
        let needsRecovery = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { true })
        XCTAssertFalse(needsRecovery)
        try await store.updateAppData { $0.recoveryRecords.removeAll() }

        let generations = try WineGameEnvironmentStorage.coldStorageGenerations(for: variant.descriptor, support: support)
        let generation = try XCTUnwrap(generations.first)
        XCTAssertEqual(try WineGameEnvironmentStorage.fingerprint(runtime: leased.runtime.rootURL), generation.manifest.sourceFingerprint)
        XCTAssertFalse(try WineRuntimeColdStorage.hasLiveExecutable(in: experiment))
        let pruned = await provider.pruneInactiveRuntime(for: variant.descriptor, recoveryArchiveAvailable: { true })
        guard pruned else { return XCTFail("A verified recoverable and idle runtime should go cold") }
        XCTAssertFalse(WineGameEnvironmentStorage.exists(source.rootURL))
        XCTAssertFalse(WineGameEnvironmentStorage.exists(leased.runtime.rootURL))
        XCTAssertNil(try WineGameEnvironmentStorage.snapshot(support: support, gameID: gameID, variant: variant))
        let savedPrefixURL = try await provider.gamePrefixURL(gameID: gameID, variant: variant)
        XCTAssertEqual(savedPrefixURL, prefix.url)
        XCTAssertEqual(try Data(contentsOf: settings), settingsData)
        try await provider.confirmGameStoppedForUpdate(gameID: gameID)

        // Re-materialize a byte-identical independently published source. The
        // codec/official archive selection is verified by separate tests.
        let restoredSource = try runtime(support: support, variant: variant)
        let restored = try await provider.acquireGameEnvironment(gameID: gameID, runtime: restoredSource)
        XCTAssertEqual(restored.runtime, leased.runtime)
        XCTAssertEqual(restored.prefix.url, prefix.url)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: prefix.url.path)[.systemFileNumber] as? NSNumber, ino)
        XCTAssertEqual(try Data(contentsOf: settings), settingsData)
        try await provider.releaseGamePrefixLease(restored.lease)
    }

    func testApprovedDifferentialDependentsPinTheirBaselines() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "wine-distributions", withExtension: "json",
                                                subdirectory: "RuntimeAssets"))
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var distributions = try XCTUnwrap(catalog["distributions"] as? [String: [String: Any]])
        let stableTag = WineRuntimeDescriptor.stable.tag
        let forgeTag = WineRuntimeDescriptor.wine1122X86_64.tag
        let laterTag = "wineforge-future"
        var later = try XCTUnwrap(distributions[forgeTag])
        later["selectionID"] = laterTag
        later["differential"] = [
            "baselineTag": forgeTag, "name": "future.cdc.zst", "size": 1,
            "sha256": String(repeating: "0", count: 64)
        ]
        distributions[laterTag] = later
        catalog["distributions"] = distributions

        let chain = try WineDistributionCatalog.decode(JSONSerialization.data(withJSONObject: catalog))
        XCTAssertTrue(chain.isDifferentialBaseline(tag: stableTag))
        XCTAssertTrue(chain.isDifferentialBaseline(tag: forgeTag))
        XCTAssertFalse(chain.isDifferentialBaseline(tag: laterTag))

        var forge = try XCTUnwrap(distributions[forgeTag])
        var differential = try XCTUnwrap(forge["differential"] as? [String: Any])
        differential["baselineTag"] = laterTag
        forge["differential"] = differential
        distributions[forgeTag] = forge
        catalog["distributions"] = distributions
        XCTAssertThrowsError(try WineDistributionCatalog.decode(JSONSerialization.data(withJSONObject: catalog)))

        // The actual registry keeps the current version reclaimable until a
        // release with a pinned differential that reads it is added.
        XCTAssertTrue(WineRuntimeArchive.isBaseline(.stable))
        XCTAssertFalse(WineRuntimeArchive.isBaseline(.wine1122X86_64))
    }

    func testRetiredARM64EnvironmentCanBeRecoveredButNotLaunched() async throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let source = try runtime(support: support, variant: .wine1122ARM64)
        let files = GameFileSystemRepository(appSupportDirectory: support)
        let provider = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: files)
        let gameID = GameType.zenlessZoneZero.rawValue
        let legacy = try WineGameEnvironmentStorage.publish(
            support: support, gameID: gameID, sourceRuntime: source,
            fingerprint: WineGameEnvironmentStorage.fingerprint(runtime: source.rootURL),
            sourceStamp: WineGameEnvironmentStorage.stamp(runtime: source.rootURL), previous: nil,
            sharedPrefix: support.appendingPathComponent("legacy-prefix")
        )
        do {
            _ = try await provider.acquireGameEnvironment(gameID: gameID, runtime: source)
            XCTFail("Retired ARM64 may only participate in recovery")
        } catch WineRuntimeProvider.WineError.environmentNotReady { }
        let snapshots = try await provider.gameEnvironmentSnapshots(gameID: gameID)
        XCTAssertEqual(snapshots, [legacy.snapshot])
        let existing = try await provider.acquireExistingGameEnvironment(gameID: gameID, variant: .wine1122ARM64)
        let recovery = try XCTUnwrap(existing)
        try await provider.confirmGamePrefixStopped(runtime: recovery.runtime, lease: recovery.lease)
        do {
            _ = try await provider.prepareGamePrefix(runtime: recovery.runtime, lease: recovery.lease)
            XCTFail("The recovery lease must not bootstrap an ARM64 prefix")
        } catch WineRuntimeProvider.WineError.environmentNotReady { }
        try await provider.releaseGamePrefixLease(recovery.lease)
    }

    func testWrongLocalArchiveFailsWithoutPublishingOrTouchingStableFiles() async throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let stable = try runtime(support: support, variant: .stable)
        let stableBytes = try Data(contentsOf: stable.binaryURL)
        let archive = support.appendingPathComponent("untrusted.dmg")
        try Data("wrong archive".utf8).write(to: archive)
        let files = GameFileSystemRepository(appSupportDirectory: support)
        let process = ProcessManager()
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: files)
        let downloader = WineVersionDownloader(networkProvider: NetworkDownloadProvider(), fileSystemRepository: files,
                                               processManager: process, logWriter: LogWriter(fileSystemRepository: files))
        let manager = WineExperimentalRuntimeManager(downloader: downloader, fileSystemRepository: files, wineRuntimeProvider: provider)
        do {
            _ = try await manager.install(variant: .wine1122X86_64, verifiedArchive: archive)
            XCTFail("A caller's verification claim must not bypass the pinned archive identity")
        } catch WineVersionDownloader.DownloaderError.integrityCheckFailed { }
        let installed = try await manager.validatedRuntime(for: .wine1122X86_64)
        XCTAssertNil(installed)
        XCTAssertEqual(try Data(contentsOf: stable.binaryURL), stableBytes)
        XCTAssertEqual(try String(contentsOf: archive, encoding: .utf8), "wrong archive")
        let staging = WineRuntimeVariant.wine1122X86_64.descriptor.experimentRoot(support: support).appendingPathComponent(".staging")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }
    func testRuntimeInstallWaitingOnAnotherLaunchCanBeCancelled() async throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let experiment = WineRuntimeDescriptor.wine1122X86_64.experimentRoot(support: support)
        try FileManager.default.createDirectory(at: experiment, withIntermediateDirectories: true)
        let lock = open(experiment.appendingPathComponent(".installation.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { return XCTFail("Unable to create installation lock fixture") }
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        let files = GameFileSystemRepository(appSupportDirectory: support)
        let process = ProcessManager()
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: files)
        let downloader = WineVersionDownloader(networkProvider: NetworkDownloadProvider(), fileSystemRepository: files,
                                               processManager: process, logWriter: LogWriter(fileSystemRepository: files))
        let manager = WineExperimentalRuntimeManager(downloader: downloader, fileSystemRepository: files, wineRuntimeProvider: provider)
        let pending = Task {
            try await manager.install(variant: .wine1122X86_64, verifiedArchive: support.appendingPathComponent("unused.dmg"))
        }
        try await Task.sleep(for: .milliseconds(200))
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("The waiting install must not create a source")
        } catch is CancellationError { }
        let installed = try await manager.validatedRuntime(for: .wine1122X86_64)
        XCTAssertNil(installed)
    }

    func testExperimentalStagingAndDownloaderAcceptOnlyTheExactPinnedAsset() throws {
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let descriptor = WineRuntimeVariant.wine1122X86_64.descriptor
        let root = descriptor.experimentRoot(support: support).appendingPathComponent(".staging")
        XCTAssertNoThrow(try WineVersionDownloader.ManagedStaging(rootURL: root, directoryURL: root.appendingPathComponent("fixture/runtime")))
        let unknown = support.appendingPathComponent("WineExperiments/unapproved/.staging")
        XCTAssertThrowsError(try WineVersionDownloader.ManagedStaging(rootURL: unknown, directoryURL: unknown.appendingPathComponent("fixture")))
        let files = GameFileSystemRepository(appSupportDirectory: support)
        let downloader = WineVersionDownloader(networkProvider: NetworkDownloadProvider(), fileSystemRepository: files,
                                               processManager: ProcessManager(), logWriter: LogWriter(fileSystemRepository: files))
        XCTAssertNoThrow(try downloader.validateApprovedAsset(descriptor.approvedAsset))
        XCTAssertThrowsError(try downloader.validateApprovedAsset(WineRuntimeVariant.wine1122ARM64.descriptor.approvedAsset))
        let unpinned = WineVersionDownloader.ApprovedAsset(
            sourceID: descriptor.approvedAsset.sourceID, tagName: descriptor.tag, url: descriptor.assetURL,
            assetName: descriptor.assetName, fileSize: descriptor.assetSize, expectedSHA256: nil)
        XCTAssertThrowsError(try downloader.validateApprovedAsset(unpinned))
    }

    func testPinnedArchiveInstallationIsSourceOnlyAndIdempotentWhenProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINEFORGE_DMG"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINEFORGE_DMG to the verified official archive for the local integration check")
        }
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let files = GameFileSystemRepository(appSupportDirectory: support)
        let process = ProcessManager()
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: files)
        let downloader = WineVersionDownloader(networkProvider: NetworkDownloadProvider(), fileSystemRepository: files,
                                               processManager: process, logWriter: LogWriter(fileSystemRepository: files))
        let manager = WineExperimentalRuntimeManager(downloader: downloader, fileSystemRepository: files, wineRuntimeProvider: provider)
        let archive = URL(fileURLWithPath: path)
        async let firstInstall = manager.install(variant: .wine1122X86_64, verifiedArchive: archive)
        async let secondInstall = manager.install(variant: .wine1122X86_64, verifiedArchive: archive)
        let (first, second) = try await (firstInstall, secondInstall)
        XCTAssertEqual(first, second)
        let descriptor = WineRuntimeDescriptor.wine1122X86_64
        XCTAssertEqual(first.rootURL, descriptor.sourceRoot(support: support))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: first.binaryURL.path))
        let cache = try XCTUnwrap(WineRuntimeArchive.official(for: descriptor, support: support))
        XCTAssertEqual(cache.lastPathComponent, "WineForge-11.22-official.dmg")
        XCTAssertTrue(try WineRuntimeArchive.canRestore(for: descriptor, support: support))
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("WineVersions").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("WinePrefixes").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("WineEnvironments").path))
    }

}
