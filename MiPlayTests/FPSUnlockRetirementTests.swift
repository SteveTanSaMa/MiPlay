import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    private var legacyEnabledFPSUnlockData: Data {
        Data(#"""
        {
          "schemaVersion": 4,
          "gameEnvironmentSettings": {
            "metalHUD": true,
            "fpsUnlock": true,
            "retinaMode": false,
            "leftCommandIsCtrl": true,
            "dlssCompatibility": true
          },
          "performanceOptions": {
            "GenshinImpact": [
              {"id": "fps_unlock", "isEnabled": true, "value": "120"},
              {"id": "metal_hud", "isEnabled": true},
              {"id": "future_graphics_option", "isEnabled": false, "value": "keep-exact-value"}
            ],
            "HonkaiStarRail": [{"id": "fps_unlock", "isEnabled": true}]
          },
          "perGameSettings": {
            "GenshinImpact": {
              "gameID": "GenshinImpact",
              "lsfg": {"enabled": true, "multiplier": 2, "targetFPS": 120}
            }
          }
        }
        """#.utf8)
    }

    func testRetiredFPSUnlockLegacySettingsRoundTripPreservesOtherOptions() throws {
        let data = try JSONDecoder().decode(AppData.self, from: legacyEnabledFPSUnlockData)
        let settings = data.gameEnvironmentSettings
        XCTAssertTrue(settings.metalHUD)
        XCTAssertFalse(settings.retinaMode)
        XCTAssertTrue(settings.leftCommandIsCtrl)
        XCTAssertTrue(settings.dlssCompatibility)
        XCTAssertEqual(settings.environmentVariables, ["MTL_HUD_ENABLED": "1"])
        XCTAssertEqual(settings.registryValues["RetinaMode"], "n")
        XCTAssertEqual(settings.registryValues["LeftCommandIsCtrl"], "y")
        XCTAssertEqual(data.perGameSettings[GameType.genshinImpact.rawValue]?.lsfg,
                       LSFGSettings(enabled: true, multiplier: 2, targetFPS: 120))
        XCTAssertFalse(data.performanceOptions.values.flatMap { $0 }.contains { $0.id == "fps_unlock" })

        let encoded = try JSONEncoder().encode(data)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let encodedSettings = try XCTUnwrap(object["gameEnvironmentSettings"] as? [String: Any])
        XCTAssertNil(encodedSettings["fpsUnlock"])
        let options = try XCTUnwrap(object["performanceOptions"] as? [String: [[String: Any]]])
        XCTAssertFalse(options.values.flatMap { $0 }.contains { $0["id"] as? String == "fps_unlock" })

        let roundTrip = try JSONDecoder().decode(AppData.self, from: encoded)
        XCTAssertEqual(roundTrip.gameEnvironmentSettings, settings)
        let retained = try XCTUnwrap(roundTrip.performanceOptions[GameType.genshinImpact.rawValue])
        XCTAssertEqual(retained.map(\.id), ["metal_hud", "future_graphics_option"])
        XCTAssertTrue(retained[0].isEnabled)
        XCTAssertFalse(retained[1].isEnabled)
        XCTAssertEqual(retained[1].value, "keep-exact-value")
    }

    func testRetiredFPSUnlockCannotBeWrittenBackThroughPersistence() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(baseURL: root)
        var data = AppData()
        // Exercise the write boundary even if a caller inserts an old DTO
        // directly into the mutable snapshot, bypassing decode normalization.
        data.performanceOptions[GameType.genshinImpact.rawValue] = [
            PerformanceOptionDTO(id: "fps_unlock", isEnabled: true, value: "120"),
            PerformanceOptionDTO(id: "future_graphics_option", isEnabled: true, value: "preserved")
        ]
        try await store.writeAppData(data)
        let raw = try Data(contentsOf: root.appendingPathComponent("AppData.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let options = try XCTUnwrap(object["performanceOptions"] as? [String: [[String: Any]]])
        let stored = try XCTUnwrap(options[GameType.genshinImpact.rawValue])
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0]["id"] as? String, "future_graphics_option")
        XCTAssertEqual(stored[0]["isEnabled"] as? Bool, true)
        XCTAssertEqual(stored[0]["value"] as? String, "preserved")
    }

    func testRetiredFPSUnlockCannotBeEnabledOrLaunchedFromLegacyData() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try legacyEnabledFPSUnlockData.write(to: root.appendingPathComponent("AppData.json"))
        let store = PersistenceStore(baseURL: root)
        let manager = PerformanceOptionManager(
            persistenceStore: store,
            logWriter: LogWriter(fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root))
        )
        await manager.loadOptions()

        for game in [GameType.genshinImpact, .honkaiStarRail] {
            XCTAssertNil(manager.getOption(gameId: game.rawValue, optionId: "fps_unlock"))
            XCTAssertFalse(manager.getOptions(for: game.rawValue).contains { $0.id == "fps_unlock" })
            XCTAssertTrue(manager.getOptionsForLaunch(gameId: game.rawValue).isEmpty)
            do {
                try await manager.setOption(gameId: game.rawValue, optionId: "fps_unlock", enabled: true)
                XCTFail("Removed option should be rejected for \(game.rawValue)")
            } catch PerformanceOptionManager.OptionError.optionNotFound(let id) {
                XCTAssertEqual(id, "fps_unlock")
            }
        }
        XCTAssertEqual(manager.getOption(gameId: GameType.genshinImpact.rawValue, optionId: "metal_hud")?.isEnabled, true)
        let retained = try await store.readAppData()
        XCTAssertEqual(retained.gameEnvironmentSettings.environmentVariables, ["MTL_HUD_ENABLED": "1"])
    }
}
