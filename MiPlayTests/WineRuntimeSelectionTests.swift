import XCTest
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
        model.applyWineRuntimeVariant(.wine1122ARM64)
        XCTAssertEqual(model.wineRuntimeVariant, .wine1122X86_64)
        let launch = Task { try await fixture.wineManager.graphicsLaunchSettings(for: genshin) }
        await gate.release()
        let genshinSnapshot = try await launch.value
        let zzzSnapshot = try await fixture.wineManager.graphicsLaunchSettings(for: zzz)
        let railSnapshot = try await fixture.wineManager.graphicsLaunchSettings(for: rail)
        XCTAssertEqual(genshinSnapshot, GraphicsLaunchSettings(backend: .dxmt, runtimeVariant: .wine1122X86_64))
        XCTAssertEqual(zzzSnapshot, GraphicsLaunchSettings(backend: .gptk, useDirectX12: true, runtimeVariant: .wine1122X86_64))
        XCTAssertEqual(railSnapshot, GraphicsLaunchSettings(backend: .gptk, runtimeVariant: .wine1122X86_64))

        await model.loadGraphicsSettings()
        XCTAssertEqual(model.wineRuntimeVariant, .wine1122X86_64)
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
        let environment = GameEnvironmentSettings(metalHUD: true, retinaMode: false, leftCommandIsCtrl: true,
                                                   dlssCompatibility: true)
        var data = try await context.fixture.persistence.readAppData()
        data.wineRuntimeVariant = .wine1122X86_64
        data.perGameSettings[gameID] = PerGameSettings(gameID: gameID, graphicsBackend: .gptk, useDirectX12: true)
        data.gameEnvironmentSettings = environment
        try await context.fixture.persistence.writeAppData(data)

        let configuration = try XCTUnwrap(GameLaunchConfiguration(taskContext: GameLaunchConfiguration.compatibility.taskContext))
        let manager = context.fixture.wineManager
        let compatibility = try await configuration.graphicsSettings(for: gameID, using: manager)
        XCTAssertEqual(compatibility, GraphicsLaunchSettings(backend: .dxmt, useDirectX12: false, runtimeVariant: .stable))
        var expectedEnvironment = environment
        expectedEnvironment.dlssCompatibility = false
        XCTAssertEqual(configuration.environmentSettings(from: environment), expectedEnvironment)

        let standard = try XCTUnwrap(GameLaunchConfiguration(taskContext: [:]))
        let ordinary = try await standard.graphicsSettings(for: gameID, using: manager)
        let other = try await standard.graphicsSettings(for: otherGameID, using: manager)
        XCTAssertEqual(ordinary, GraphicsLaunchSettings(backend: .gptk, useDirectX12: true, runtimeVariant: .wine1122X86_64))
        XCTAssertEqual(other, GraphicsLaunchSettings(backend: .dxmt, runtimeVariant: .wine1122X86_64))
        let saved = try await context.fixture.persistence.readAppData()
        XCTAssertEqual(saved.gameEnvironmentSettings, environment)
        XCTAssertEqual(saved.wineRuntimeVariant, .wine1122X86_64)
        XCTAssertEqual(saved.perGameSettings[gameID]?.graphicsBackend, .gptk)
        XCTAssertEqual(saved.perGameSettings[gameID]?.useDirectX12, true)
        XCTAssertNil(GameLaunchConfiguration(taskContext: ["launchConfiguration": "unknown"]))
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
