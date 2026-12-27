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
            XCTAssertEqual(overrides.contains("mscoree,mshtml=d"), !variant.usesARM64Graphics)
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
        // `.stable` is this same WineForge variant now; compare only against
        // the isolated experimental layout that remains for the ARM64 alpha.
        for other in [WineRuntimeVariant.wine1122ARM64] {
            let roots = try WineGameEnvironmentStorage.roots(support: support, gameID: "ZenlessZoneZero", variant: other)
            XCTAssertEqual(x86.lock, roots.lock)
            XCTAssertNotEqual(x86.generations, roots.generations)
        }
    }

    func testARM64ReleaseIsSelectableAndPinned() throws {
        let variant = WineRuntimeVariant.wine1122ARM64
        XCTAssertEqual(variant.runtimeTag, "wine-11-22-alpha1")
        XCTAssertEqual(variant.descriptor.assetSize, 106_382_964)
        XCTAssertEqual(variant.descriptor.assetSHA256, "45480533a1b4bb7cbf6d1dc2ae05dee4546b2e655dd064b661621c3efd506ba1")
        XCTAssertEqual(WineRuntimeVariant.stable, .wine1122X86_64)
        XCTAssertTrue(WineRuntimeVariant.selectableCases.contains(.stable))
        XCTAssertTrue(variant.isSelectable)
        XCTAssertTrue(variant.isExperimental)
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

    func testPinnedAssetDefaultIsAcceptedByCatalogValidation() throws {
        let json = #"""
        {
          "schemaVersion": 1,
          "defaultTag": "wineforge-test",
          "defaultTagsByFamily": {"wineforge": "wineforge-test"},
          "distributions": {
            "wineforge-test": {
              "family": "wineforge",
              "selectionID": "wineForgeTest",
              "displayName": "WineForge Test",
              "selectable": true,
              "nativeArchitecture": "x86_64",
              "source": {
                "id": "wineForgeGitHub",
                "repository": "Alien4042x/WineForge",
                "releaseTag": "0.6.0.9",
                "strategy": "pinnedAsset",
                "redirectHosts": ["objects.githubusercontent.com"]
              },
              "asset": {
                "name": "WineForge.dmg",
                "size": 1,
                "sha256": "0000000000000000000000000000000000000000000000000000000000000000"
              },
              "archive": {
                "kind": "diskImage",
                "appPath": "WineForge.app",
                "enginePath": "Contents/Resources/Engine/WineForgeCore",
                "teamID": "58HZ49VDDX"
              },
              "supportsColdStorage": false
            }
          }
        }
        """#
        let decoded = try WineDistributionCatalog.decode(Data(json.utf8))
        XCTAssertEqual(decoded.defaultTag, "wineforge-test")
        XCTAssertEqual(decoded.distributions["wineforge-test"]?.selectionID, "wineForgeTest")
    }


    func testARM64EnvironmentCanBeLaunchedAndRecovered() async throws {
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
        try XCTSkipUnless(WineRuntimeVariant.wine1122ARM64.isAvailable())
        let active = try await provider.acquireGameEnvironment(gameID: gameID, runtime: source)
        XCTAssertEqual(active.runtime.rootURL, legacy.snapshot.runtime.rootURL)
        try await provider.releaseGamePrefixLease(active.lease)
        let snapshots = try await provider.gameEnvironmentSnapshots(gameID: gameID)
        XCTAssertEqual(snapshots, [legacy.snapshot])
        let existing = try await provider.acquireExistingGameEnvironment(gameID: gameID, variant: .wine1122ARM64)
        let recovery = try XCTUnwrap(existing)
        try await provider.confirmGamePrefixStopped(runtime: recovery.runtime, lease: recovery.lease)
        XCTAssertEqual(recovery.runtime.rootURL, active.runtime.rootURL)
        try await provider.releaseGamePrefixLease(recovery.lease)
    }


}

extension WineExperimentalRuntimeTests {
    func testSharedSeedRestoresInPlaceAndKeepsPrivateChanges() throws {
        typealias Storage = WineGameEnvironmentStorage
        let support = try temporarySupport()
        defer { try? FileManager.default.removeItem(at: support) }
        for variant in WineRuntimeVariant.selectableCases where variant.usesCXPreview || !variant.isExperimental {
            XCTAssertTrue(variant.descriptor.supportsColdStorage)
            let source = try runtime(support: support, variant: variant)
            let stamp = try Storage.stamp(runtime: source.rootURL)
            let hash = try Storage.fingerprint(runtime: source.rootURL)
            let id = "A-" + variant.runtimeTag
            func publish(_ name: String) throws -> Storage.Stored {
                try Storage.publish(support: support, gameID: name, sourceRuntime: source,
                    fingerprint: hash, sourceStamp: stamp, previous: nil,
                    sharedPrefix: support.appendingPathComponent("shared"))
            }
            let a = try publish(id)
            let b = try publish("B-" + variant.runtimeTag)
            let preferences = a.snapshot.prefix.url.appendingPathComponent("user.reg")
            try Data("private".utf8).write(to: preferences)
            let extra = b.snapshot.runtime.rootURL.appendingPathComponent("local.dll")
            try Data("custom".utf8).write(to: extra)
            XCTAssertFalse(try Storage.reclaimIdleRuntime(support: support, gameID: b.manifest.gameID,
                variant: variant, expectedGeneration: b.generationURL))
            XCTAssertTrue(try Storage.reclaimIdleRuntime(support: support, gameID: id,
                variant: variant, expectedGeneration: a.generationURL))
            XCTAssertFalse(Storage.exists(a.snapshot.runtime.rootURL))
            XCTAssertTrue(Storage.exists(extra))
            let restored = try XCTUnwrap(Storage.restoreColdRuntime(for: variant.descriptor,
                support: support, gameID: id, source: source, sourceStamp: stamp))
            XCTAssertEqual(restored.snapshot, a.snapshot)
            XCTAssertEqual(try Data(contentsOf: preferences), Data("private".utf8))
            XCTAssertFalse(Storage.exists(restored.snapshot.runtime.rootURL.appendingPathComponent("local.dll")))
            XCTAssertEqual(try Storage.fingerprint(runtime: source.rootURL), hash)
        }
    }
}
