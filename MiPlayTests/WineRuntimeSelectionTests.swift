import XCTest
import Observation
@testable import MiPlay

private actor WineRuntimeSettingsGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

@MainActor extension MiPlayCoreTests {
    func testFreshLibraryPrefersLocallyAvailableARMOnly() async throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: support) }
        let store = PersistenceStore(baseURL: support)
        let initial = try await store.readAppData()
        XCTAssertEqual(initial.wineRuntimeVariant, .stable)
        let arm = try XCTUnwrap(WineRuntimeVariant(rawValue: "cxPreview1123ARM64"))
        let root = support.appendingPathComponent("WineExperiments/\(arm.runtimeTag)/source/runtime")
        for file in ["bin/wine", "bin/wineserver", "lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine",
                     "lib/wine/aarch64-windows/libcrossarchitecture.dll", "lib/wine/aarch64-unix/libcrossarchitecture.so",
                     "lib/external/D3DMetal.framework/Versions/A/D3DMetal"] {
            XCTAssertEqual(WineRuntimeVariant.preferred(in: support), .stable)
            let url = root.appendingPathComponent(file)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        let fresh = try await store.readAppData()
        XCTAssertEqual(fresh.wineRuntimeVariant, arm.isAvailable() ? arm : .stable)
        try await store.writeAppData(initial)
        let existing = try await store.readAppData()
        XCTAssertEqual(existing.wineRuntimeVariant, .stable)
    }

    func testMetalSharpResolvesItsOwnRenderersAndRejectsBrokenBridges() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        let bundle = runtime.appendingPathComponent("MetalSharp-Wine.app/Contents", isDirectory: true)
        for name in ["lib", "share"] {
            try fm.createDirectory(at: bundle.appendingPathComponent(name), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: runtime.appendingPathComponent(name).path,
                                      withDestinationPath: "MetalSharp-Wine.app/Contents/" + name)
        }
        let layout = ARMRuntimeLayout(root: runtime, metalSharp: true)
        XCTAssertThrowsError(try layout.embeddedComponent(for: .gptk))
        for file in [layout.d3dMetal, layout.d3dShared, layout.wineMetal,
                     layout.gptk.appendingPathComponent("wine/aarch64-windows/dxgi.dll"),
                     layout.gptk.appendingPathComponent("wine/aarch64-windows/d3d11.dll"),
                     layout.gptk.appendingPathComponent("wine/aarch64-windows/d3d12.dll"),
                     layout.dxmt.appendingPathComponent("aarch64-windows/dxgi.dll"),
                     layout.dxmt.appendingPathComponent("aarch64-windows/d3d11.dll")] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        let unix = layout.gptk.appendingPathComponent("wine/aarch64-unix", isDirectory: true)
        try fm.createDirectory(at: unix, withIntermediateDirectories: true)
        let bridge = unix.appendingPathComponent("d3d12.so")
        for name in ["dxgi.so", "d3d11.so", "d3d12.so"] {
            try fm.createSymbolicLink(atPath: unix.appendingPathComponent(name).path,
                                      withDestinationPath: "../../external/libd3dshared.dylib")
        }
        XCTAssertEqual(try layout.embeddedComponent(for: .gptk).directoryURL, layout.gptk)
        XCTAssertEqual(try layout.embeddedComponent(for: .dxmt).directoryURL, layout.dxmt)
        try fm.removeItem(at: bridge)
        XCTAssertThrowsError(try layout.embeddedComponent(for: .gptk))
        try fm.createSymbolicLink(at: bridge, withDestinationURL: layout.wineMetal)
        XCTAssertThrowsError(try layout.embeddedComponent(for: .gptk))
        try fm.removeItem(at: bridge)
        try fm.createSymbolicLink(at: bridge, withDestinationURL: layout.d3dMetal)
        XCTAssertThrowsError(try layout.embeddedComponent(for: .gptk))
        try fm.removeItem(at: bridge)
        try fm.createSymbolicLink(at: bridge, withDestinationURL: layout.d3dShared)
        XCTAssertNoThrow(try layout.embeddedComponent(for: .gptk))
        try fm.removeItem(at: unix.appendingPathComponent("dxgi.so"))
        XCTAssertThrowsError(try layout.embeddedComponent(for: .gptk))
        XCTAssertNoThrow(try layout.embeddedComponent(for: .dxmt))
        let legacy = ARMRuntimeLayout(root: runtime, metalSharp: false)
        XCTAssertEqual(legacy.crossBridge.path, runtime.appendingPathComponent("lib/wine/aarch64-unix/libcrossarchitecture.so").path)
        XCTAssertThrowsError(try legacy.embeddedComponent(for: .gptk))
    }

    func testMetalSharpSeparatesGraphicsAndTranslatorSelection() throws {
        let root = URL(fileURLWithPath: "/fixture/runtime", isDirectory: true)
        let inherited = Dictionary(uniqueKeysWithValues: GraphicsLaunchEnvironment.inheritedLoaderKeys.map { ($0, "stale") })
            .merging(["METALSHARP_CROSSARCHITECTURE": "1", "DXMT_RUNTIME_DIR": "/other", "WINE_4K_PAGES": "0",
                      "CX_APPLEGPTK_LIBD3DSHARED_PATH": "/other", "D3DMETAL_RUNTIME_DIR": "/other",
                      "D3DMETAL_UNIXLIB_DIR": "/other", "WFDXCOMPAT_RUNTIME_DIR": "/other"]) { _, new in new }
        XCTAssertTrue(GraphicsLaunchEnvironment.removingInherited(from: inherited).isEmpty)
        for backend in GraphicsBackend.allCases {
            let component = GraphicsComponentStore.Component(backend: backend, id: "test", displayName: "test", directoryURL: root)
            for useFEX in [false, true] {
                let result = GraphicsLaunchEnvironment.applying(
                    component: component, vendorExtensions: false, runtime: .metalSharp(root, useFEX: useFEX),
                    to: inherited.merging(["WINEMSYNC": "0", "WINEDLLOVERRIDES": "winemenubuilder.exe=d"]) { _, new in new }
                )
                XCTAssertEqual(result["GRAPHICS_BACKEND"], backend == .gptk ? "d3dmetal" : "dxmt")
                XCTAssertEqual(result["METALSHARP_CROSSARCHITECTURE"], useFEX ? "0" : "1")
                XCTAssertEqual(result["WINEMSYNC"], "0")
                let dlls = backend == .gptk ? "dxgi,d3d10,d3d10core,d3d11,d3d12=b,n;nvapi,nvapi64,nvngx=d"
                                            : "dxgi,d3d10,d3d10core,d3d11,d3d12,winemetal=b;nvapi64,nvngx=d"
                XCTAssertEqual(result["WINEDLLOVERRIDES"], "winemenubuilder.exe=d;" + dlls)
                for key in inherited.keys where key != "METALSHARP_CROSSARCHITECTURE" { XCTAssertNil(result[key]) }
            }
        }
        let gptk = GraphicsComponentStore.Component(backend: .gptk, id: "test", displayName: "test", directoryURL: root)
        for runtime in [GraphicsLaunchEnvironment.Runtime.componentDirectories(root), .arm64ComponentDirectories(root)] {
            let result = GraphicsLaunchEnvironment.applying(component: gptk, vendorExtensions: false, runtime: runtime, to: [:])
            XCTAssertEqual(result["WINEDLLOVERRIDES"], "dxgi,d3d10,d3d10core,d3d11,d3d12=n,b;nvapi,nvapi64,nvngx=d")
            XCTAssertEqual(result["D3DMETAL_RUNTIME_DIR"], root.path)
        }
    }

    func testARMRuntimeEvidenceDistinguishesFallbackAndProcessReuse() throws {
        typealias Probe = ARMRuntimeProbe
        let first = Probe.Process(pid: 123, seconds: 90, microseconds: 5)
        let second = Probe.Process(pid: 123, seconds: 90, microseconds: 6)
        let cross: Set<Probe.Image> = [.ntdll, .crossBridge, .crossArchitecture, .d3dMetal, .d3dShared]
        let original = Probe.Sample(process: first, images: cross)
        XCTAssertNil(original.confirmed(after: nil))
        XCTAssertNil(original.confirmed(after: .init(process: second, images: cross)))
        XCTAssertNil(original.confirmed(after: .init(process: first, images: cross.subtracting([.ntdll]))))
        let confirmed = try XCTUnwrap(original.confirmed(after: original))
        XCTAssertEqual(confirmed.translator, .crossArch)
        XCTAssertEqual(confirmed.graphics, .gptk)
        let fallback = Probe.Sample(process: first, images: cross.union([.fex]))
        XCTAssertNil(fallback.confirmed(after: original)?.translator)
        XCTAssertEqual(fallback.confirmed(after: fallback)?.translator, .fex)
        let directFEX = Probe.Sample(process: first, images: [.ntdll, .fex, .wineMetal])
        XCTAssertEqual(directFEX.confirmed(after: directFEX)?.translator, .fex)
        XCTAssertEqual(directFEX.confirmed(after: directFEX)?.graphics, .dxmt)
        let partial = Probe.Sample(process: first, images: [.ntdll, .crossArchitecture, .d3dShared])
        XCTAssertNil(partial.translator)
        XCTAssertNil(partial.graphics)
        XCTAssertNil(Probe.Sample(process: first, images: cross.union([.wineMetal])).graphics)
        let translatorOnly = Probe.Evidence(process: first, translator: .crossArch, graphics: nil)
        let incomplete = try XCTUnwrap(partial.confirmed(after: partial))
        XCTAssertEqual(incomplete.recording(after: translatorOnly).translator, .crossArch)
        XCTAssertNil(incomplete.graphics)
        let graphicsOnly = Probe.Sample(process: first, images: [.ntdll, .d3dMetal, .d3dShared])
        let separate = try XCTUnwrap(graphicsOnly.confirmed(after: graphicsOnly))
        XCTAssertEqual(separate.graphics, .gptk)
        XCTAssertEqual(separate.recording(after: translatorOnly).translator, .crossArch)
        XCTAssertNil(separate.translator)
        XCTAssertNil(original.confirmed(after: graphicsOnly)?.translator)
        let changed = try XCTUnwrap(fallback.confirmed(after: fallback))
        XCTAssertEqual(changed.recording(after: translatorOnly).translator, .fex)
        let reused = Probe.Evidence(process: second, translator: nil, graphics: .gptk)
        XCTAssertNil(reused.recording(after: changed).translator)
    }

    func testMetalSharpUsesSignedARMRelease() throws {
        let variant = try XCTUnwrap(WineRuntimeVariant(rawValue: "metalSharp16ARM64"))
        XCTAssertTrue(variant.usesMetalSharp)
        XCTAssertTrue(variant.usesARM64Graphics)
        XCTAssertTrue(variant.isExperimental)
        XCTAssertEqual(variant.descriptor.archive.kind, .signedZip)
        XCTAssertEqual(variant.descriptor.archive.teamID, "TQK8H7V7RP")
        XCTAssertEqual(variant.descriptor.assetSize, 1_591_293_597)
        XCTAssertFalse(WineRuntimeVariant.wine1122ARM64.usesMetalSharp)
    }

    func testWineForge12SelectionAndRetiredVersions() throws {
        let variant = try XCTUnwrap(WineRuntimeVariant(rawValue: "wine120rc2X86_64"))
        XCTAssertTrue(WineRuntimeVariant.selectableCases.contains(variant))
        XCTAssertEqual(variant.runtimeTag, "wineforge-12.0-rc2-0.6.11")
        XCTAssertEqual(variant.descriptor.assetSize, 236586821)
        XCTAssertEqual(WineRuntimeVariant.stable, .wine1122X86_64)
        for id in ["wine1120X86_64", "wine1121X86_64", variant.rawValue] {
            let data = try JSONSerialization.data(withJSONObject: ["wineRuntimeVariant": id])
            let settings = try JSONDecoder().decode(AppData.self, from: data)
            XCTAssertEqual(settings.wineRuntimeVariant, id == variant.rawValue ? variant : .stable)
        }
    }

    func testLegacyZZZWineForgeSelectionMigratesToGlobalAndKeepsEffectiveDX12() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("AppData.json")
        let old = Data(#"""
            {"schemaVersion":4,"perGameSettings":{
              "ZenlessZoneZero":{"gameID":"ZenlessZoneZero","wineRuntimeVariant":"wine1122X86_64","graphicsBackend":"dxmt","useDirectX12":false},
              "GenshinImpact":{"gameID":"GenshinImpact","wineRuntimeVariant":"stable","graphicsBackend":"dxmt"}}
            }
            """#.utf8)
        try old.write(to: url)
        let store = PersistenceStore(baseURL: root)
        let migration = try await store.loadAppData()
        let loaded = try XCTUnwrap(migration.data)
        XCTAssertEqual(loaded.wineRuntimeVariant, .wine1122X86_64)
        XCTAssertEqual(loaded.perGameSettings["ZenlessZoneZero"]?.graphicsBackend, .gptk)
        XCTAssertEqual(loaded.perGameSettings["ZenlessZoneZero"]?.useDirectX12, true)
        XCTAssertEqual(loaded.perGameSettings["GenshinImpact"]?.graphicsBackend, .dxmt)
        let canonical = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(canonical["wineRuntimeVariant"] as? String, "wine1122X86_64")
        let games = try XCTUnwrap(canonical["perGameSettings"] as? [String: [String: Any]])
        XCTAssertNil(games["ZenlessZoneZero"]?["wineRuntimeVariant"])
        XCTAssertNil(games["GenshinImpact"]?["wineRuntimeVariant"])
    }

    func testRetiredARM64ChoiceAndUnknownValuesFallBackToStable() throws {
        let decoder = JSONDecoder()
        for oldVariant in ["wine1122ARM64", "unapproved"] {
            let old = Data("""
                {"perGameSettings":{"ZenlessZoneZero":{
                  "gameID":"ZenlessZoneZero","wineRuntimeVariant":"\(oldVariant)","graphicsBackend":"gptk",
                  "useDirectX12":false,"experimentalDirectX12":true,"experimentalMemorySaving":false}}}
                """.utf8)
            let migrated = try decoder.decode(AppData.self, from: old)
            XCTAssertEqual(migrated.wineRuntimeVariant, .stable)
            XCTAssertEqual(migrated.perGameSettings["ZenlessZoneZero"]?.graphicsBackend, .gptk)
            XCTAssertEqual(migrated.perGameSettings["ZenlessZoneZero"]?.useDirectX12, false)
        }

        let explicit = Data(#"""
            {"wineRuntimeVariant":"stable","perGameSettings":{"ZenlessZoneZero":{
              "gameID":"ZenlessZoneZero","wineRuntimeVariant":"wine1122X86_64","graphicsBackend":"dxmt"}}}
            """#.utf8)
        let migrated = try decoder.decode(AppData.self, from: explicit)
        XCTAssertEqual(migrated.wineRuntimeVariant, .stable)
        XCTAssertEqual(migrated.perGameSettings["ZenlessZoneZero"]?.graphicsBackend, .dxmt)
    }

    func testFirstRunWineVersionIsRestoredAndOnlyCommittedOnConfirmation() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let store = context.fixture.persistence
        let model = context.model
        let lastGame = GameType.honkaiStarRail.rawValue
        try await store.writeAppData(AppData(lastSelectedGame: lastGame, wineRuntimeVariant: .wine1122X86_64))
        try await model.loadFirstRunWineSelection()
        XCTAssertEqual(model.firstRunWineSelection, .wine1122X86_64)

        model.firstRunWineSelection = .stable
        try await model.loadFirstRunWineSelection()
        let draft = try await store.readAppData()
        XCTAssertEqual(draft.wineRuntimeVariant, .wine1122X86_64)
        XCTAssertEqual(draft.lastSelectedGame, lastGame)
        XCTAssertEqual(model.firstRunWineSelection, .stable)

        try await model.confirmFirstRunWineSelection()
        let confirmed = try await store.readAppData()
        XCTAssertEqual(confirmed.wineRuntimeVariant, .stable)
        XCTAssertEqual(confirmed.lastSelectedGame, lastGame)
        let tasks = await context.fixture.scheduler.allTaskSnapshots()
        XCTAssertFalse(tasks.contains { $0.type == .wineRuntimeSetup })
    }

    func testFirstRunWineWriteFailureKeepsDraftForRetry() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        try await model.loadFirstRunWineSelection()
        model.firstRunWineSelection = .wine1122X86_64
        let store = context.fixture.persistence
        await store.injectWriteFailure()

        do {
            try await model.confirmFirstRunWineSelection()
            XCTFail("A failed save must not authorize preparation of a different Wine version.")
        } catch {
            XCTAssertEqual(model.firstRunWineSelection, .wine1122X86_64)
            let saved = try await store.readAppData()
            XCTAssertEqual(saved.wineRuntimeVariant, .stable)
            XCTAssertNil(saved.lastSelectedGame)
            let tasks = await context.fixture.scheduler.allTaskSnapshots()
            XCTAssertFalse(tasks.contains { $0.type == .wineRuntimeSetup })
        }
        await store.clearWriteFailure()
        try await model.confirmFirstRunWineSelection()
        let saved = try await store.readAppData()
        XCTAssertEqual(saved.wineRuntimeVariant, .wine1122X86_64)
        XCTAssertNil(saved.lastSelectedGame)
    }

    func testCompatibilityPreferencesAreIndependent() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        let manager = context.fixture.wineManager
        let first = GameType.zenlessZoneZero.rawValue
        let second = GameType.petitPlanet.rawValue
        model.applyCompatibility(.steam, enabled: false, gameType: .zenlessZoneZero, for: first)
        model.applyCompatibility(.steam, enabled: true, gameType: .petitPlanet, for: second)
        model.applyCompatibilityDLLReplacement(false, for: first)
        model.applyDirectX12(true, for: first)
        XCTAssertEqual(model.compatibilityOverrides(for: first)[.steam], false)
        let edited = try await manager.graphicsLaunchSettings(for: first)
        XCTAssertEqual(edited.compatibilityOverrides[.steam], false)
        XCTAssertFalse(edited.compatibilityDLLReplacementEnabled)
        model.applyRecommendedCompatibility(for: first)
        let reset = try await manager.graphicsLaunchSettings(for: first)
        let other = try await manager.graphicsLaunchSettings(for: second)
        XCTAssertEqual(reset.compatibilityOverrides, .init())
        XCTAssertTrue(reset.compatibilityDLLReplacementEnabled)
        XCTAssertTrue(reset.useDirectX12)
        XCTAssertEqual(other.compatibilityOverrides[.steam], true)
    }

    func testGlobalWineEditAppliesToAllLaunchSnapshotsAndKeepsIndependentGraphics() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let fixture = context.fixture
        let model = context.model
        let zzz = GameType.zenlessZoneZero.rawValue
        let genshin = GameType.genshinImpact.rawValue
        let rail = GameType.honkaiStarRail.rawValue
        model.applyGraphicsBackend(.dxmt, for: genshin)
        model.applyGraphicsBackend(.gptk, for: rail)
        let gate = WineRuntimeSettingsGate()
        GraphicsSettingsPersistence.enqueue(store: fixture.persistence, gameID: nil) { await gate.wait() }
        model.applyWineRuntimeVariant(.wine1122X86_64)
        model.applyDirectX12(true, for: zzz)
        let selected: WineRuntimeVariant = WineRuntimeVariant.wine1122ARM64.isAvailable() ? .wine1122ARM64 : .stable
        model.applyWineRuntimeVariant(.wine1122ARM64)
        XCTAssertEqual(model.wineRuntimeVariant, selected)
        let launch = Task { try await fixture.wineManager.graphicsLaunchSettings(for: genshin) }
        await gate.release()
        let genshinSnapshot = try await launch.value
        let zzzSnapshot = try await fixture.wineManager.graphicsLaunchSettings(for: zzz)
        let railSnapshot = try await fixture.wineManager.graphicsLaunchSettings(for: rail)
        XCTAssertEqual(genshinSnapshot, GraphicsLaunchSettings(backend: .dxmt, runtimeVariant: selected))
        XCTAssertEqual(zzzSnapshot, GraphicsLaunchSettings(backend: .gptk, useDirectX12: true, runtimeVariant: selected))
        XCTAssertEqual(railSnapshot, GraphicsLaunchSettings(backend: .gptk, runtimeVariant: selected))

        await model.loadGraphicsSettings()
        XCTAssertEqual(model.wineRuntimeVariant, selected)
        model.applyWineRuntimeVariant(.stable)
        let stableSnapshot = try await fixture.wineManager.graphicsLaunchSettings(for: zzz)
        XCTAssertEqual(stableSnapshot, GraphicsLaunchSettings(backend: .gptk, useDirectX12: true))
        XCTAssertNil(model.errorMessage)
    }

    func testCompatibilityLaunchUsesStableGraphicsWithoutSavingOverrides() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let gameID = GameType.zenlessZoneZero.rawValue
        let otherGameID = GameType.genshinImpact.rawValue
        let lsfg = LSFGSettings(enabled: true)
        let environment = GameEnvironmentSettings(metalHUD: true, retinaMode: false, leftCommandIsCtrl: true,
                                                   dlssCompatibility: true)
        var data = try await context.fixture.persistence.readAppData()
        data.wineRuntimeVariant = .wine1122X86_64
        data.perGameSettings[gameID] = PerGameSettings(gameID: gameID, lsfg: lsfg, graphicsBackend: .gptk,
                                                      useDirectX12: true)
        data.gameEnvironmentSettings = environment
        try await context.fixture.persistence.writeAppData(data)

        let configuration = try XCTUnwrap(GameLaunchConfiguration(taskContext: GameLaunchConfiguration.compatibility.taskContext))
        let manager = context.fixture.wineManager
        let compatibility = try await configuration.graphicsSettings(for: gameID, using: manager)
        XCTAssertEqual(compatibility, GraphicsLaunchSettings(backend: .dxmt, useDirectX12: false, runtimeVariant: .stable))
        var expectedEnvironment = environment
        expectedEnvironment.dlssCompatibility = false
        XCTAssertEqual(configuration.environmentSettings(from: environment), expectedEnvironment)
        XCTAssertFalse(configuration.allowsLSFG(runtimeTag: WineVersionManager.fixedRuntimeTag, backend: .dxmt))

        let standard = try XCTUnwrap(GameLaunchConfiguration(taskContext: [:]))
        let ordinary = try await standard.graphicsSettings(for: gameID, using: manager)
        let other = try await standard.graphicsSettings(for: otherGameID, using: manager)
        XCTAssertEqual(ordinary, GraphicsLaunchSettings(backend: .gptk, useDirectX12: true, runtimeVariant: .wine1122X86_64))
        XCTAssertEqual(other, GraphicsLaunchSettings(backend: .dxmt, runtimeVariant: .wine1122X86_64))
        let saved = try await context.fixture.persistence.readAppData()
        XCTAssertEqual(saved.gameEnvironmentSettings, environment)
        XCTAssertEqual(saved.perGameSettings[gameID]?.lsfg, lsfg)
        XCTAssertNil(GameLaunchConfiguration(taskContext: ["launchConfiguration": "unknown"]))
    }

    func testWineRowsNotifyOnInstallSelectionAndRemoval() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        let manager = context.fixture.wineManager
        let support = await manager.fileSystemRepository.appSupportDirectory()
        let arm = WineRuntimeVariant.wine1122ARM64
        let binary = arm.descriptor.sourceRoot(support: support).appendingPathComponent("bin/wine")
        func observeRows() -> ObservationFlag {
            let flag = ObservationFlag()
            withObservationTracking {
                _ = model.wineVersionRows
            } onChange: { flag.mark() }
            return flag
        }
        func row() throws -> WineVersionInfo {
            try XCTUnwrap(model.wineVersionRows.first { $0.tagName == arm.runtimeTag })
        }

        await model.refreshWineVersionList()
        let original = try row()
        XCTAssertEqual(original.name, arm.descriptor.displayName)
        XCTAssertTrue(arm.isExperimental)
        XCTAssertFalse(original.isSelected)
        XCTAssertFalse(original.isDownloaded)
        let installed = observeRows()
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        await manager.markExperimentalRuntimeInstalled(tagName: arm.runtimeTag)
        await model.refreshWineState()
        XCTAssertTrue(try row().isDownloaded)
        XCTAssertEqual(try row().id, original.id)
        XCTAssertTrue(installed.isSet, "Installation must invalidate the visible list")

        if arm.isAvailable() {
            let selected = observeRows()
            model.applyWineRuntimeVariant(arm)
            XCTAssertTrue(try row().isSelected)
            XCTAssertTrue(selected.isSet, "Switching versions must invalidate the visible list")
            await model.waitForGraphicsSettingsSave()
        }
        let removed = observeRows()
        await model.deleteWineVersion(arm.runtimeTag)
        XCTAssertFalse(try row().isDownloaded)
        XCTAssertTrue(removed.isSet, "Removal must invalidate the visible list")
    }

    private func makeWineRuntimeSettingsFixture() async throws -> (root: URL, fixture: SchedulerFixture, model: SettingsViewModel) {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let store = PersistenceStore(baseURL: root.appendingPathComponent("persistence"))
        try await store.writeAppData(AppData())
        let fixture = try await makeScheduler(store: store)
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root.appendingPathComponent("support")),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        return (root, fixture, model)
    }
}

@MainActor extension MiPlayCoreTests {
    private func makeManagedGeneration(support: URL, key: String, generation: String, gameID: String,
                                       tag: String, current: Bool, experimental: Bool = false) throws {
        let gameDirectory = experimental
            ? support.appendingPathComponent("WineExperiments/\(tag)/e/\(key)", isDirectory: true)
            : support.appendingPathComponent("WineEnvironments/\(key)", isDirectory: true)
        let generationURL = gameDirectory
            .appendingPathComponent(experimental ? "g" : "generations", isDirectory: true)
            .appendingPathComponent(generation, isDirectory: true)
        let prefix = generationURL.appendingPathComponent("prefix", isDirectory: true)
        try FileManager.default.createDirectory(
            at: prefix.appendingPathComponent("drive_c/windows", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: generationURL.appendingPathComponent("runtime/bin", isDirectory: true), withIntermediateDirectories: true)
        let manifest = WineGameEnvironmentStorage.Manifest(
            schema: 1, gameID: gameID, tag: tag, sourceFingerprint: "fp", sourceStamp: "stamp", wineSHA256: "hash")
        try JSONEncoder().encode(manifest).write(to: generationURL.appendingPathComponent("environment.json"))
        if current {
            let selection = WineGameEnvironmentStorage.Selection(generation: generation)
            try JSONEncoder().encode(selection).write(to: gameDirectory.appendingPathComponent("current.json"))
        }
    }

    private func addDisposableCache(to prefix: URL, name: String) throws {
        try FileManager.default.createDirectory(
            at: prefix.appendingPathComponent("drive_c/users/stevetan/AppData/Local/\(name)", isDirectory: true),
            withIntermediateDirectories: true)
    }

    func testMaintenanceRemovesRetiredOrphanAndSupersededGenerations() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let stableTag = WineVersionManager.fixedRuntimeTag
        let gameKey = WineGameEnvironmentStorage.key("GameA")
        let orphanKey = WineGameEnvironmentStorage.key("RemovedGame")
        try makeManagedGeneration(support: support, key: gameKey,
                                  generation: "11111111-1111-1111-1111-111111111111",
                                  gameID: "GameA", tag: stableTag, current: true)
        try makeManagedGeneration(support: support, key: gameKey,
                                  generation: "22222222-2222-2222-2222-222222222222",
                                  gameID: "GameA", tag: stableTag, current: false)
        try makeManagedGeneration(support: support, key: orphanKey,
                                  generation: "33333333-3333-3333-3333-333333333333",
                                  gameID: "RemovedGame", tag: stableTag, current: true)
        // The selectable ARM runtime must survive maintenance.
        let armTag = WineRuntimeVariant.wine1122ARM64.runtimeTag
        XCTAssertTrue(WineRuntimeVariant.selectableCases.contains { $0.runtimeTag == armTag })
        let armKey = String(WineGameEnvironmentStorage.key("GameA").prefix(16))
        try makeManagedGeneration(support: support, key: armKey,
                                  generation: "44444444-4444-4444-4444-444444444444",
                                  gameID: "GameA", tag: armTag, current: true, experimental: true)
        // Disposable caches in the retained stable prefix.
        let retainedPrefix = support.appendingPathComponent(
            "WineEnvironments/\(gameKey)/generations/11111111-1111-1111-1111-111111111111/prefix",
            isDirectory: true)
        for name in ["Temp", "fex-emu", "D3DSCache"] { try addDisposableCache(to: retainedPrefix, name: name) }
        XCTAssertEqual(WineEnvironmentMaintenance.disposableCaches(inPrefix: retainedPrefix).count, 2)

        let provider = WineRuntimeProvider(
            processManager: ProcessManager(),
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support))
        await provider.maintainEnvironmentStorage(knownGameIDs: ["GameA"], busyGameIDs: [])

        XCTAssertTrue(FileManager.default.fileExists(
            atPath: support.appendingPathComponent("WineEnvironments/\(gameKey)").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: support.appendingPathComponent(
                "WineEnvironments/\(gameKey)/generations/11111111-1111-1111-1111-111111111111").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: support.appendingPathComponent(
                "WineEnvironments/\(gameKey)/generations/22222222-2222-2222-2222-222222222222").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: support.appendingPathComponent("WineEnvironments/\(orphanKey)").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: support.appendingPathComponent("WineExperiments/\(armTag)").path))
        XCTAssertTrue(WineEnvironmentMaintenance.disposableCaches(inPrefix: retainedPrefix).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedPrefix.appendingPathComponent("drive_c/users/stevetan/AppData/Local/Temp").path))
        try WineEnvironmentMaintenance.ensureCXTemp(inPrefix: retainedPrefix)
        try WineEnvironmentMaintenance.ensureCXTemp(inPrefix: retainedPrefix)
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: retainedPrefix.appendingPathComponent("drive_c/users/crossover/AppData/Local/Temp").path))
    }

    func testMaintenanceKeepsBusyEnvironments() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let orphanKey = WineGameEnvironmentStorage.key("RemovedGame")
        try makeManagedGeneration(support: support, key: orphanKey,
                                  generation: "55555555-5555-5555-5555-555555555555",
                                  gameID: "RemovedGame", tag: WineVersionManager.fixedRuntimeTag, current: true)
        let provider = WineRuntimeProvider(
            processManager: ProcessManager(),
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support))
        await provider.maintainEnvironmentStorage(knownGameIDs: [], busyGameIDs: ["RemovedGame"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: support.appendingPathComponent("WineEnvironments/\(orphanKey)").path))
    }

    func testPruneDiagnosticsKeepsNewestCorruptAndCanonicalFiles() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(baseURL: root)
        try Data("canonical".utf8).write(to: root.appendingPathComponent("AppData.json"))
        try Data("backup".utf8).write(to: root.appendingPathComponent("AppData.json.bak"))
        let old = root.appendingPathComponent("AppData.corrupt.\(UUID().uuidString).json")
        let new = root.appendingPathComponent("AppData.corrupt.\(UUID().uuidString).json")
        try Data("old".utf8).write(to: old)
        try Data("new".utf8).write(to: new)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)],
                                              ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)],
                                              ofItemAtPath: new.path)
        let temporary = root.appendingPathComponent("AppData.\(UUID().uuidString).tmp")
        try Data("tmp".utf8).write(to: temporary)

        let removed = await store.pruneDiagnostics()

        XCTAssertGreaterThanOrEqual(removed, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("AppData.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("AppData.json.bak").path))
    }
}

@MainActor extension MiPlayCoreTests {
    func testLegacyMigrationRemovesCrossOverArtifactsAndStaleExperimentalLayout() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let fixedTag = WineVersionManager.fixedRuntimeTag
        let legacyTag = "wine-crossover-11.0-1-signed"
        let legacyKey = WineGameEnvironmentStorage.key("GameA")
        let fixedKey = WineGameEnvironmentStorage.key("GameB")
        try makeManagedGeneration(support: support, key: legacyKey,
                                  generation: "11111111-1111-1111-1111-111111111111",
                                  gameID: "GameA", tag: legacyTag, current: true)
        try makeManagedGeneration(support: support, key: fixedKey,
                                  generation: "22222222-2222-2222-2222-222222222222",
                                  gameID: "GameB", tag: fixedTag, current: true)
        try fm.createDirectory(at: support.appendingPathComponent("WineVersions/\(legacyTag)/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: support.appendingPathComponent("WineVersions/.staging"), withIntermediateDirectories: true)
        try fm.createDirectory(at: support.appendingPathComponent("WineExperiments/\(fixedTag)/e/deadbeef01234567"), withIntermediateDirectories: true)
        try fm.createDirectory(at: support.appendingPathComponent("WinePrefixes/shared/drive_c"), withIntermediateDirectories: true)

        let provider = WineRuntimeProvider(processManager: ProcessManager(),
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support))
        await provider.migrateLegacyWineStorage(retainedTags: [fixedTag], resetSharedPrefix: true)

        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("WineEnvironments/\(legacyKey)").path))
        XCTAssertTrue(fm.fileExists(atPath: support.appendingPathComponent("WineEnvironments/\(fixedKey)").path))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("WineVersions/\(legacyTag)").path))
        XCTAssertTrue(fm.fileExists(atPath: support.appendingPathComponent("WineVersions/.staging").path))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("WineExperiments/\(fixedTag)").path))
        XCTAssertFalse(fm.fileExists(atPath: support.appendingPathComponent("WinePrefixes/shared").path))
    }
}


@MainActor extension MiPlayCoreTests {
    func testARMGenshinRespectsCompatibilityDLLToggle() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let gameID = GameType.genshinImpact.rawValue
        for enabled in [true, false] {
            try await context.fixture.persistence.updateAppData {
                $0.wineRuntimeVariant = .wine1122ARM64
                $0.perGameSettings[gameID] = PerGameSettings(gameID: gameID, compatibilityDLLReplacementEnabled: enabled)
            }
            let settings = try await GameLaunchConfiguration.standard.graphicsSettings(for: gameID, using: context.fixture.wineManager)
            XCTAssertEqual(settings.runtimeVariant, .wine1122ARM64)
            XCTAssertEqual(settings.compatibilityDLLReplacementEnabled, enabled)
        }
    }
}

@MainActor extension MiPlayCoreTests {
    func testFEXIsOptInAndScopedToOneGame() async throws {
        let context = try await makeWineRuntimeSettingsFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let id = GameType.genshinImpact.rawValue
        let model = context.model
        XCTAssertFalse(LaunchCompatibilityEnvironment.profile(for: .genshinImpact).useFEX)
        model.applyCompatibility(.fex, enabled: true, gameType: .genshinImpact, for: id)
        let settings = try await context.fixture.wineManager.graphicsLaunchSettings(for: id)
        XCTAssertEqual(settings.compatibilityOverrides[.fex], true)
        model.applyCompatibility(.steam, enabled: false, gameType: .genshinImpact, for: id)
        model.applyRecommendedCompatibility(for: id)
        await model.waitForGraphicsSettingsSave()
        await model.loadGraphicsSettings()
        XCTAssertEqual(model.compatibilityOverrides(for: id)[.fex], true)
        XCTAssertNil(model.compatibilityOverrides(for: id)[.steam])
        try await context.fixture.persistence.updateAppData { $0.wineRuntimeVariant = .wine1122ARM64 }
        let launch = try await GameLaunchConfiguration.standard.graphicsSettings(for: id, using: context.fixture.wineManager)
        XCTAssertEqual(launch.runtimeVariant, .wine1122ARM64)
        XCTAssertTrue(LaunchCompatibilityEnvironment.profile(for: .genshinImpact, overrides: launch.compatibilityOverrides).useFEX)
        let other = try await context.fixture.wineManager.graphicsLaunchSettings(for: GameType.zenlessZoneZero.rawValue)
        XCTAssertNil(other.compatibilityOverrides[.fex])
        model.applyCompatibility(.fex, enabled: false, gameType: .genshinImpact, for: id)
        let reset = try await context.fixture.wineManager.graphicsLaunchSettings(for: id)
        XCTAssertNil(reset.compatibilityOverrides[.fex])
    }
}

final class ARMWindowDeploymentTests: XCTestCase {
    func testARMReplacementRejectsCorruptionAndWrongModuleBeforePublication() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("kernelbase.dll")
        let staged = root.appendingPathComponent("staged")
        try Data("wrong ABI".utf8).write(to: source)
        XCTAssertThrowsError(try ARMModuleManifest.copyVerified(source, as: "kernelbase.dll", to: staged))
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
        let link = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try ARMModuleManifest.copyVerified(link, as: "kernelbase.dll", to: staged))
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
        XCTAssertThrowsError(try ARMModuleManifest.copyVerified(source, as: "unknown.dll", to: staged))
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
    }

    func testCXPreviewDriverRecovery() throws {
        let fm = FileManager.default
        let generation = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: generation) }
        let runtime = generation.appendingPathComponent("runtime")
        let prefix = generation.appendingPathComponent("prefix")
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let stock = project.appendingPathComponent("build/CXPreview-20261211-ARM64-local")
        try XCTSkipUnless(fm.fileExists(atPath: stock.path), "Requires local CrossOver Preview runtime")
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let pad = assets.appendingPathComponent("wine-dualsense/cxpreview-1123-arm64")
        let adapter = assets.appendingPathComponent("wine-window/arm64/winemac.so")
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        let tag = "cxpreview-1123-arm64"
        let owner: [String:Any] = ["schema":1,"tag":tag,"runtimePath":runtime.path]
        try JSONSerialization.data(withJSONObject: owner).write(to: prefix.appendingPathComponent(".miplay-experimental-prefix.json"))
        var originals: [URL: Data] = [:]
        for name in ["winebus.so", "winecoreaudio.so", "winebus.sys", "dinput8.dll", "mmdevapi.dll", "winemac.so"] {
            let path = "lib/wine/" + (name.hasSuffix(".so") ? "aarch64-unix/" : "aarch64-windows/") + name
            let target = runtime.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: stock.appendingPathComponent(path), to: target)
            originals[target] = try Data(contentsOf: target)
        }
        let drivers = ARMModuleDeployment.cxDualSense
        let wrong = assets.appendingPathComponent("wine-dualsense/metalsharp-16-arm64")
        XCTAssertThrowsError(try drivers.stage(runtime: runtime, prefix: prefix, assets: wrong))
        for _ in 0..<2 {
            try ARMWindowDeployment.stage(runtime: runtime, prefix: prefix, adapter: adapter)
            let count = try drivers.stage(runtime: runtime, prefix: prefix, assets: pad)
            XCTAssertEqual(count, 5)
            for (target, original) in originals {
                let staged = try Data(contentsOf: target)
                XCTAssertNotEqual(staged, original)
            }
            try drivers.recover(runtime: runtime, prefix: prefix)
            try ARMWindowDeployment.recover(runtime: runtime, prefix: prefix)
            for (target, original) in originals {
                let restored = try Data(contentsOf: target)
                XCTAssertEqual(restored, original)
            }
        }
    }

    func testPrivateGenerationRecovery() throws {
        let fm = FileManager.default
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let stock = project.appendingPathComponent("build/ArmMS16/signed/lib/wine/aarch64-unix/winemac.so")
        try XCTSkipUnless(fm.fileExists(atPath: stock.path), "Requires the verified MetalSharp distribution")
        let adapter = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
            .appendingPathComponent("wine-window/arm64/winemac.so")
        let generation = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: generation) }
        let runtime = generation.appendingPathComponent("runtime")
        let prefix = generation.appendingPathComponent("prefix")
        let directory = runtime.appendingPathComponent("MetalSharp-Wine.app/Contents/lib/wine/aarch64-unix")
        let driver = directory.appendingPathComponent("winemac.so")
        let backup = directory.appendingPathComponent("miplay-original.so")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: runtime.appendingPathComponent("lib").path,
                                  withDestinationPath: "MetalSharp-Wine.app/Contents/lib")
        try fm.copyItem(at: stock, to: driver)
        XCTAssertThrowsError(try ARMWindowDeployment.stage(runtime: runtime, prefix: prefix, adapter: adapter))
        let owner: [String: Any] = ["schema": 1, "tag": "metalsharp-16-arm64", "runtimePath": runtime.path]
        try JSONSerialization.data(withJSONObject: owner).write(to: prefix.appendingPathComponent(".miplay-experimental-prefix.json"))
        let root = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let windows = directory.deletingLastPathComponent().appendingPathComponent("aarch64-windows")
        try fm.createDirectory(at: windows, withIntermediateDirectories: false)
        var originals: [URL: Data] = [:]
        for name in ["winebus.so", "winecoreaudio.so", "winebus.sys", "dinput8.dll", "mmdevapi.dll", "kernelbase.dll"] {
            let target = (name.hasSuffix(".so") ? directory : windows).appendingPathComponent(name)
            let source = stock.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(target.deletingLastPathComponent().lastPathComponent).appendingPathComponent(name)
            try fm.copyItem(at: source, to: target)
            originals[target] = try Data(contentsOf: source)
        }
        let pad = root.appendingPathComponent("wine-dualsense/metalsharp-16-arm64")
        let browser = root.appendingPathComponent("wine-window/metalsharp-16-arm64")
        XCTAssertThrowsError(try ARMModuleDeployment.dualSense.stage(runtime: runtime, prefix: prefix, assets: browser))
        let corrupt = generation.appendingPathComponent("corrupt")
        try fm.copyItem(at: pad, to: corrupt)
        try Data([1, 2, 3]).write(to: corrupt.appendingPathComponent("winebus.sys"))
        XCTAssertThrowsError(try ARMModuleDeployment.dualSense.stage(runtime: runtime, prefix: prefix, assets: corrupt))
        XCTAssertFalse(fm.fileExists(atPath: prefix.appendingPathComponent(".miplay-arm-dualsense").path))
        XCTAssertThrowsError(try ARMWindowDeployment.stage(runtime: runtime, prefix: prefix,
                                                           adapter: pad.appendingPathComponent("winebus.so")))
        XCTAssertFalse(fm.fileExists(atPath: backup.path))
        for (url, data) in originals { XCTAssertEqual(try Data(contentsOf: url), data) }
        XCTAssertEqual(try ARMModuleDeployment.dualSense.stage(runtime: runtime, prefix: prefix, assets: pad), 5)
        XCTAssertEqual(try ARMModuleDeployment.browser.stage(runtime: runtime, prefix: prefix, assets: browser), 1)
        for (url, data) in originals { XCTAssertNotEqual(try Data(contentsOf: url), data) }
        try ARMWindowDeployment.stage(runtime: runtime, prefix: prefix, adapter: adapter)
        XCTAssertEqual(try Data(contentsOf: driver), try Data(contentsOf: adapter))
        XCTAssertEqual(try Data(contentsOf: backup), try Data(contentsOf: stock))
        XCTAssertThrowsError(try ARMWindowDeployment.stage(runtime: runtime, prefix: prefix, adapter: adapter))
        try Data("damaged".utf8).write(to: backup)
        XCTAssertThrowsError(try ARMWindowDeployment.recover(runtime: runtime, prefix: prefix))
        XCTAssertEqual(try Data(contentsOf: driver), try Data(contentsOf: adapter))
        try Data(contentsOf: stock).write(to: backup)

        // A single damaged backup must block the entire group, even if it
        // happens to be the last one visited in a dictionary traversal.
        let journal = prefix.appendingPathComponent(".miplay-arm-dualsense")
        let originalBus = journal.appendingPathComponent("winebus.sys")
        let savedBus = try Data(contentsOf: originalBus)
        try Data("damaged".utf8).write(to: originalBus)
        XCTAssertThrowsError(try ARMModuleDeployment.dualSense.recover(runtime: runtime, prefix: prefix))
        for (url, data) in originals { XCTAssertNotEqual(try Data(contentsOf: url), data) }
        try savedBus.write(to: originalBus)

        // Simulate both interruption midway through publication and a
        // journal written by a prior version without a pending directory.
        let bus = windows.appendingPathComponent("winebus.sys")
        try fm.moveItem(at: bus, to: journal.appendingPathComponent("pending/winebus.sys"))
        try savedBus.write(to: bus)
        try fm.removeItem(at: prefix.appendingPathComponent(".miplay-arm-browser/pending"))
        try GraphicsRuntimeDeployment.recoverPending(runtimeRootURL: runtime, prefixURL: prefix)
        try GraphicsRuntimeDeployment.recoverPending(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: driver), try Data(contentsOf: stock))
        for (url, data) in originals { XCTAssertEqual(try Data(contentsOf: url), data) }
        XCTAssertFalse(fm.fileExists(atPath: backup.path))
        XCTAssertFalse(fm.fileExists(atPath: journal.path))
        XCTAssertFalse(fm.fileExists(atPath: prefix.appendingPathComponent(".miplay-arm-browser").path))
        try Data("foreign".utf8).write(to: driver)
        XCTAssertThrowsError(try ARMWindowDeployment.stage(runtime: runtime, prefix: prefix, adapter: adapter))
    }
}
