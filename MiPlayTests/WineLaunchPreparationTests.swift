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
    func testGenshinPreparationDrainsWithoutStartingRegistryUtilities() async throws {
        let events = try await recordedLaunchPreparation(for: .genshinImpact)
        XCTAssertEqual(events, ["drain", "stage", "launch"])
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

    private func recordedLaunchPreparation(for gameType: GameType) async throws -> [String] {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try makePreparationWineRecorder(at: root)
        let record = root.appendingPathComponent("calls")
        let utilityServer = root.appendingPathComponent("utility-server")
        // Simulate the server already started by prepareGamePrefix/wineboot.
        try Data().write(to: utilityServer)
        try await GameLaunchPreparation.prepareRegistryAndDrainPrefix(
            gameType: gameType, wineBinary: binary.path, prefix: root.path,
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
