// Source: 用户反馈（2026-10-06）— 启动耗时 / 强制退出菜单命名 / 随机退出 / 图标
//
// 覆盖本轮修复中最容易回归的纯逻辑：
// - 搁置的性能选项（MetalFX 空间缩放）不再进入启动环境；
// - RetinaMode 注册表探测（跳过重复 `wine reg add`）；
// - 传给游戏的环境不再包含 Xcode 注入的 Metal 调试变量；
// - 原神直启 + 云平台参数（强制退出菜单只出现游戏自身）；
// - staging 跳过未变化的重复拷贝；
// - 官方图标的区服判定。
import CryptoKit
import Darwin
import XCTest
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    func testGameMemoryDiagnosticsCreatesPrivateAutomaticSessionsPerGame() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let first = try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
            sessionID: id, graphics: .init(backend: .gptk, useDirectX12: true))
        let other = try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .genshinImpact,
            sessionID: id, graphics: .init())
        XCTAssertNotEqual(first.directoryURL, other.directoryURL)
        XCTAssertEqual(first.environment["MIPLAY_MEMORY_DIRECTORY"], first.directoryURL.path)
        XCTAssertEqual(first.environment["MIPLAY_MEMORY_SESSION"], id.uuidString)
        XCTAssertEqual(first.environment["MIPLAY_MEMORY_GAME_ID"], "ZenlessZoneZero")
        XCTAssertEqual(first.environment["MIPLAY_MEMORY_BACKEND"], "gptk")
        XCTAssertEqual(first.environment["MIPLAY_MEMORY_DX12"], "1")
        XCTAssertEqual(first.environment["MIPLAY_MEMORY_AUTOMATIC"], "1")
        XCTAssertEqual(other.environment["MIPLAY_MEMORY_DX12"], "0")
        XCTAssertNil(first.environment["MIPLAY_MEMORY_EXPERIMENT"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.directoryURL.appendingPathComponent("relief.request").path))
        let manifestURL = first.directoryURL.appendingPathComponent("launch.json")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        XCTAssertEqual(manifest["schemaVersion"] as? Int, 1)
        XCTAssertEqual(manifest["sessionID"] as? String, id.uuidString)
        XCTAssertEqual(manifest["useDirectX12"] as? Bool, true)
        XCTAssertEqual(manifest["automaticMemoryRelief"] as? Bool, true)
        for (url, permissions) in [(first.directoryURL, 0o700), (manifestURL, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, permissions)
        }
        XCTAssertThrowsError(try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
            sessionID: id, graphics: .init()), "An existing session must never be reused or overwrite evidence")
    }

    func testGameMemoryDiagnosticsCanExplicitlyPrepareObservationOnly() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
            sessionID: UUID(), graphics: .init(), automaticRelief: false)
        XCTAssertFalse(session.automaticRelief)
        XCTAssertEqual(session.environment["MIPLAY_MEMORY_AUTOMATIC"], "0")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: session.directoryURL.appendingPathComponent("launch.json"))) as? [String: Any])
        XCTAssertEqual(json["automaticMemoryRelief"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.directoryURL.appendingPathComponent("relief.request").path))
    }

    func testGameMemoryDiagnosticsRejectsRedirectedOrPublicDiagnosticsDirectory() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let diagnostics = root.appendingPathComponent("Diagnostics")
        try FileManager.default.createSymbolicLink(at: diagnostics, withDestinationURL: outside)
        XCTAssertThrowsError(try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
            sessionID: UUID(), graphics: .init()))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        try FileManager.default.removeItem(at: diagnostics)
        try FileManager.default.createDirectory(at: diagnostics, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: diagnostics.path)
        XCTAssertThrowsError(try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
            sessionID: UUID(), graphics: .init()))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: diagnostics.path).isEmpty)
    }

    func testGameMemoryDiagnosticsRetainsActiveSessionAndBoundsInactiveHistory() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = Date(timeIntervalSince1970: 1_000)
        let active = try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
            sessionID: UUID(), graphics: .init(), now: base)
        let lock = open(active.directoryURL.appendingPathComponent("session.lock").path,
                        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        guard lock >= 0 else { return }
        defer { flock(lock, LOCK_UN); close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        let other = try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .genshinImpact,
            sessionID: UUID(), graphics: .init(), now: base)
        var sessions: [GameMemoryDiagnostics.Session] = []
        for offset in 1...9 {
            sessions.append(try GameMemoryDiagnostics.prepare(supportDirectory: root, gameType: .zenlessZoneZero,
                sessionID: UUID(), graphics: .init(), now: base.addingTimeInterval(Double(offset))))
            if offset == 1, let legacy = sessions.last {
                let file = legacy.directoryURL.appendingPathComponent("launch.json")
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                json.removeValue(forKey: "automaticMemoryRelief")
                try JSONSerialization.data(withJSONObject: json).write(to: file)
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.directoryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.directoryURL.path))
        let retained = sessions.filter { FileManager.default.fileExists(atPath: $0.directoryURL.path) }
        XCTAssertEqual(retained.map(\.sessionID), Array(sessions.suffix(GameMemoryDiagnostics.retainedInactiveSessions + 1)).map(\.sessionID))
        // Current preparation is excluded until its game process obtains the lock.
        let names = try FileManager.default.contentsOfDirectory(atPath: active.directoryURL.deletingLastPathComponent().path)
        XCTAssertEqual(names.count, GameMemoryDiagnostics.retainedInactiveSessions + 2)
    }
}

private actor LSFGToolInvocationRecorder {
    struct Call: Sendable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let timeout: TimeInterval
    }
    private var calls: [Call] = []
    func record(_ executable: String, _ arguments: [String], _ environment: [String: String], _ timeout: TimeInterval) {
        calls.append(Call(executable: executable, arguments: arguments, environment: environment, timeout: timeout))
    }
    func snapshot() -> [Call] { calls }
}

@MainActor extension MiPlayCoreTests {
    private func lsfgMachOHeader(fileType: UInt32, arm64: Bool = false) -> Data {
        var bytes = Data(repeating: 0, count: 32)
        func write(_ value: UInt32, at offset: Int) {
            for shift in 0..<4 { bytes[offset + shift] = UInt8((value >> (shift * 8)) & 255) }
        }
        write(0xfeedfacf, at: 0)
        write(arm64 ? 0x0100000c : 0x01000007, at: 4)
        write(fileType, at: 12)
        return bytes
    }

    /// These are structural fixtures, never GPU libraries or runnable programs.
    private func makeLSFGComponentFixture(at root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in LSFGResources.componentFiles {
            let url = root.appendingPathComponent(name)
            try lsfgMachOHeader(fileType: name.hasSuffix(".dylib") ? 6 : 2).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try writeLSFGFixtureManifest(at: root)
    }

    private func writeLSFGFixtureManifest(at root: URL) throws {
        var hashes: [String: String] = [:]
        for name in LSFGResources.componentFiles {
            hashes[name] = LSFGResources.digest(try Data(contentsOf: root.appendingPathComponent(name)))
        }
        try JSONEncoder().encode(LSFGResources.Manifest(schema: 1, sha256: hashes))
            .write(to: root.appendingPathComponent("manifest.json"), options: .atomic)
    }

    @discardableResult
    private func writeLSFGFixtureShader(_ bytes: Data, support: URL) throws -> URL {
        let hash = LSFGResources.digest(bytes)
        let root = support.appendingPathComponent("LSFG")
        let directory = root.appendingPathComponent("Shaders/\(hash)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let shader = directory.appendingPathComponent("lsfg-vk.dll")
        try bytes.write(to: shader)
        try JSONEncoder().encode(["sha256": hash]).write(to: root.appendingPathComponent("shader.json"))
        return shader
    }

    func testApplicationLaunchServicesEnvironmentRelaysOnlyPreparedRuntimeKeys() throws {
        let polluted = ["PATH": "/usr/bin", "WINEPREFIX": "/fixture/prefix", "LANG": "zh_CN.UTF-8",
                        "MTL_DEBUG_LAYER": "1", "METAL_DEVICE_WRAPPER_TYPE": "1",
                        "DYLD_INSERT_LIBRARIES": "/old/injection.dylib", "LSFGM_MULTIPLIER": "4",
                        "MIPLAY_LSFG_LIBRARY": "/old/relay.dylib", "DISABLE_LSFGM": "1",
                        "MIPLAY_GAME_EXECUTABLE": "/old/game.exe", "MIPLAY_WAIT_WINESERVER": "/old/wineserver",
                        "MIPLAY_FIRST_FRAME_PATH": "/old/first-frame",
                        "MIPLAY_MEMORY_DIRECTORY": "/old/memory", "MIPLAY_MEMORY_EXPERIMENT": "1",
                        "MIPLAY_MEMORY_AUTOMATIC": "1"]
        let off = try ApplicationLauncher.launchServicesEnvironment(ProcessManager.filteredChildEnvironment(base: polluted))
        XCTAssertEqual(off[ApplicationLauncher.runtimeVariableAllowlistKey], "", "Even LSFG/HUD off must override an inherited marker")
        XCTAssertEqual(off["WINEPREFIX"], "/fixture/prefix")
        XCTAssertNil(off["MTL_DEBUG_LAYER"])
        XCTAssertNil(off["MIPLAY_LSFG_LIBRARY"])
        XCTAssertNil(off["MIPLAY_GAME_EXECUTABLE"])
        XCTAssertNil(off["MIPLAY_WAIT_WINESERVER"])
        XCTAssertNil(off["MIPLAY_FIRST_FRAME_PATH"])
        XCTAssertNil(off["MIPLAY_MEMORY_DIRECTORY"])
        XCTAssertNil(off["MIPLAY_MEMORY_EXPERIMENT"])
        XCTAssertNil(off["MIPLAY_MEMORY_AUTOMATIC"])

        let prepared = ["MTL_HUD_ENABLED": "1", "LSFGM_METAL": "1", "LSFGM_MULTIPLIER": "2",
                        "MIPLAY_LSFG_LIBRARY": "/verified/lsfg.dylib", "DYLD_TEST_EXPLICIT_VALUE": "kept",
                        "MIPLAY_GAME_EXECUTABLE": "/verified/game.exe", "MIPLAY_WAIT_WINESERVER": "/verified/wineserver",
                        "MIPLAY_FIRST_FRAME_PATH": "/verified/first-frame", "MIPLAY_MEMORY_DIRECTORY": "/verified/memory",
                        "MIPLAY_MEMORY_AUTOMATIC": "1",
                        "LANG": "zh_CN.UTF-8", "WINEPREFIX": "/fixture/prefix",
                        ApplicationLauncher.runtimeVariableAllowlistKey: "MTL_DEBUG_LAYER"]
        let configured = try ApplicationLauncher.launchServicesEnvironment(prepared)
        XCTAssertEqual(configured[ApplicationLauncher.runtimeVariableAllowlistKey],
                       "DYLD_TEST_EXPLICIT_VALUE,LSFGM_METAL,LSFGM_MULTIPLIER,MIPLAY_FIRST_FRAME_PATH,MIPLAY_GAME_EXECUTABLE,MIPLAY_LSFG_LIBRARY,MIPLAY_MEMORY_AUTOMATIC,MIPLAY_MEMORY_DIRECTORY,MIPLAY_WAIT_WINESERVER,MTL_HUD_ENABLED")
        for (key, value) in prepared where key != ApplicationLauncher.runtimeVariableAllowlistKey {
            XCTAssertEqual(configured[key], value)
        }
        let inheritedRenderer = ["DYLD_LIBRARY_PATH": "/old/renderer", "MIPLAY_VKD3D_LIBRARY_PATH": "/old/relay",
                                 "VK_DRIVER_FILES": "/old/icd", "VKD3D_CONFIG_FILE": "Z:/old/vkd3d.conf",
                                 "DXVK_CONFIG_FILE": "Z:/old/dxvk.conf", "MVK_CONFIG_LOG_LEVEL": "2", "MallocSpaceEfficient": "1"]
        let neutral = ProcessManager.filteredChildEnvironment(base: inheritedRenderer)
        XCTAssertTrue(neutral.isEmpty)
        let renderer = ["MIPLAY_VKD3D_LIBRARY_PATH": "/verified/renderer",
                        "VK_DRIVER_FILES": "/verified/icd", "VKD3D_CONFIG_FILE": "Z:/verified/vkd3d.conf",
                        "DXVK_CONFIG_FILE": "Z:/verified/dxvk.conf", "MallocSpaceEfficient": "0"]
        let rendererLaunch = try ApplicationLauncher.launchServicesEnvironment(
            renderer.merging(["DYLD_LIBRARY_PATH": "/unrelayed"]) { value, _ in value }
        )
        XCTAssertNil(rendererLaunch["DYLD_LIBRARY_PATH"])
        XCTAssertEqual(rendererLaunch[ApplicationLauncher.runtimeVariableAllowlistKey], renderer.keys.sorted().joined(separator: ","))
        for (key, value) in renderer { XCTAssertEqual(rendererLaunch[key], value) }
        for invalid in ["MTL_BAD,LSFGM_MULTIPLIER", "MTL_BAD=VALUE", "LSFGM_BAD\nKEY", "DYLD_BAD\0KEY", "METAL_非法",
                        "MIPLAY_LSFG_" + String(repeating: "A", count: 256)] {
            XCTAssertThrowsError(try ApplicationLauncher.launchServicesEnvironment([invalid: "1"]), invalid)
        }
        let oversized = Dictionary(uniqueKeysWithValues: (0..<2000).map { ("MTL_LONG_TEST_KEY_\($0)", "1") })
        XCTAssertThrowsError(try ApplicationLauncher.launchServicesEnvironment(oversized))
    }

    /// A native fixture avoids /bin/sh's own DYLD sanitization hiding bugs in
    /// GameLauncher. It reads only named variables and never loads Metal/GPU.
    private func makeLSFGRuntimeEnvironmentProbe(at root: URL) async throws -> URL {
        let source = root.appendingPathComponent("environment-probe.c")
        let executable = root.appendingPathComponent("environment-probe")
        try #"""
        #include <stdio.h>
        #include <stdlib.h>
        int main(int argc, char **argv) {
            for (int index = 1; index < argc; ++index) {
                const char *value = getenv(argv[index]);
                printf("%s=%s\n", argv[index], value ? value : "<unset>");
            }
            return 0;
        }
        """#.write(to: source, atomically: true, encoding: .utf8)
        _ = try await ProcessManager().launchAndWait(
            executablePath: "/usr/bin/cc", arguments: ["-O0", "-o", executable.path, source.path], timeout: 30
        )
        return executable
    }

    func testGameLauncherRemovesInheritedRuntimeVariablesAndPreservesExplicitHUDAndLSFG() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let probe = try await makeLSFGRuntimeEnvironmentProbe(at: root)
        let polluted = ["MTL_HUD_ELEMENTS": "FPS", "MTL_DEBUG_LAYER": "1", "MTL_HUD_ENABLED": "stale", "METAL_DEVICE_WRAPPER_TYPE": "1",
                        "DYLD_INSERT_LIBRARIES": "", "DYLD_LIBRARY_PATH": "/unused/inherited/path",
                        "DYLD_TEST_RUNTIME_VALUE": "stale", "LSFGM_METAL": "1", "LSFGM_MULTIPLIER": "4",
                        "LSFGM_TARGET_FPS": "240", "LSFGM_METAL_DUMP": "/old/dump",
                        "MIPLAY_LSFG_LIBRARY": "/missing/inherited-library.dylib", "MIPLAY_LSFG_TEST": "stale",
                        "DISABLE_LSFGM": "1", "ORDINARY_MTL_DEBUG_LAYER": "ordinary"]
        let ordinary = ["WINEPREFIX": "/fixture/prefix", "LANG": "zh_CN.UTF-8"]
        let explicit = ["MTL_HUD_ELEMENTS": "Rich", "MTL_HUD_ENABLED": "1", "LSFGM_METAL": "1", "LSFGM_MULTIPLIER": "2",
                        "MIPLAY_LSFG_TEST": "planned", "DYLD_TEST_RUNTIME_VALUE": "explicit"]
        let names = polluted.keys.sorted() + [ApplicationLauncher.runtimeVariableAllowlistKey, "WINEPREFIX", "LANG"]
        let process = ProcessManager()
        for enabled in [false, true] {
            let prepared = ordinary.merging(enabled ? explicit : [:]) { _, value in value }
            let launch = try ApplicationLauncher.launchServicesEnvironment(prepared)
            // Supply pollution as explicit ProcessManager overrides to model
            // LaunchServices overlaying it after Swift's first filtering pass.
            let actualEnvironment = polluted.merging(launch) { _, value in value }
            let output = try await process.launchAndWait(
                executablePath: helper.path, arguments: [probe.path] + names,
                environment: actualEnvironment, timeout: 5
            )
            let observed = Dictionary(uniqueKeysWithValues: output.split(separator: "\n").compactMap { line -> (String, String)? in
                let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil
            })
            for key in polluted.keys where key != "ORDINARY_MTL_DEBUG_LAYER" {
                XCTAssertEqual(observed[key], enabled ? explicit[key] ?? "<unset>" : "<unset>", "\(key), enabled=\(enabled)")
            }
            XCTAssertEqual(observed[ApplicationLauncher.runtimeVariableAllowlistKey], "<unset>")
            XCTAssertEqual(observed["ORDINARY_MTL_DEBUG_LAYER"], "ordinary")
            XCTAssertEqual(observed["WINEPREFIX"], ordinary["WINEPREFIX"])
            XCTAssertEqual(observed["LANG"], ordinary["LANG"])
        }

        let direct = try await process.launchAndWait(
            executablePath: helper.path, arguments: [probe.path, "MTL_DEBUG_LAYER", "LSFGM_MULTIPLIER"],
            environment: ["MTL_DEBUG_LAYER": "1", "LSFGM_MULTIPLIER": "4"], timeout: 5
        )
        XCTAssertTrue(direct.contains("MTL_DEBUG_LAYER=1\n"), "No-marker direct helper calls retain their established behavior")
        XCTAssertTrue(direct.contains("LSFGM_MULTIPLIER=4\n"))
    }

    func testGameLauncherRejectsMalformedRuntimeAllowlistAndKeepsExplicitRelayValidation() async throws {
        let helper = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let process = ProcessManager()
        for invalid in ["PATH", "MTL_HUD_ENABLED,,LSFGM_MULTIPLIER", ",MTL_HUD_ENABLED", "MTL_HUD_ENABLED,",
                        "MTL_HUD_ENABLED\nLSFGM_MULTIPLIER", "LSFGM_METAL=1", String(repeating: "A", count: 16385)] {
            do {
                _ = try await process.launchAndWait(
                    executablePath: helper.path, arguments: ["/bin/echo", "child-must-not-start"],
                    environment: [ApplicationLauncher.runtimeVariableAllowlistKey: invalid], timeout: 5
                )
                XCTFail("Invalid runtime allowlist must prevent child launch")
            } catch ProcessManager.ProcessError.exitWithError(let code, _, let output) {
                XCTAssertEqual(code, 78)
                XCTAssertTrue(output.contains("invalid explicit runtime environment allowlist"))
                XCTAssertFalse(output.contains("child-must-not-start"))
            }
        }
        let explicitRelay = try ApplicationLauncher.launchServicesEnvironment(["MIPLAY_LSFG_LIBRARY": "/missing/explicit-library.dylib"])
        do {
            _ = try await process.launchAndWait(
                executablePath: helper.path, arguments: ["/bin/echo", "child-must-not-start"],
                environment: explicitRelay, timeout: 5
            )
            XCTFail("An explicitly retained LSFG relay still requires a valid thin x86_64 library and target")
        } catch ProcessManager.ProcessError.exitWithError(let code, _, let output) {
            XCTAssertEqual(code, 78)
            XCTAssertTrue(output.contains("invalid LSFG relay"))
            XCTAssertFalse(output.contains("child-must-not-start"))
        }
    }

    func testLSFGDisabledPreparationDoesNotReadResourcesOrCreateDirectories() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let absent = root.appendingPathComponent("does-not-exist")
        let result = try await LSFGLaunchEnvironment.prepare(
            settings: LSFGSettings(enabled: false, multiplier: 99, flowScale: .nan),
            wine: absent.appendingPathComponent("wine"), support: absent,
            session: UUID(), components: absent.appendingPathComponent("components"), processManager: ProcessManager()
        )
        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testLSFGLaunchEnvironmentsSeparateHelperAndWineAndRemoveInheritedInjection() {
        let root = URL(fileURLWithPath: "/fixture/LSFG")
        let component = LSFGResources.Component(
            library: root.appendingPathComponent("liblsfg_metal.dylib"),
            driver: root.appendingPathComponent("libMoltenVK.generator.dylib"),
            preflight: root.appendingPathComponent("preflight"), shaderCheck: root.appendingPathComponent("shader-check"),
            identity: "fixture"
        )
        let gameDriver = URL(fileURLWithPath: "/fixture/runtime/lib/libMoltenVK.dylib")
        let plan = LSFGLaunchEnvironment.Plan(component: component, shader: root.appendingPathComponent("lsfg-vk.dll"),
                                             gameDriver: gameDriver,
                                             settings: LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5,
                                                                    performanceMode: true, targetFPS: 120),
                                             cache: root.appendingPathComponent("Cache"), log: root.appendingPathComponent("session.log"))
        let inherited = ["PATH": "/usr/bin", "WINEPREFIX": "/fixture/prefix", "LANG": "zh_CN.UTF-8",
                         "DYLD_INSERT_LIBRARIES": "/unexpected.dylib", "DYLD_LIBRARY_PATH": "/unexpected",
                         "LSFGM_MULTIPLIER": "4", "LSFGM_METAL_DUMP": "/unexpected-dump", "LSFGM_TARGET_FPS": "999",
                         "MIPLAY_LSFG_LIBRARY": "/unexpected-relay.dylib", "DISABLE_LSFGM": "1",
                         "MTL_DEBUG_LAYER": "1", "METAL_DEVICE_WRAPPER_TYPE": "1", "MTL_HUD_ENABLED": "1"]
        let clean = ProcessManager.filteredChildEnvironment(base: inherited)
        XCTAssertEqual(clean, ["PATH": "/usr/bin", "WINEPREFIX": "/fixture/prefix", "LANG": "zh_CN.UTF-8"])
        let helper = plan.applying(to: ["MTL_HUD_ENABLED": "1", "WINEPREFIX": "/fixture/prefix"], entry: .universalLauncher)
        XCTAssertNil(helper["DYLD_INSERT_LIBRARIES"])
        XCTAssertEqual(helper["MIPLAY_LSFG_LIBRARY"], component.library.path)
        XCTAssertEqual(helper["LSFGM_GENERATOR_MOLTENVK"], component.driver.path)
        XCTAssertEqual(helper["LSFGM_MOLTENVK"], gameDriver.path, "Wine initialization still forwards Vulkan through the game's original driver")
        XCTAssertNotEqual(helper["LSFGM_MOLTENVK"], helper["LSFGM_GENERATOR_MOLTENVK"], "Game driver must not be replaced by the private generator driver")
        XCTAssertEqual(helper["LSFGM_MULTIPLIER"], "3")
        XCTAssertEqual(helper["LSFGM_FLOW_SCALE"], "0.5")
        XCTAssertEqual(helper["LSFGM_PERFORMANCE_MODE"], "1")
        XCTAssertEqual(helper["LSFGM_TARGET_FPS"], "120")
        XCTAssertEqual(helper["LSFGM_PACING_MODE"], "adaptive", "Target FPS must participate in frame selection")
        XCTAssertEqual(helper["LSFGM_OVERRIDE_PRESENT_MODE"], "1", "Current frame generation needs synchronized presentation to avoid burst overwrites")
        XCTAssertEqual(helper["LSFGM_LATENCY"], "1", "Record queue, worker and presentation latency for real-game diagnosis")
        let effective = ProcessManager.filteredChildEnvironment(base: inherited, overrides: helper)
        XCTAssertEqual(effective["MTL_HUD_ENABLED"], "1", "Explicit HUD setting survives inherited debug sanitization")
        XCTAssertNil(effective["MTL_DEBUG_LAYER"])
        XCTAssertNil(effective["LSFGM_METAL_DUMP"])
        XCTAssertNil(effective["DYLD_LIBRARY_PATH"])
        XCTAssertNil(effective["DISABLE_LSFGM"])
        let direct = plan.applying(to: inherited, entry: .directWine)
        XCTAssertEqual(direct["DYLD_INSERT_LIBRARIES"], component.library.path)
        XCTAssertNil(direct["MIPLAY_LSFG_LIBRARY"])
        XCTAssertNil(direct["LSFGM_METAL_DUMP"])
        XCTAssertNil(direct["DYLD_LIBRARY_PATH"])
        let automatic = LSFGLaunchEnvironment.Plan(component: component, shader: plan.shader, gameDriver: gameDriver,
                                                  settings: LSFGSettings(enabled: true), cache: plan.cache, log: plan.log)
        XCTAssertNil(automatic.applying(to: inherited, entry: .directWine)["LSFGM_TARGET_FPS"])
    }

    func testLSFGComponentValidationRejectsChangedBytesWrongArchitectureAndNonExecutableTools() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try makeLSFGComponentFixture(at: root)
        XCTAssertNoThrow(try LSFGResources.validatedComponent(at: root))
        let library = root.appendingPathComponent("liblsfg_metal.dylib")
        try Data("changed component".utf8).write(to: library)
        XCTAssertThrowsError(try LSFGResources.validatedComponent(at: root))
        try lsfgMachOHeader(fileType: 6, arm64: true).write(to: library)
        try writeLSFGFixtureManifest(at: root)
        XCTAssertThrowsError(try LSFGResources.validatedComponent(at: root), "Matching hash does not make an arm64 library loadable in Wine")
        try makeLSFGComponentFixture(at: root)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appendingPathComponent("preflight").path)
        XCTAssertThrowsError(try LSFGResources.validatedComponent(at: root))
    }

    func testLSFGShaderSelectionRejectsTamperingAndFailedImportPreservesPreviousPackage() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("Support"), components = root.appendingPathComponent("Components")
        try makeLSFGComponentFixture(at: components)
        let original = Data("existing private shader resource fixture".utf8)
        let selected = try writeLSFGFixtureShader(original, support: support)
        let selection = support.appendingPathComponent("LSFG/shader.json")
        let selectionBytes = try Data(contentsOf: selection)
        XCTAssertEqual(try LSFGResources.selectedShader(in: support), selected)
        let empty = root.appendingPathComponent("empty.dll")
        try Data().write(to: empty)
        do {
            try await LSFGResources.importShaderPackage(from: empty, into: support, components: components)
            XCTFail("Empty package should be rejected before a checker is launched")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: selection), selectionBytes)
        XCTAssertEqual(try Data(contentsOf: selected), original)
        XCTAssertEqual(try LSFGResources.selectedShader(in: support), selected)
        try Data("tampered".utf8).write(to: selected)
        XCTAssertThrowsError(try LSFGResources.selectedShader(in: support))
        try JSONEncoder().encode(["sha256": String(repeating: "../", count: 22)])
            .write(to: selection)
        XCTAssertThrowsError(try LSFGResources.selectedShader(in: support))
    }

    func testLSFGImportValidatesStagedBytesAndKeepsOldSelectionOnCheckerFailure() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("Support"), components = root.appendingPathComponent("Components")
        try makeLSFGComponentFixture(at: components)
        let oldBytes = Data("prior shader package".utf8)
        let oldShader = try writeLSFGFixtureShader(oldBytes, support: support)
        let source = root.appendingPathComponent("user-supplied.dll")
        let candidateBytes = Data("new shader package fixture".utf8)
        try candidateBytes.write(to: source)
        let recorder = LSFGToolInvocationRecorder()
        try await LSFGResources.importShaderPackage(from: source, into: support, components: components,
            toolRunner: { executable, arguments, environment, timeout in
                await recorder.record(executable, arguments, environment, timeout)
                guard arguments.count == 1,
                      try Data(contentsOf: URL(fileURLWithPath: arguments[0])) == candidateBytes else {
                    throw LSFGResources.Failure.invalidShader
                }
                return "Shader image-view checks passed: 2048 bindings across quality, performance, fp16 and hdr\n"
            })
        let calls = await recorder.snapshot()
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.executable, components.appendingPathComponent("shader-check").path)
        XCTAssertEqual(call.timeout, 30)
        XCTAssertTrue(call.environment.isEmpty, "Resource checker receives no game injection variables")
        XCTAssertNotEqual(call.arguments.first, source.path, "Check the staged immutable bytes, not a user file that can change")
        let selected = try LSFGResources.selectedShader(in: support)
        XCTAssertNotEqual(selected, oldShader)
        XCTAssertEqual(try Data(contentsOf: selected), candidateBytes)
        XCTAssertEqual(try Data(contentsOf: oldShader), oldBytes, "A running game may still hold the previous package path")
        let selection = support.appendingPathComponent("LSFG/shader.json")
        let selectionBytes = try Data(contentsOf: selection)
        try Data("broken replacement".utf8).write(to: source)
        do {
            try await LSFGResources.importShaderPackage(from: source, into: support, components: components,
                                                       toolRunner: { _, _, _, _ in "invalid shader resource" })
            XCTFail("A checker without the success receipt cannot replace the selected package")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: selection), selectionBytes)
        XCTAssertEqual(try LSFGResources.selectedShader(in: support), selected)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: support.appendingPathComponent("LSFG").path)
            .contains(where: { $0.hasPrefix("Import-") }))

        do {
            try await LSFGResources.importShaderPackage(from: source, into: support, components: components,
                                                       toolRunner: { _, _, _, _ in throw CancellationError() })
            XCTFail("Cancelled validation must not install a package")
        } catch is CancellationError {} catch { XCTFail("Cancellation should remain cancellation, got \(error)") }
        XCTAssertEqual(try Data(contentsOf: selection), selectionBytes)
    }

    func testLSFGPreparationRequiresFreshCompletePreflightForExactLaunchResources() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("Support"), components = root.appendingPathComponent("Components")
        try makeLSFGComponentFixture(at: components)
        let shader = try writeLSFGFixtureShader(Data("private shader fixture".utf8), support: support)
        let wine = root.appendingPathComponent("runtime/bin/wine")
        let gameDriver = root.appendingPathComponent("runtime/lib/libMoltenVK.dylib")
        try FileManager.default.createDirectory(at: wine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gameDriver.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lsfgMachOHeader(fileType: 2).write(to: wine)
        try Data("game Vulkan driver fixture; never dynamically loaded".utf8).write(to: gameDriver)
        let recorder = LSFGToolInvocationRecorder()
        let checked: LSFGResources.ToolRunner = { executable, arguments, environment, timeout in
            await recorder.record(executable, arguments, environment, timeout)
            return "LSFGM_PREFLIGHT v=1 check=warmup status=ok\nLSFGM_PREFLIGHT v=1 status=ok scope=shaders_and_driver version=fixture\n"
        }
        let gameLogDirectory = support.appendingPathComponent("Logs/GenshinImpact/cn", isDirectory: true)
        try FileManager.default.createDirectory(at: gameLogDirectory, withIntermediateDirectories: true)
        for logDirectory in [nil, gameLogDirectory] {
            let session = UUID()
            let result = try await LSFGLaunchEnvironment.prepare(settings: LSFGSettings(enabled: true), wine: wine,
                support: support, session: session, components: components, processManager: ProcessManager(),
                gameLogDirectory: logDirectory, toolRunner: checked)
            let plan = try XCTUnwrap(result)
            XCTAssertEqual(plan.shader, shader)
            XCTAssertEqual(plan.component.driver, components.appendingPathComponent("libMoltenVK.generator.dylib"))
            XCTAssertEqual(plan.gameDriver, gameDriver)
            let expected = logDirectory?.appendingPathComponent("LSFG") ?? support.appendingPathComponent("LSFG/Logs")
            XCTAssertEqual(plan.log.path, expected.appendingPathComponent("\(session.uuidString).log").path)
            let preflight = expected.appendingPathComponent("\(session.uuidString)-preflight.log")
            XCTAssertTrue(FileManager.default.fileExists(atPath: preflight.path))
        }
        let calls = await recorder.snapshot()
        XCTAssertEqual(calls.count, 2, "A prior passing receipt must not skip the next launch's GPU preflight")
        for call in calls {
            XCTAssertEqual(call.executable, components.appendingPathComponent("preflight").path)
            XCTAssertEqual(call.arguments, ["--dll", shader.path, "--driver", components.appendingPathComponent("libMoltenVK.generator.dylib").path, "--warmup"])
            XCTAssertEqual(call.environment, ["XDG_CACHE_HOME": support.appendingPathComponent("LSFG/Cache").path])
            XCTAssertEqual(call.timeout, 60)
        }
        do {
            _ = try await LSFGLaunchEnvironment.prepare(settings: LSFGSettings(enabled: true), wine: wine,
                support: support, session: UUID(), components: components, processManager: ProcessManager(),
                toolRunner: { _, _, _, _ in "LSFGM_PREFLIGHT v=1 check=warmup status=ok\n" })
            XCTFail("A partial success message must not produce a prepared launch plan")
        } catch let error as LSFGResources.Failure {
            guard case .preflight = error else { return XCTFail("Expected preflight failure, got \(error)") }
        }
        do {
            _ = try await LSFGLaunchEnvironment.prepare(settings: LSFGSettings(enabled: true), wine: wine,
                support: support, session: UUID(), components: components, processManager: ProcessManager(),
                toolRunner: { _, _, _, _ in throw CancellationError() })
            XCTFail("Cancelled preflight must not produce a plan")
        } catch is CancellationError {} catch { XCTFail("Cancellation should remain cancellation, got \(error)") }
    }

    /// Explicit opt-in acceptance for the production LaunchServices → universal
    /// GameLauncher → x86_64 Wine → DXMT chain. It runs only the synthetic
    /// executable prepared by Tools/LSFG/test_wine.py, never a located game.
    func testLiveLSFGWineDXMTLaunchServices() async throws {
        let environment = ProcessInfo.processInfo.environment
        func option(_ name: String) -> String? {
            environment[name] ?? environment["TEST_RUNNER_" + name]
        }
        guard let rootPath = option("MIPLAY_LSFG_FIXTURE_ROOT"), !rootPath.isEmpty else {
            throw XCTSkip("Opt in with TEST_RUNNER_MIPLAY_LSFG_FIXTURE_ROOT and TEST_RUNNER_MIPLAY_LSFG_SHADER_DLL")
        }
        let fixtureRoot = URL(fileURLWithPath: rootPath, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let tmpRoot = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        func contained(_ url: URL, in root: URL) -> Bool {
            url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.path + "/")
        }
        guard contained(fixtureRoot, in: tmpRoot),
              FileManager.default.fileExists(atPath: fixtureRoot.appendingPathComponent(".miplay-lsfg-synthetic-wine-root").path) else {
            return XCTFail("Only a marked synthetic fixture directory under /tmp is accepted")
        }
        let runtime = fixtureRoot.appendingPathComponent("runtime")
        let wine = runtime.appendingPathComponent("bin/wine")
        let server = runtime.appendingPathComponent("bin/wineserver")
        let prefix = fixtureRoot.appendingPathComponent("prefix")
        let executable = fixtureRoot.appendingPathComponent("d3d11_present_fixture.exe")
        guard [runtime, wine, server, prefix, executable].allSatisfy({ contained($0, in: fixtureRoot) }),
              FileManager.default.isExecutableFile(atPath: wine.path),
              FileManager.default.isExecutableFile(atPath: server.path),
              FileManager.default.fileExists(atPath: prefix.appendingPathComponent("drive_c").path),
              FileManager.default.fileExists(atPath: executable.path) else {
            return XCTFail("Synthetic runtime/prefix/executable is missing or escaped its fixture root")
        }
        let shaderPath = try XCTUnwrap(option("MIPLAY_LSFG_SHADER_DLL"), "Supply the user's own shader package for this opt-in test")
        // NSWorkspace overlays its environment on the caller's environment.
        // Removing these keys from our dictionary alone must not count as
        // evidence that Wine is clean. Exercise the actual contaminated path.
        let diagnosticKeys = ["MTL_DEBUG_LAYER", "METAL_DEVICE_WRAPPER_TYPE", "MTL_HUD_ENABLED"]
        let previousDiagnosticValues = diagnosticKeys.map { key in
            (key, getenv(key).map { String(cString: $0) })
        }
        for key in diagnosticKeys { setenv(key, "1", 1) }
        defer {
            for (key, value) in previousDiagnosticValues {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let sessionRoot = fixtureRoot.appendingPathComponent("launchservices-\(UUID().uuidString)", isDirectory: true)
        let support = sessionRoot.appendingPathComponent("Support", isDirectory: true)
        let temporary = sessionRoot.appendingPathComponent("Temp", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        print("LSFG_LAUNCHSERVICES_EVIDENCE \(sessionRoot.path)")
        try await LSFGResources.importShaderPackage(from: URL(fileURLWithPath: shaderPath), into: support,
                                                    components: LSFGResources.componentDirectory)
        let bundle = try XCTUnwrap(GameAppRegistration.prepareAppBundle(
            gameType: .genshinImpact, assetRootURL: support.appendingPathComponent("RuntimeAssets")))
        let launcher = ApplicationLauncher(), processManager = ProcessManager()
        let base = ManagedWineLocale.environment(adding: [
            "WINEPREFIX": prefix.path, "WINEARCH": "win64", "WINEDLLOVERRIDES": "winemenubuilder.exe=d",
            "WINEDEBUG": "fixme-all,err-unwind", "TMPDIR": temporary.path + "/",
            "XDG_CACHE_HOME": sessionRoot.appendingPathComponent("Cache").path,
            "XDG_CONFIG_HOME": sessionRoot.appendingPathComponent("Config").path
        ])
        var activePID: pid_t?
        do {
            for enabled in [false, true] {
                let caseName = enabled ? "2x" : "off"
                let plan = try await LSFGLaunchEnvironment.prepare(settings: LSFGSettings(enabled: enabled, targetFPS: 60),
                    wine: wine, support: support, session: UUID(), processManager: processManager)
                var overrides = plan?.applying(to: base, entry: .universalLauncher) ?? LSFGLaunchEnvironment.removingInjection(from: base)
                overrides["MIPLAY_LAUNCH_CWD"] = sessionRoot.path
                overrides["MIPLAY_LAUNCH_LOG"] = bundle.logURL.path
                overrides["MIPLAY_LAUNCH_STATUS"] = bundle.statusURL.path
                overrides["MIPLAY_WAIT_WINESERVER"] = server.path
                // Off must not inherit the host's HUD. On explicitly requests
                // it, verifying that the user's HUD survives the same cleanup.
                overrides["MTL_HUD_ENABLED"] = enabled ? "1" : nil
                let pid = try await launcher.launch(bundleURL: bundle.bundleURL,
                    arguments: [wine.path, executable.path, "240", "30", "foreground"],
                    environment: ProcessManager.childEnvironment(overrides: overrides),
                    logURL: bundle.logURL, statusURL: bundle.statusURL)
                activePID = pid
                print("LSFG_LAUNCHSERVICES_PID case=\(caseName) pid=\(pid)")
                try "\(pid)\n".write(to: sessionRoot.appendingPathComponent("\(caseName).pid"), atomically: true, encoding: .utf8)
                let deadline = ContinuousClock.now + .seconds(90)
                while launcher.isRunning(pid: pid), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                }
                guard !launcher.isRunning(pid: pid) else {
                    throw NSError(domain: "MiPlayLSFGFixture", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Synthetic LaunchServices fixture timed out (\(caseName))"])
                }
                activePID = nil
                let result = launcher.exitResult(logURL: bundle.logURL, statusURL: bundle.statusURL)
                print("LSFG_LAUNCHSERVICES_EXIT case=\(caseName) pid=\(pid) status=\(result.statusCode)")
                try result.output.write(to: sessionRoot.appendingPathComponent("\(caseName)-launch.log"), atomically: true, encoding: .utf8)
                XCTAssertEqual(result.statusCode, 0, result.output)
                XCTAssertFalse(result.terminatedBySignal, result.output)
                XCTAssertTrue(result.output.contains("FIXTURE_DONE presented=240"), "Synthetic DXMT fixture did not finish: \(result.output)")
                XCTAssertTrue(result.output.contains("FIXTURE_ENV MTL_DEBUG_LAYER=<unset>"), result.output)
                XCTAssertTrue(result.output.contains("FIXTURE_ENV METAL_DEVICE_WRAPPER_TYPE=<unset>"), result.output)
                XCTAssertTrue(result.output.contains("FIXTURE_ENV MTL_HUD_ENABLED=\(enabled ? "1" : "<unset>")"), result.output)
                if let plan {
                    let log = try String(contentsOf: plan.log, encoding: .utf8)
                    try log.write(to: sessionRoot.appendingPathComponent("2x-lsfg.log"), atomically: true, encoding: .utf8)
                    func maximum(_ key: String) throws -> Int {
                        let expression = try NSRegularExpression(pattern: "\\b\(key)=(\\d+)")
                        return expression.matches(in: log, range: NSRange(log.startIndex..., in: log))
                            .compactMap { Range($0.range(at: 1), in: log).flatMap { Int(log[$0]) } }.max() ?? 0
                    }
                    XCTAssertTrue(log.contains("state=active"), log)
                    XCTAssertGreaterThan(try maximum("original_displayed"), 0, log)
                    XCTAssertGreaterThan(try maximum("generated_displayed"), 0, log)
                    XCTAssertFalse(log.contains("state=quarantined"), log)
                    XCTAssertFalse(log.contains("MTLDebugCommandBuffer"), "Wine inherited Metal API validation: \(log)")
                } else {
                    XCTAssertFalse(result.output.contains("LSFGM_METAL_STATS"), "Disabled launch unexpectedly loaded LSFG")
                }
                // This server belongs exclusively to the marked synthetic prefix.
                do {
                    _ = try await processManager.launchAndWait(executablePath: server.path, arguments: ["-k"], environment: base, timeout: 15)
                } catch let ProcessManager.ProcessError.exitWithError(code, signal, _) where code == 1 && signal == nil {
                    // The helper waited for this prefix's server to exit. Wine's
                    // -k reports 1 when there is no remaining server to stop.
                }
            }
        } catch {
            if let pid = activePID { try? await launcher.terminate(pid: pid, force: true) }
            _ = try? await processManager.launchAndWait(executablePath: server.path, arguments: ["-k"], environment: base, timeout: 15)
            throw error
        }
    }

    func testManagedWineLocaleOverridesInheritedDeveloperLocale() {
        let inherited = ["LANG": "C.UTF-8", "LC_ALL": "en_US.UTF-8", "LC_CTYPE": "C.UTF-8",
                         "LC_MESSAGES": "en_US.UTF-8", "LANGUAGE": "en_US:en", "PATH": "/usr/bin"]
        let environment = ProcessManager.filteredChildEnvironment(
            base: inherited,
            overrides: ManagedWineLocale.environment(adding: ["WINEPREFIX": "/test/prefix", "DXMT_CONFIG": "test"])
        )
        for key in ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"] {
            XCTAssertEqual(environment[key], "zh_CN.UTF-8")
        }
        XCTAssertEqual(environment["LANGUAGE"], "zh_CN:zh")
        XCTAssertEqual(environment["PATH"], "/usr/bin")
        XCTAssertEqual(environment["WINEPREFIX"], "/test/prefix")
        XCTAssertEqual(environment["DXMT_CONFIG"], "test")
        XCTAssertEqual(ManagedWineLocale.environment(adding: inherited)["LC_ALL"], "zh_CN.UTF-8")
    }

    /// The executable is a shell fixture in a unique temporary directory. It
    /// records Wine requests without running Wine or changing a real prefix.
    func testManagedWineLocaleCoversPrefixPreparationAndPreservesGamePreferences() async throws {
        for alreadyPrepared in [false, true] {
            let root = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let runtimeRoot = root.appendingPathComponent("WineVersions")
                .appendingPathComponent(WineVersionManager.fixedRuntimeTag)
            let bin = runtimeRoot.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let prefix = root.appendingPathComponent("WinePrefixes/shared")
            try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
            if alreadyPrepared {
                try FileManager.default.createDirectory(at: prefix.appendingPathComponent("drive_c"), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: prefix.appendingPathComponent("dosdevices"), withIntermediateDirectories: true)
            }
            let preferences = Data("""
            WINE REGISTRY Version 2
            [Software\\\\miHoYo\\\\\\x539f\\x795e]
            "GENERAL_DATA_h2389025596"=hex:7b,22,64,65,76,69,63,65,4c,61,6e,67,75,61,67,65,54,79,70,65,22,3a,31,2c,22,64,65,76,69,63,65,56,6f,69,63,65,4c,61,6e,67,75,61,67,65,54,79,70,65,22,3a,31,7d,00
            "unrelated_setting"="preserve"
            """.utf8)
            let registry = prefix.appendingPathComponent("user.reg")
            if alreadyPrepared { try preferences.write(to: registry) }
            let record = root.appendingPathComponent("commands")
            let wine = bin.appendingPathComponent("wine")
            try """
            #!/bin/sh
            printf '%s|%s|%s|%s|%s|%s|%s\\n' "$*" "$LANG" "$LC_ALL" "$LC_CTYPE" "$LC_MESSAGES" "$LANGUAGE" "$WINEPREFIX" >> \(shellQuote(record.path))
            case "$1" in
              --version) printf 'wine-fixture\\n' ;;
              wineboot) /bin/mkdir -p "$WINEPREFIX/drive_c" "$WINEPREFIX/dosdevices" ;;
            esac
            """.write(to: wine, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wine.path)
            let provider = WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root))
            let runtime = ManagedWineRuntime(tagName: WineVersionManager.fixedRuntimeTag, rootURL: runtimeRoot)
            let prepared = try await provider.prepareSharedPrefix(runtime: runtime)
            XCTAssertEqual(prepared.path, prefix.path)
            let calls = try String(contentsOf: record, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
            XCTAssertTrue(calls.contains { $0.hasPrefix("reg add HKCU\\Software\\Wine\\Mac Driver") })
            XCTAssertEqual(calls.contains { $0.hasPrefix("wineboot ") }, !alreadyPrepared)
            for call in calls {
                let fields = call.components(separatedBy: "|")
                XCTAssertEqual(Array(fields[1...5]), ["zh_CN.UTF-8", "zh_CN.UTF-8", "zh_CN.UTF-8", "zh_CN.UTF-8", "zh_CN:zh"])
                XCTAssertFalse(fields[0].contains("GENERAL_DATA"))
                XCTAssertFalse(fields[0].contains("Control Panel"))
            }
            if alreadyPrepared { XCTAssertEqual(try Data(contentsOf: registry), preferences) }
        }
    }

    func testHomeInstallAllowsNewDirectoryAfterInterruptionAndBlocksActiveTasks() {
        let type = GameType.zenlessZoneZero
        var game = Game(id: type.rawValue, type: type, location: nil, state: .notInstalled,
                        version: nil, lastLaunchDate: nil, solutionApplications: [])
        var task = ScheduledTask(type: .gameInstall, gameId: game.id, context: [
            "installBookmark": Data([1]).base64EncodedString(), "installPath": "/previous-directory"
        ])
        for state in [ScheduledTaskState.failed, .cancelled] {
            task.state = state
            XCTAssertTrue(GameDownloadPresentation.canResume(task, for: game))
            XCTAssertTrue(LibraryViewModel.canStartInstall(game: game, task: task, isSubmitting: false, hasRecovery: false),
                          "用户可选择新目录，原任务仍可继续")
        }
        for state in [ScheduledTaskState.pending, .running] {
            task.state = state
            XCTAssertFalse(LibraryViewModel.canStartInstall(game: game, task: task, isSubmitting: false, hasRecovery: false))
        }
        XCTAssertFalse(LibraryViewModel.canStartInstall(game: game, task: nil, isSubmitting: true, hasRecovery: false))
        XCTAssertFalse(LibraryViewModel.canStartInstall(game: game, task: nil, isSubmitting: false, hasRecovery: true))
        game.state = .installed
        XCTAssertFalse(LibraryViewModel.canStartInstall(game: game, task: nil, isSubmitting: false, hasRecovery: false))
        XCTAssertTrue(LibraryViewModel.canStartInstall(game: nil, task: nil, isSubmitting: false, hasRecovery: false),
                      "旧游戏库中缺失的游戏也可安装")
    }

    func testMissingOrRemovedGameCanBeRegisteredForHomeActionsWithoutChangingOtherGames() async throws {
        let existing = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: nil,
                            state: .notInstalled, version: "existing-version", lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [existing])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        await model.refreshGames()
        XCTAssertTrue(model.canInstallGame(for: GameType.zenlessZoneZero.rawValue))
        XCTAssertFalse(model.canInstallGame(for: "unknown-game"))
        model.selectGame(id: GameType.zenlessZoneZero.rawValue)
        await model.refreshGames()
        XCTAssertNil(model.selectedGame)
        XCTAssertEqual(model.selectedGameId, GameType.zenlessZoneZero.rawValue,
                       "刷新游戏库时必须保留缺失游戏的选择")

        let created = try await model.ensureGameRegistered(type: .zenlessZoneZero)
        XCTAssertEqual(created.state, .notInstalled)
        XCTAssertEqual(created.type, .zenlessZoneZero)
        let data = try await fixture.persistence.readAppData()
        XCTAssertEqual(data.games.first(where: { $0.type == .genshinImpact })?.version, "existing-version")
        XCTAssertEqual(data.games.filter { $0.type == .zenlessZoneZero }.count, 1)

        try await fixture.registry.removeGame(id: created.id)
        await model.refreshGames()
        XCTAssertTrue(model.canInstallGame(for: created.id))
        let recreated = try await model.ensureGameRegistered(type: .zenlessZoneZero)
        XCTAssertEqual(recreated.id, created.id)
        let afterRecreation = try await fixture.persistence.readAppData()
        XCTAssertEqual(afterRecreation.games.first(where: { $0.type == .genshinImpact })?.version, "existing-version")
    }

    func testRecoveryOnlyTaskDoesNotPretendToBeDownloadOrRequireVersion() {
        let type = GameType.zenlessZoneZero
        let location = GameLocation(gameID: type.rawValue, bookmarkData: Data([1]), lastKnownPath: "/game", scope: .readWrite, resolutionState: .resolvable)
        var game = Game(id: type.rawValue, type: type, location: location, state: .gameUpdating, version: nil, lastLaunchDate: nil, solutionApplications: [])
        var task = ScheduledTask(type: .gameUpdate, gameId: game.id, context: ["recoveryOnly": "true"])
        task.state = .failed
        XCTAssertFalse(GameDownloadPresentation.canResume(task, for: game))
        task.state = .completed
        task.outcome = "gameRecovered"
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.state = .installed
        XCTAssertTrue(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        task.outcome = "gameUpdated"
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
    }

    func testLegacyAutomaticFixOverridesAreIgnored() throws {
        let old = Data(#"{"values":{"dualSense":false,"webview":false,"passwordFallback":false,"directInput":false,"steam":false}}"#.utf8)
        var changes = try JSONDecoder().decode(GameCompatibilityOverrides.self, from: old)
        let profile = LaunchCompatibilityEnvironment.profile(for: .genshinImpact, overrides: changes)
        XCTAssertTrue(profile.supportsNativeDualSenseHaptics)
        XCTAssertTrue(profile.enablesDualSenseDeviceLookup)
        XCTAssertFalse(profile.usesSteamStub)
        let rail = LaunchCompatibilityEnvironment.profile(for: .honkaiStarRail, overrides: changes)
        XCTAssertTrue(rail.cleansWebviewRegistry)
        XCTAssertTrue(LaunchCompatibilityEnvironment.profile(for: .zenlessZoneZero, overrides: changes).cleansWebviewRegistry)
        changes[.steam] = nil
        XCTAssertEqual(changes, .init())
    }

    func testCompatibilityOverridesResolveLaunch() throws {
        let prefix = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: prefix) }
        let stub = prefix.appendingPathComponent("drive_c/windows/system32/steam.exe")
        try FileManager.default.createDirectory(at: stub.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: stub)
        var changes = GameCompatibilityOverrides()
        changes[.steam] = false
        changes[.esync] = false
        changes[.timeoutFix] = false
        changes[.videoDecode] = false
        let profile = LaunchCompatibilityEnvironment.profile(for: .genshinImpact, overrides: changes)
        let invocation = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .genshinImpact, resolvedProfile: profile, executablePath: "/game.exe", prefixURL: prefix
        )
        XCTAssertEqual(invocation.program, "/game.exe")
        XCTAssertEqual(profile.additionalEnvironment["WINEESYNC"], "0")
        XCTAssertEqual(profile.additionalEnvironment["WINEMSYNC"], "1")
        XCTAssertEqual(profile.additionalEnvironment["WINE_ENABLE_TIMEOUT_FIX"], "0")
        XCTAssertNil(profile.additionalEnvironment["GST_PLUGIN_FEATURE_RANK"])
        changes[.steam] = true
        changes[.networkWindow] = false
        XCTAssertTrue(LaunchCompatibilityEnvironment.profile(for: .petitPlanet, overrides: changes).usesSteamStub)
        let rail = LaunchCompatibilityEnvironment.profile(for: .honkaiStarRail, overrides: changes)
        XCTAssertEqual(rail.route, .jadeite)
        XCTAssertNil(rail.networkWindow)
        XCTAssertTrue(rail.cleansWebviewRegistry)
    }

    func testBuiltInLaunchProfilesRequireExplicitPerGameCompatibility() {
        let genshin = LaunchCompatibilityEnvironment.profile(for: .genshinImpact)
        XCTAssertEqual(genshin.route, .steamStub)
        XCTAssertTrue(genshin.stagesGameDriver)
        XCTAssertFalse(genshin.cleansWebviewRegistry)
        XCTAssertFalse(genshin.requiresVendorExtensions)
        XCTAssertFalse(genshin.usesStarRailVendorRegistry)
        XCTAssertTrue(genshin.supportsNativeDualSenseHaptics)
        XCTAssertNil(genshin.networkWindow)

        let starRail = LaunchCompatibilityEnvironment.profile(for: .honkaiStarRail)
        XCTAssertEqual(starRail.route, .jadeite)
        XCTAssertFalse(starRail.stagesGameDriver)
        XCTAssertTrue(starRail.cleansWebviewRegistry)
        XCTAssertTrue(starRail.requiresVendorExtensions)
        XCTAssertTrue(starRail.usesStarRailVendorRegistry)
        XCTAssertFalse(starRail.supportsNativeDualSenseHaptics)
        XCTAssertEqual(starRail.networkWindow, .starRail)

        let zenless = LaunchCompatibilityEnvironment.profile(for: .zenlessZoneZero)
        XCTAssertEqual(zenless.route, .steamStub)
        XCTAssertTrue(zenless.stagesGameDriver)
        XCTAssertTrue(zenless.cleansWebviewRegistry)
        XCTAssertFalse(zenless.requiresVendorExtensions)
        XCTAssertFalse(zenless.usesStarRailVendorRegistry)
        XCTAssertTrue(zenless.supportsNativeDualSenseHaptics)
        XCTAssertNil(zenless.networkWindow)
    }

    func testYAAGLGameLaunchProfilesKeepGameSpecificSynchronization() {
        for game in [GameType.genshinImpact, .zenlessZoneZero] {
            XCTAssertTrue(LaunchCompatibilityEnvironment.usesSteamCompatibilityStub(for: game))
            XCTAssertEqual(LaunchCompatibilityEnvironment.additionalEnvironment(for: game)["WINE_ENABLE_TIMEOUT_FIX"], "1")
        }
        XCTAssertFalse(LaunchCompatibilityEnvironment.usesSteamCompatibilityStub(for: .honkaiStarRail))
        XCTAssertEqual(LaunchCompatibilityEnvironment.additionalEnvironment(for: .genshinImpact)["WINEMSYNC"], "0")
        XCTAssertEqual(LaunchCompatibilityEnvironment.additionalEnvironment(for: .zenlessZoneZero)["WINEESYNC"], "0")
        XCTAssertEqual(LaunchCompatibilityEnvironment.additionalEnvironment(for: .honkaiStarRail)["WINE_ENABLE_TIMEOUT_FIX"], "0")
        for game in GameType.allCases {
            XCTAssertEqual(LaunchCompatibilityEnvironment.additionalEnvironment(for: game)["MIPLAY_HIDDEN_TITLEBAR"], "1")
            XCTAssertEqual(LaunchCompatibilityEnvironment.additionalEnvironment(for: game, immersiveWindow: false)["MIPLAY_HIDDEN_TITLEBAR"], "0")
        }
    }

    func testJadeiteStagingRequiresAllPayloadsAndPreservesGameFiles() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = root.appendingPathComponent("assets")
        let prefix = root.appendingPathComponent("prefix")
        let game = root.appendingPathComponent("Star Rail")
        try FileManager.default.createDirectory(at: assets.appendingPathComponent("jadeite"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        try Data("game".utf8).write(to: game.appendingPathComponent("StarRail.exe"))
        for name in LaunchCompatibilityEnvironment.jadeiteFileNames {
            try Data(name.utf8).write(to: assets.appendingPathComponent("jadeite/\(name)"))
        }
        let stage = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: game, prefixURL: prefix, runtimeRootURL: root.appendingPathComponent("wine"), assetRootURL: assets)
        XCTAssertTrue(LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: .honkaiStarRail, staging: stage).isEmpty)
        for name in LaunchCompatibilityEnvironment.jadeiteFileNames {
            XCTAssertEqual(try Data(contentsOf: LaunchCompatibilityEnvironment.jadeiteDirectory(prefixURL: prefix).appendingPathComponent(name)), Data(name.utf8))
        }
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("StarRail.exe")), Data("game".utf8))
        try FileManager.default.removeItem(at: assets.appendingPathComponent("jadeite/game_payload.dll"))
        let incomplete = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: game, prefixURL: prefix, runtimeRootURL: root.appendingPathComponent("wine"), assetRootURL: assets)
        XCTAssertEqual(LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: .honkaiStarRail, staging: incomplete), ["game_payload.dll"])
    }

    func testWebviewRepairSelectsOnlyKnownRegistryValues() {
        let output = """
        HKEY_CURRENT_USER\\Software\\miHoYo\\绝区零
            OtherValue REG_SZ keep
            MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267 REG_BINARY 49535200
            HOYO_WEBVIEW_RENDER_METHOD_ABTEST_1_test REG_BINARY 1234
        """
        XCTAssertEqual(GameLaunchPreparation.webviewValues(in: output), ["MIHOYOSDK_WEBVIEW_RENDER_METHOD_h1573598267", "HOYO_WEBVIEW_RENDER_METHOD_ABTEST_1_test"])
        XCTAssertTrue(GameLaunchPreparation.webviewRegistryKeys(for: .genshinImpact).isEmpty)
        XCTAssertEqual(GameLaunchPreparation.webviewRegistryKeys(for: .honkaiStarRail).count, 2)
    }

    func testZZZLaunchPreflightRecoversInterruptedVulkanStagingUnderExclusiveLease() async throws {
        try XCTSkipUnless(WineRuntimeVariant.wine1122X86_64.isAvailable())
        let gameRoot = try makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: gameRoot) }
        let relativePath = "ZenlessZoneZero_Data/Plugins/x86_64/vulkan-1.dll"
        let dll = gameRoot.appendingPathComponent(relativePath)
        let legacyBackup = dll.appendingPathExtension("bak")
        let managedBackup = dll.appendingPathExtension("miplay-launch-bak")
        try fm.createDirectory(at: dll.deletingLastPathComponent(), withIntermediateDirectories: true)
        let executable = Data("fixture game executable".utf8)
        let official = Data("fixture Vulkan loader".utf8)
        try executable.write(to: gameRoot.appendingPathComponent("ZenlessZoneZero.exe"))
        try official.write(to: legacyBackup)
        try Data("[General]\ngame_version=3.3.0\n".utf8).write(to: gameRoot.appendingPathComponent("config.ini"))
        var manifest = Data()
        for (name, bytes) in [("ZenlessZoneZero.exe", executable), (relativePath, official)] {
            let entry = VersionChecker.PkgVersionEntry(remoteName: name, fileSize: Int64(bytes.count),
                md5: Insecure.MD5.hash(data: bytes).lowercaseHexString)
            manifest.append(try JSONEncoder().encode(entry))
            manifest.append(0x0a)
        }
        try manifest.write(to: gameRoot.appendingPathComponent("pkg_version"))
        let type = GameType.zenlessZoneZero
        let location = GameLocation(gameID: type.rawValue, bookmarkData: Data([1]), lastKnownPath: gameRoot.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, state: .installed, version: "3.3.0",
                        lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: gameRoot, isStale: false) }, refresh: { _, _ in Data([1]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }))
        try await installFixedWineRuntimePair(into: fixture)
        let fs = await fixture.registry.fileSystemRepository
        let validator = PreLaunchValidator(fileSystemRepository: fs,
            systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
            wineRuntimeProvider: WineRuntimeProvider(processManager: ProcessManager(), fileSystemRepository: fs),
            wineVersionManager: fixture.wineManager, integrityVerifier: FileIntegrityVerifier(fileSystemRepository: fs))
        let renderer = GraphicsLaunchSettings(useDirectX12: true, runtimeVariant: .stable)

        // A live reader must prevent renaming a file in the installation.
        do {
            let other = try XCTUnwrap(GameInstallationLease.acquireIfAvailable(at: gameRoot, access: .play))
            let blocked = await validator.validateForLaunch(game: game, graphicsSettings: renderer)
            XCTAssertFalse(blocked.result.isPassed)
            XCTAssertFalse(fm.fileExists(atPath: dll.path))
            XCTAssertEqual(try Data(contentsOf: legacyBackup), official)
            withExtendedLifetime(other) {}
        }
        for backup in [legacyBackup, managedBackup] {
            if backup == managedBackup { try fm.moveItem(at: dll, to: managedBackup) }
            let attempt = await validator.validateForLaunch(game: game, graphicsSettings: renderer)
            XCTAssertTrue(attempt.result.isPassed, attempt.result.errors.map(\.localizedDescription).joined(separator: "\n"))
            XCTAssertEqual(attempt.lease?.access, .install)
            XCTAssertEqual(try Data(contentsOf: dll), official)
            XCTAssertFalse(fm.fileExists(atPath: backup.path))
        }

        // A different external backup must survive a valid launch. If the official DLL
        // subsequently disappears, this backup must never satisfy integrity checking.
        let foreign = Data(repeating: 0x42, count: official.count)
        try foreign.write(to: legacyBackup)
        do {
            let attempt = await validator.validateForLaunch(game: game, graphicsSettings: renderer)
            XCTAssertTrue(attempt.result.isPassed)
            XCTAssertEqual(try Data(contentsOf: dll), official)
            XCTAssertEqual(try Data(contentsOf: legacyBackup), foreign)
        }
        try fm.removeItem(at: dll)
        let missing = await validator.validateForLaunch(game: game, graphicsSettings: renderer)
        XCTAssertFalse(missing.result.isPassed)
        XCTAssertTrue(missing.result.errors.contains { $0.localizedDescription.contains(relativePath) })
        XCTAssertFalse(fm.fileExists(atPath: dll.path))
        XCTAssertEqual(try Data(contentsOf: legacyBackup), foreign)
    }

    private func makeStarRailTemporaryFileFixture() throws -> (root: URL, game: URL, assets: URL, files: [URL]) {
        let root = try makeTemporaryDirectory()
        let game = root.appendingPathComponent("Star Rail")
        let plugins = game.appendingPathComponent("StarRail_Data/Plugins/x86_64")
        let assets = root.appendingPathComponent("assets")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets.appendingPathComponent("jadeite"), withIntermediateDirectories: true)
        for name in LaunchCompatibilityEnvironment.jadeiteFileNames {
            try Data(name.utf8).write(to: assets.appendingPathComponent("jadeite/\(name)"))
        }
        let files = ["vulkan-1.dll", "crashreport.exe"].map { plugins.appendingPathComponent($0) }
        var manifest = Data()
        for file in files {
            let bytes = Data("official \(file.lastPathComponent)".utf8)
            try bytes.write(to: file)
            let entry = VersionChecker.PkgVersionEntry(remoteName: "StarRail_Data/Plugins/x86_64/\(file.lastPathComponent)",
                fileSize: Int64(bytes.count), md5: Insecure.MD5.hash(data: bytes).lowercaseHexString)
            manifest.append(try JSONEncoder().encode(entry))
            manifest.append(0x0a)
        }
        try manifest.write(to: game.appendingPathComponent("pkg_version"))
        return (root, game, assets, files)
    }

    func testStarRailStagesBATHelpersAndRestoresWithoutReplacingConflictingFiles() throws {
        let fixture = try makeStarRailTemporaryFileFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let originalBytes = try fixture.files.map { try Data(contentsOf: $0) }
        let staging = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: fixture.game,
            prefixURL: fixture.root.appendingPathComponent("prefix"), runtimeRootURL: fixture.root.appendingPathComponent("wine"),
            assetRootURL: fixture.assets, stageRenderer: false)
        XCTAssertTrue(LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: .honkaiStarRail, staging: staging).isEmpty)
        XCTAssertEqual(staging.stagedGameFiles.count, 2)
        for file in fixture.files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
        let externalChange = Data("external replacement".utf8)
        try externalChange.write(to: fixture.files[0])
        let pending = LaunchCompatibilityEnvironment.restore(staging.stagedGameFiles)
        XCTAssertEqual(pending.count, 1)
        let pendingFile = try XCTUnwrap(pending.first)
        XCTAssertEqual(try Data(contentsOf: fixture.files[0]), externalChange)
        XCTAssertEqual(try Data(contentsOf: fixture.files[1]), originalBytes[1])
        XCTAssertEqual(try Data(contentsOf: pendingFile.backupURL), originalBytes[0])
        try FileManager.default.removeItem(at: fixture.files[0])
        XCTAssertTrue(LaunchCompatibilityEnvironment.restore(pending).isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.files[0]), originalBytes[0])
    }

    func testStarRailTemporaryFileCollisionPreservesPreviousBackupAndAllowsPartialRollback() throws {
        let fixture = try makeStarRailTemporaryFileFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let backup = URL(fileURLWithPath: fixture.files[0].path + ".miplay-launch-bak")
        let previous = Data("previous launch backup".utf8)
        try previous.write(to: backup)
        let original = try Data(contentsOf: fixture.files[0])
        let staging = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: fixture.game,
            prefixURL: fixture.root.appendingPathComponent("prefix"), runtimeRootURL: fixture.root.appendingPathComponent("wine"),
            assetRootURL: fixture.assets, stageRenderer: false)
        XCTAssertEqual(LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: .honkaiStarRail, staging: staging),
                       ["StarRail_Data/Plugins/x86_64/vulkan-1.dll"])
        XCTAssertEqual(try Data(contentsOf: backup), previous)
        XCTAssertEqual(try Data(contentsOf: fixture.files[0]), original)
        XCTAssertEqual(staging.stagedGameFiles.count, 1)
        XCTAssertTrue(LaunchCompatibilityEnvironment.restore(staging.stagedGameFiles).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.files[1].path))
    }

    func testStarRailPreflightRestoresVerifiedCurrentAndLegacyBackupsAndRejectsInvalidOnes() throws {
        for suffix in [".miplay-launch-bak", ".yaagl-cx-bak", ".bak"] {
            let fixture = try makeStarRailTemporaryFileFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let target = fixture.files[0]
            let bytes = try Data(contentsOf: target)
            let backup = URL(fileURLWithPath: target.path + suffix)
            try FileManager.default.moveItem(at: target, to: backup)
            let restored = try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(gameType: .honkaiStarRail,
                                                                                                  gameDirectory: fixture.game)
            XCTAssertTrue(restored)
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
            try FileManager.default.removeItem(at: target)
            let invalid = Data(repeating: 0x41, count: bytes.count)
            try invalid.write(to: backup)
            XCTAssertThrowsError(try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(gameType: .honkaiStarRail,
                                                                                                        gameDirectory: fixture.game))
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try Data(contentsOf: backup), invalid)
            try FileManager.default.removeItem(at: backup)
            try FileManager.default.createSymbolicLink(at: backup, withDestinationURL: fixture.files[1])
            XCTAssertThrowsError(try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(gameType: .honkaiStarRail,
                                                                                                        gameDirectory: fixture.game))
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        let fixture = try makeStarRailTemporaryFileFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let backups = fixture.files.map { URL(fileURLWithPath: $0.path + ".miplay-launch-bak") }
        for (file, backup) in zip(fixture.files, backups) { try FileManager.default.moveItem(at: file, to: backup) }
        let invalid = Data(repeating: 0x42, count: try Data(contentsOf: backups[1]).count)
        try invalid.write(to: backups[1])
        XCTAssertThrowsError(try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(gameType: .honkaiStarRail,
                                                                                                    gameDirectory: fixture.game))
        for file in fixture.files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
        for backup in backups { XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path)) }
    }

    func testStarRailRejectsSymlinkedHelperDirectories() throws {
        let fixture = try makeStarRailTemporaryFileFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plugins = fixture.files[0].deletingLastPathComponent()
        let external = fixture.root.appendingPathComponent("External Plugins")
        try FileManager.default.moveItem(at: plugins, to: external)
        try FileManager.default.createSymbolicLink(at: plugins, withDestinationURL: external)
        let staging = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: fixture.game,
            prefixURL: fixture.root.appendingPathComponent("prefix"), runtimeRootURL: fixture.root.appendingPathComponent("wine"),
            assetRootURL: fixture.assets, stageRenderer: false)
        XCTAssertEqual(LaunchCompatibilityEnvironment.missingRequiredLaunchAssets(for: .honkaiStarRail, staging: staging).count, 2)
        XCTAssertTrue(staging.stagedGameFiles.isEmpty)
        for file in fixture.files { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        let original = external.appendingPathComponent("vulkan-1.dll")
        let backup = external.appendingPathComponent("vulkan-1.dll.miplay-launch-bak")
        try FileManager.default.moveItem(at: original, to: backup)
        XCTAssertThrowsError(try LaunchCompatibilityEnvironment.restoreGameFilesBeforeVerification(gameType: .honkaiStarRail,
                                                                                                    gameDirectory: fixture.game))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }

    func testStarRailVendorRegistryPreparationUsesManagedPrefixAndPropagatesFailure() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("fake-wine")
        let script = #"""
        #!/bin/sh
        printf '%s\n' "$@" >> "$WINEPREFIX/registry-calls"
        [ ! -f "$WINEPREFIX/fail" ]
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let manager = ProcessManager()
        try await GameLaunchPreparation.prepareStarRailVendorRegistry(wineBinary: binary.path, prefix: root.path, processManager: manager)
        let calls = try String(contentsOf: root.appendingPathComponent("registry-calls"), encoding: .utf8)
        XCTAssertTrue(calls.contains("NGXCore"))
        XCTAssertTrue(calls.contains("C:\\Windows\\System32"))
        XCTAssertEqual(calls.components(separatedBy: "REG_BINARY").count - 1, 2)
        try Data().write(to: root.appendingPathComponent("fail"))
        do {
            try await GameLaunchPreparation.prepareStarRailVendorRegistry(wineBinary: binary.path, prefix: root.path, processManager: manager)
            XCTFail("Registry preparation failures must block launch")
        } catch ProcessManager.ProcessError.exitWithError(let code, _, _) {
            XCTAssertEqual(code, 1)
        }
    }

    func testGameLauncherWaitsForWineChildrenAndPreservesLauncherFailure() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = try XCTUnwrap(Bundle.main.resourceURL?.appendingPathComponent("GameLauncher"))
        let wine = root.appendingPathComponent("wine")
        let server = root.appendingPathComponent("wineserver")
        let marker = root.appendingPathComponent("waited")
        let status = root.appendingPathComponent("status")
        try "#!/bin/sh\nexit 0\n".write(to: wine, atomically: true, encoding: .utf8)
        try "#!/bin/sh\nsleep 0.3\nprintf '%s' \"$1\" > \(shellQuote(marker.path))\n".write(to: server, atomically: true, encoding: .utf8)
        for file in [wine, server] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        let process = ProcessManager()
        _ = try await process.launchAndWait(executablePath: helper.path, arguments: [wine.path, "fake-game"], environment: ["MIPLAY_WAIT_WINESERVER": server.path, "MIPLAY_LAUNCH_STATUS": status.path], timeout: 5)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "-w")
        XCTAssertEqual(try String(contentsOf: status, encoding: .utf8), "exit:0\n")
        try FileManager.default.removeItem(at: marker)
        try "#!/bin/sh\nexit 7\n".write(to: wine, atomically: true, encoding: .utf8)
        do {
            _ = try await process.launchAndWait(executablePath: helper.path, arguments: [wine.path, "fake-game"], environment: ["MIPLAY_WAIT_WINESERVER": server.path, "MIPLAY_LAUNCH_STATUS": status.path], timeout: 5)
            XCTFail("Launcher failure must propagate")
        } catch ProcessManager.ProcessError.exitWithError(let code, _, _) { XCTAssertEqual(code, 7) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try String(contentsOf: status, encoding: .utf8), "exit:7\n")
    }

    // MARK: - 搁置的 MetalFX 选项

    func testSuspendedMetalFXOptionNeverReachesLaunchEnvironment() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let manager = PerformanceOptionManager(
            persistenceStore: store,
            logWriter: LogWriter(fileSystemRepository: GameFileSystemRepository(appSupportDirectory: baseURL))
        )

        // 模拟历史状态：AppData 里 MetalFX 仍是启用 + 自定义系数（实测现场
        // 就是 isEnabled = true / value = 1.5）。
        var data = AppData()
        data.performanceOptions = [
            GameType.genshinImpact.rawValue: [
                PerformanceOptionDTO(id: "metalfx_spatial_upscale", isEnabled: true, value: "1.5"),
                PerformanceOptionDTO(id: "metal_hud", isEnabled: true, value: nil),
            ]
        ]
        try await store.writeAppData(data)
        await manager.loadOptions()

        let options = manager.getOptionsForLaunch(gameId: GameType.genshinImpact.rawValue)
        XCTAssertFalse(
            options.contains { $0.id == "metalfx_spatial_upscale" },
            "搁置的 MetalFX 选项不得进入启动清单"
        )
        XCTAssertFalse(
            options.contains { $0.id == "metal_hud" },
            "Metal HUD 已按用户指令移到「通用设置」，同样不进入每游戏启动清单"
        )
        XCTAssertTrue(options.isEmpty, "搁置选项不得进入启动清单，实际: \(options.map(\.id))")

        let environment = PerformanceOption.launchEnvironment(for: options)
        XCTAssertNil(environment["DXMT_METALFX_SPATIAL_SWAPCHAIN"])
        XCTAssertNil(environment["DXMT_CONFIG"])
        XCTAssertNil(environment["MTL_HUD_ENABLED"])

        // HUD 改由应用级设置下发（通用设置页）。
        XCTAssertEqual(
            GameEnvironmentSettings(metalHUD: true).environmentVariables["MTL_HUD_ENABLED"],
            "1"
        )

        // 选项定义本身保留（代码不删），只是不再暴露/生效。
        let definition = try XCTUnwrap(
            PerformanceOptionManager.defaultOptions.first { $0.id == "metalfx_spatial_upscale" }
        )
        XCTAssertTrue(definition.isSuspended)
        XCTAssertTrue(definition.requiresValue)
        XCTAssertEqual(definition.launchEnvironment()["DXMT_CONFIG"], "d3d11.metalSpatialUpscaleFactor=2;")
    }

    // MARK: - Mac Driver 注册表探测

    func testMacDriverRegistryProbeAvoidsRedundantWineInvocation() throws {
        let prefixURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: prefixURL) }

        // 没有 user.reg：需要写入。
        XCTAssertNil(WineRuntimeProvider.macDriverValue(forKey: "RetinaMode", atPrefixPath: prefixURL.path))

        let registryURL = prefixURL.appendingPathComponent("user.reg")
        try """
        WINE REGISTRY Version 2
        ;; All keys relative to \\User\\S-1-5-21

        [Software\\\\Wine\\\\Mac Driver] 1791227607
        #time=1dd54fd99aab4c6
        "LeftCommandIsCtrl"="n"
        "RetinaMode"="y"

        [Volatile Environment] 1791227586
        "APPDATA"="C:\\\\users\\\\crossover\\\\AppData\\\\Roaming"
        """.write(to: registryURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(
            WineRuntimeProvider.macDriverValue(forKey: "RetinaMode", atPrefixPath: prefixURL.path),
            "y"
        )
        XCTAssertEqual(
            WineRuntimeProvider.macDriverValue(forKey: "LeftCommandIsCtrl", atPrefixPath: prefixURL.path),
            "n"
        )

        // 值不同（RetinaMode=n）时仍需写入。
        try """
        WINE REGISTRY Version 2
        [Software\\\\Wine\\\\Mac Driver] 1791227607
        "RetinaMode"="n"
        """.write(to: registryURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(
            WineRuntimeProvider.macDriverValue(forKey: "RetinaMode", atPrefixPath: prefixURL.path),
            "n"
        )

        // 同名值出现在别的注册表节里不算数。
        try """
        WINE REGISTRY Version 2
        [Software\\\\Wine\\\\Other] 1
        "RetinaMode"="y"
        """.write(to: registryURL, atomically: true, encoding: .utf8)
        XCTAssertNil(WineRuntimeProvider.macDriverValue(forKey: "RetinaMode", atPrefixPath: prefixURL.path))
    }

    // MARK: - 游戏运行设置（通用设置页）

    func testDLSSSettingsMigrationAndFailClosedEnvironment() throws {
        let legacy = Data(#"{"metalHUD":true,"fpsUnlock":false,"retinaMode":false,"leftCommandIsCtrl":true}"#.utf8)
        let settings = try JSONDecoder().decode(GameEnvironmentSettings.self, from: legacy)
        XCTAssertFalse(settings.dlssCompatibility)
        XCTAssertTrue(settings.metalHUD)
        XCTAssertFalse(settings.retinaMode)
        XCTAssertTrue(settings.leftCommandIsCtrl)
        XCTAssertEqual(settings.vendorExtensionEnvironment(assetsReady: true)["DXMT_ENABLE_NVEXT"], "0")

        let enabled = GameEnvironmentSettings(dlssCompatibility: true)
        XCTAssertEqual(enabled.vendorExtensionEnvironment(assetsReady: false)["DXMT_ENABLE_NVEXT"], "0")
        XCTAssertEqual(enabled.vendorExtensionEnvironment(assetsReady: true)["DXMT_ENABLE_NVEXT"], "1")
        XCTAssertEqual(try JSONDecoder().decode(GameEnvironmentSettings.self, from: JSONEncoder().encode(enabled)), enabled)
    }

    func testVendorExtensionsReplaceStaleCopiesOnlyWhenRequested() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = root.appendingPathComponent("assets")
        let runtime = root.appendingPathComponent("runtime")
        let prefix = root.appendingPathComponent("prefix")
        let game = root.appendingPathComponent("game")
        let windows = runtime.appendingPathComponent("lib/wine/x86_64-windows")
        let system32 = prefix.appendingPathComponent("drive_c/windows/system32")
        for directory in [assets.appendingPathComponent("dxmt"), windows, runtime.appendingPathComponent("lib/wine/x86_64-unix"), system32, game] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll", "winemetal.so", "nvapi64.dll", "nvngx.dll"] {
            try Data("bundled-\(name)".utf8).write(to: assets.appendingPathComponent("dxmt/\(name)"))
        }
        for name in ["nvapi64.dll", "nvngx.dll"] {
            try Data("original-runtime".utf8).write(to: windows.appendingPathComponent(name))
            try Data("stale-prefix".utf8).write(to: system32.appendingPathComponent(name))
        }
        let disabled = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: game, prefixURL: prefix, runtimeRootURL: runtime, assetRootURL: assets)
        XCTAssertFalse(disabled.vendorExtensionsReady)
        XCTAssertEqual(try Data(contentsOf: system32.appendingPathComponent("nvngx.dll")), Data("stale-prefix".utf8))
        let enabled = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: game, prefixURL: prefix, runtimeRootURL: runtime, assetRootURL: assets, enableVendorExtensions: true)
        XCTAssertTrue(enabled.vendorExtensionsReady)
        for name in ["nvapi64.dll", "nvngx.dll"] {
            XCTAssertEqual(try Data(contentsOf: windows.appendingPathComponent(name)), Data("bundled-\(name)".utf8))
            XCTAssertEqual(try Data(contentsOf: system32.appendingPathComponent(name)), Data("bundled-\(name)".utf8))
            XCTAssertEqual(try Data(contentsOf: windows.appendingPathComponent(name + ".bak")), Data("original-runtime".utf8))
        }
        try FileManager.default.removeItem(at: assets.appendingPathComponent("dxmt/nvngx.dll"))
        let missing = LaunchCompatibilityEnvironment.stage(gameType: .honkaiStarRail, gameDirectory: game, prefixURL: prefix, runtimeRootURL: runtime, assetRootURL: assets, enableVendorExtensions: true)
        XCTAssertFalse(missing.vendorExtensionsReady)
        XCTAssertTrue(missing.missingAssetNames.contains("nvngx.dll"))
    }

    func testGameEnvironmentSettingsRegistryAndEnvironmentValues() {
        XCTAssertEqual(
            GameEnvironmentSettings(retinaMode: true, leftCommandIsCtrl: false).registryValues,
            ["RetinaMode": "y", "LeftCommandIsCtrl": "n", "AllowImmovableWindows": "n", "CursorClippingLocksWindows": "n"]
        )
        XCTAssertEqual(
            GameEnvironmentSettings(retinaMode: false, leftCommandIsCtrl: true).registryValues,
            ["RetinaMode": "n", "LeftCommandIsCtrl": "y", "AllowImmovableWindows": "n", "CursorClippingLocksWindows": "n"]
        )
        // 默认保持 MiPlay 既有行为：Retina 开、左 Command 不映射、HUD 关（YAAGL 的 Retina 默认相反）。
        XCTAssertEqual(GameEnvironmentSettings().registryValues,
                       ["RetinaMode": "y", "LeftCommandIsCtrl": "n", "AllowImmovableWindows": "n", "CursorClippingLocksWindows": "n"])
        XCTAssertEqual(GameEnvironmentSettings().environmentVariables, [:])

        // Metal HUD 通过启动环境变量下发；只开 HUD，使用系统默认面板
        // （用户指令：不再覆盖 ELEMENTS/SCALE 成最小尺寸纯 FPS）。
        XCTAssertEqual(
            GameEnvironmentSettings(metalHUD: true).environmentVariables,
            ["MTL_HUD_ENABLED": "1"]
        )

        // AppData 往返保留设置。
        let settings = GameEnvironmentSettings(metalHUD: true, retinaMode: false, leftCommandIsCtrl: true)
        let data = AppData(gameEnvironmentSettings: settings)
        let decoded = try? JSONDecoder().decode(AppData.self, from: JSONEncoder().encode(data))
        XCTAssertEqual(decoded?.gameEnvironmentSettings, settings)
        // 旧 AppData（无该字段）解码为默认值。
        let legacy = try? JSONDecoder().decode(AppData.self, from: Data(#"{"schemaVersion":4,"games":[]}"#.utf8))
        XCTAssertEqual(legacy?.gameEnvironmentSettings, GameEnvironmentSettings())
    }

    // MARK: - 子进程环境过滤

    func testChildEnvironmentFiltersMetalDebugVariablesAndKeepsExplicitOverrides() {
        let base: [String: String] = [
            "PATH": "/usr/bin",
            "MTL_DEBUG_LAYER": "1",
            "METAL_DEVICE_WRAPPER_TYPE": "1",
            "MTL_CAPTURE_ENABLED": "1",
            "MIPLAY_ALLOWED_RUNTIME_VARIABLES": "MTL_DEBUG_LAYER",
            "HOME": "/Users/tester",
        ]
        let filtered = ProcessManager.filteredChildEnvironment(base: base)
        XCTAssertNil(filtered["MTL_DEBUG_LAYER"])
        XCTAssertNil(filtered["METAL_DEVICE_WRAPPER_TYPE"])
        XCTAssertNil(filtered["MTL_CAPTURE_ENABLED"])
        XCTAssertNil(filtered[ApplicationLauncher.runtimeVariableAllowlistKey])
        XCTAssertEqual(filtered["PATH"], "/usr/bin")
        XCTAssertEqual(filtered["HOME"], "/Users/tester")

        // 显式覆盖值（我们自己的 HUD 选项）在过滤之后合并，不被打掉。
        let withHUD = ProcessManager.filteredChildEnvironment(
            base: base,
            overrides: ["MTL_HUD_ENABLED": "1", "WINEPREFIX": "/tmp/prefix"]
        )
        XCTAssertEqual(withHUD["MTL_HUD_ENABLED"], "1")
        XCTAssertEqual(withHUD["WINEPREFIX"], "/tmp/prefix")
        XCTAssertNil(withHUD["MTL_DEBUG_LAYER"])

        XCTAssertEqual(
            Set(ProcessManager.developmentOnlyMetalVariables(in: base)),
            ["MTL_DEBUG_LAYER", "METAL_DEVICE_WRAPPER_TYPE", "MTL_CAPTURE_ENABLED"]
        )
    }

    // MARK: - 原神启动调用

    func testGenshinLaunchInvocationUsesSteamStubAndFallsBackToDirectCloudArguments() throws {
        let prefixURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: prefixURL) }
        let executablePath = "/tmp/game/YuanShen.exe"

        // 现状（国服 7.1.0 实测）：直启会被 HoYoKProtect 内核驱动挡住
        // （WDFLDR.SYS 缺失 → initDriver Failed），必须走 Steam 兼容存根。
        XCTAssertTrue(LaunchCompatibilityEnvironment.usesSteamCompatibilityStub(for: .genshinImpact))

        let steamURL = prefixURL.appendingPathComponent("drive_c/windows/system32/steam.exe")
        try FileManager.default.createDirectory(
            at: steamURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: steamURL)

        let staged = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .genshinImpact,
            executablePath: executablePath,
            prefixURL: prefixURL
        )
        XCTAssertEqual(staged.program, "C:\\windows\\system32\\steam.exe")
        // 7.2.0 的 HoYoKProtect 经存根转发时同样需要这组云端参数，
        // 因此存根路径和直启回退都带上 directLaunchArguments。
        XCTAssertEqual(staged.arguments, ["Z:\\tmp\\game\\YuanShen.exe"]
                       + ["-platform_type", "CLOUD_THIRD_PARTY_PC", "-is_cloud", "1"])

        // 存根缺失时回退到直启；两条路径共用同一组云平台参数（对照 YAAGL hk4e 的 config.bat）。
        let barePrefix = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: barePrefix) }
        let direct = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .genshinImpact,
            executablePath: executablePath,
            prefixURL: barePrefix
        )
        XCTAssertEqual(direct.program, executablePath)
        XCTAssertEqual(
            direct.arguments,
            ["-platform_type", "CLOUD_THIRD_PARTY_PC", "-is_cloud", "1"]
        )

        // 绝区零共用 Steam 兼容入口；崩铁保持独立的 Jadeite 路径。
        let zzz = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .zenlessZoneZero,
            executablePath: "/tmp/game/ZenlessZoneZero.exe",
            prefixURL: prefixURL
        )
        XCTAssertEqual(zzz.program, "C:\\windows\\system32\\steam.exe")
        XCTAssertEqual(zzz.arguments, ["Z:\\tmp\\game\\ZenlessZoneZero.exe"])
        let hsr = LaunchCompatibilityEnvironment.launchInvocation(gameType: .honkaiStarRail, executablePath: "/tmp/Star Rail/StarRail.exe", prefixURL: prefixURL)
        XCTAssertTrue(hsr.program.hasSuffix("\\MiPlay\\Jadeite\\jadeite.exe"))
        XCTAssertEqual(hsr.arguments, ["Z:\\tmp\\Star Rail\\StarRail.exe", "--", "-disable-gpu-skinning"])
    }

    func testPetitPlanetUsesStockBrowserRendering() throws {
        XCTAssertNil(LaunchCompatibilityEnvironment.additionalEnvironment(for: .petitPlanet)["MIPLAY_PETIT_WEBVIEW"])
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        for tag in ["wineforge-11.22-0.6.0.9", "wineforge-12.0-rc2-0.6.11"] {
            for module in ["wine", "winemac.so"] {
                let file = assets.appendingPathComponent("wine-window/\(tag)/\(module)")
                let bytes = try Data(contentsOf: file)
                XCTAssertNil(bytes.range(of: Data("MIPLAY_PETIT_WEBVIEW".utf8)), file.path)
            }
        }
    }

    func testPetitPlanetDirectRouteIgnoresStagedSteamStub() throws {
        let prefixURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: prefixURL) }
        let steamURL = prefixURL.appendingPathComponent("drive_c/windows/system32/steam.exe")
        try FileManager.default.createDirectory(
            at: steamURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data().write(to: steamURL)

        let profile = LaunchCompatibilityEnvironment.profile(for: .petitPlanet)
        XCTAssertEqual(profile.route, .direct)
        XCTAssertFalse(profile.usesSteamStub)
        XCTAssertFalse(LaunchCompatibilityEnvironment.usesSteamCompatibilityStub(for: .petitPlanet))
        XCTAssertTrue(LaunchCompatibilityEnvironment.usesSteamCompatibilityStub(for: .genshinImpact))

        let invocation = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .petitPlanet,
            executablePath: "/games/PetitPlanet.exe",
            prefixURL: prefixURL
        )
        XCTAssertEqual(invocation.program, "/games/PetitPlanet.exe")
        XCTAssertTrue(invocation.arguments.isEmpty)
    }

    func testDirectX12LaunchArgumentsRequireZZZAndCapableRendererAndFollowGameExecutable() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stagedPrefix = root.appendingPathComponent("staged-prefix")
        let barePrefix = root.appendingPathComponent("bare-prefix")
        let steam = stagedPrefix.appendingPathComponent("drive_c/windows/system32/steam.exe")
        try FileManager.default.createDirectory(at: steam.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: steam)
        XCTAssertEqual(LaunchCompatibilityEnvironment.profile(for: .zenlessZoneZero).directX12LaunchArgument, "-use-d3d12")
        XCTAssertNil(LaunchCompatibilityEnvironment.profile(for: .genshinImpact).directX12LaunchArgument)
        XCTAssertNil(LaunchCompatibilityEnvironment.profile(for: .honkaiStarRail).directX12LaunchArgument)

        for gameType in GameType.allCases {
            let executable = "/tmp/game/\(gameType.rawValue).exe"
            for prefix in [stagedPrefix, barePrefix] {
                let baseline = LaunchCompatibilityEnvironment.launchInvocation(
                    gameType: gameType, executablePath: executable, prefixURL: prefix
                )
                for renderer in GameRenderer.allCases {
                    for requested in [false, true] {
                        let invocation = LaunchCompatibilityEnvironment.launchInvocation(
                            gameType: gameType, executablePath: executable, prefixURL: prefix,
                            renderer: renderer, useDirectX12: requested
                        )
                        let enabled = gameType == .zenlessZoneZero && renderer != .dxmt && requested
                        XCTAssertEqual(invocation.program, baseline.program)
                        XCTAssertEqual(invocation.arguments, baseline.arguments + (enabled ? ["-use-d3d12"] : []),
                                       "\(gameType), \(renderer), requested=\(requested), staged=\(prefix == stagedPrefix)")
                        XCTAssertFalse(invocation.arguments.contains("-force-d3d11"))
                        if enabled {
                            XCTAssertEqual(invocation.arguments, prefix == stagedPrefix
                                           ? ["Z:\\tmp\\game\\ZenlessZoneZero.exe", "-use-d3d12"]
                                           : ["-use-d3d12"])
                        }
                    }
                }
            }
        }
    }

    // MARK: - staging 跳过未变化拷贝

    func testStagingSkipsUnchangedCopiesOnSecondPass() async throws {
        let gameDirectory = try makeTemporaryDirectory()
        let prefixURL = try makeTemporaryDirectory()
        let runtimeURL = try makeTemporaryDirectory()
        let assetRootURL = try makeTemporaryDirectory()
        defer {
            for url in [gameDirectory, prefixURL, runtimeURL, assetRootURL] {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: prefixURL.appendingPathComponent("drive_c/windows/system32"),
            withIntermediateDirectories: true
        )
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll", "winemetal.so"] {
            try fileManager.createDirectory(
                at: runtimeURL.appendingPathComponent("lib/wine/x86_64-windows"),
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: runtimeURL.appendingPathComponent("lib/wine/x86_64-unix"),
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: assetRootURL.appendingPathComponent("dxmt"),
                withIntermediateDirectories: true
            )
            try Data("stub".utf8).write(to: assetRootURL.appendingPathComponent("dxmt/\(name)"))
            try Data("pristine".utf8).write(
                to: runtimeURL.appendingPathComponent("lib/wine/x86_64-windows/\(name)")
            )
        }
        try Data("driver".utf8).write(to: gameDirectory.appendingPathComponent("HoYoKProtect.sys"))

        try fileManager.createDirectory(at: prefixURL.appendingPathComponent("drive_c/windows/syswow64"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: assetRootURL.appendingPathComponent("protonextras"), withIntermediateDirectories: true)
        for name in ["steam64.exe", "steam32.exe", "lsteamclient64.dll", "lsteamclient32.dll"] {
            try Data(name.utf8).write(to: assetRootURL.appendingPathComponent("protonextras/\(name)"))
        }

        let first = LaunchCompatibilityEnvironment.stage(
            gameType: .zenlessZoneZero,
            gameDirectory: gameDirectory,
            prefixURL: prefixURL,
            runtimeRootURL: runtimeURL,
            assetRootURL: assetRootURL
        )
        XCTAssertGreaterThan(first.stagedFileCount, 0, "首次 staging 需要落盘")
        XCTAssertTrue(first.missingAssetNames.isEmpty)

        let second = LaunchCompatibilityEnvironment.stage(
            gameType: .zenlessZoneZero,
            gameDirectory: gameDirectory,
            prefixURL: prefixURL,
            runtimeRootURL: runtimeURL,
            assetRootURL: assetRootURL
        )
        XCTAssertEqual(second.stagedFileCount, 0, "内容未变化时不应重复拷贝")
        XCTAssertTrue(second.missingAssetNames.isEmpty)

        // 源被替换后必须重新拷贝。
        try Data("driver-v2".utf8).write(to: gameDirectory.appendingPathComponent("HoYoKProtect.sys"))
        let third = LaunchCompatibilityEnvironment.stage(
            gameType: .zenlessZoneZero,
            gameDirectory: gameDirectory,
            prefixURL: prefixURL,
            runtimeRootURL: runtimeURL,
            assetRootURL: assetRootURL
        )
        XCTAssertEqual(third.stagedFileCount, 1, "只有变化的文件被重新拷贝")
    }

    // MARK: - 图标区服判定

    func testGameIconRegionResolutionFollowsInstallConfig() throws {
        let installURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: installURL) }

        try "[General]\nuapc={\"hk4e_cn\":{\"uapc\":\"\"}}\n".write(
            to: installURL.appendingPathComponent("config.ini"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            GameIconProvider.region(for: .genshinImpact, installPath: installURL.path),
            .china
        )

        try "[General]\nuapc={\"nap_global\":{\"uapc\":\"\"}}\n".write(
            to: installURL.appendingPathComponent("config.ini"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            GameIconProvider.region(for: .zenlessZoneZero, installPath: installURL.path),
            .global
        )

        // 没有 config.ini 时按国服可执行文件名回退（原神国服是 YuanShen.exe）。
        let fallbackURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fallbackURL) }
        try Data().write(to: fallbackURL.appendingPathComponent("YuanShen.exe"))
        XCTAssertEqual(
            GameIconProvider.region(for: .genshinImpact, installPath: fallbackURL.path),
            .china
        )
        XCTAssertEqual(
            Set(GameIconProvider.candidateBizIDs(for: .honkaiStarRail)),
            ["hkrpg_cn", "hkrpg_global"]
        )
    }

    // MARK: - 资产来源解析（随包资源优先）

    func testAssetSourceResolutionPrefersBundledAssetsAndFallsBackToAppSupport() throws {
        let bundled = try makeTemporaryDirectory()
        let appSupport = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: bundled)
            try? FileManager.default.removeItem(at: appSupport)
        }
        let fileManager = FileManager.default

        func writeDXMTMarker(into root: URL) throws {
            try fileManager.createDirectory(
                at: root.appendingPathComponent("dxmt"),
                withIntermediateDirectories: true
            )
            try Data("dll".utf8).write(to: root.appendingPathComponent("dxmt/d3d11.dll"))
        }

        // 两处都没有可用资产 → 无解（调用方回退到 App Support 路径继续报缺失资产）。
        XCTAssertNil(LaunchCompatibilityEnvironment.resolveAssetSourceRoot(
            candidates: [bundled, appSupport],
            fileManager: fileManager
        ))

        // 只有 App Support 有 → 用 App Support（历史安装/手工替换）。
        try writeDXMTMarker(into: appSupport)
        XCTAssertEqual(
            LaunchCompatibilityEnvironment.resolveAssetSourceRoot(
                candidates: [bundled, appSupport],
                fileManager: fileManager
            ),
            appSupport
        )

        // 随包资源存在 → 优先随包（删掉 App Support 后的干净安装走这条）。
        try writeDXMTMarker(into: bundled)
        XCTAssertEqual(
            LaunchCompatibilityEnvironment.resolveAssetSourceRoot(
                candidates: [bundled, appSupport],
                fileManager: fileManager
            ),
            bundled
        )

        // 只有目录、没有 dxmt/d3d11.dll 的候选不算可用。
        let emptyRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: emptyRoot) }
        try fileManager.createDirectory(
            at: emptyRoot.appendingPathComponent("dxmt"),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(
            LaunchCompatibilityEnvironment.resolveAssetSourceRoot(
                candidates: [emptyRoot, appSupport],
                fileManager: fileManager
            ),
            appSupport
        )
    }

    // MARK: - 启动准备阶段

    func testStartupChecksLocatedGameEvenWhenLegacyPreferenceWasDisabled() async throws {
        let key = "gameUpdateNotificationsEnabled"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        let location = try GameFileSystemRepository().makeGameLocation(
            gameID: GameType.genshinImpact.rawValue, for: directory
        )
        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact,
                        location: location, state: .installed, version: nil,
                        lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game], latestVersions: [.genshinImpact: "1.3.0"])
        let viewModel = LibraryViewModel(
            gameRegistry: fixture.registry,
            launchOrchestrator: fixture.launchOrchestrator,
            backgroundMediaService: nil,
            persistenceStore: fixture.persistence,
            taskScheduler: fixture.scheduler,
            logWriter: fixture.logger
        )

        await viewModel.initialize()
        let tasks = await fixture.scheduler.allTaskSnapshots()
        let check = try XCTUnwrap(tasks.first { $0.type == .versionCheck && $0.gameId == game.id })
        let result = try await waitForTask(check.id, scheduler: fixture.scheduler)
        XCTAssertEqual(result.state, .completed)
    }

    func testWinePreparationRateLimitFailureHasReadableMessage() {
        let detail = "Wine 来源 officialGitHub 的 API 访问被拒绝: forbidden; response={\"message\":\"API rate limit exceeded for 192.0.2.1\"}; rateLimitRemaining=0; rateLimitReset=1793609721"
        let message = WinePreparationFailurePresentation.message(detail)
        let rateLimit = "GitHub rate limit reached. Try again later. Devices sharing a public IP also share its request limit."
        XCTAssertEqual(message, rateLimit)
        XCTAssertFalse(message.contains("192.0.2.1"))
        XCTAssertEqual(WinePreparationFailurePresentation.message("磁盘空间不足"), "Free up disk space, then retry.")
        XCTAssertEqual(WinePreparationFailurePresentation.message("forbidden; rateLimitRemaining=0"), rateLimit)
        XCTAssertEqual(WinePreparationFailurePresentation.message("Serveur inaccessible"), "Wine setup did not finish. Select Retry to try again.")
    }

    func testCompletedSetupPresentsBootConsoleOnEachNewAppLaunch() async throws {
        let suite = "MiPlay.BootConsoleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(baseURL: directory)
        try await store.writeAppData(AppData())

        let session = FirstLaunchSession(defaults: defaults)
        session.restore(from: store)
        XCTAssertEqual(session.phase, .completed)
        XCTAssertTrue(session.needsBootConsole)

        let closedWindow = Task { await session.presentBootConsole() }
        closedWindow.cancel()
        await closedWindow.value
        XCTAssertTrue(session.needsBootConsole)

        await session.presentBootConsole()
        XCTAssertFalse(session.needsBootConsole)
        let nextLaunch = FirstLaunchSession(defaults: defaults)
        nextLaunch.restore(from: store)
        XCTAssertTrue(nextLaunch.needsBootConsole)
    }

    func testFirstLaunchWaitsForConsentAndRemembersCompletedSetup() async throws {
        let suite = "MiPlay.FirstLaunchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(baseURL: root)
        let session = FirstLaunchSession(defaults: defaults)
        session.restore(from: store)
        XCTAssertEqual(session.phase, .choosingWine)
        XCTAssertFalse(session.needsBootConsole)

        let fixture = try await makeScheduler(store: store, networkProvider: makeWineNetwork(catalogStatus: 403))
        let settings = SettingsViewModel(systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
                                        gameRegistry: fixture.registry, fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root),
                                        taskScheduler: fixture.scheduler,
                                        performanceOptionManager: PerformanceOptionManager(persistenceStore: store, logWriter: fixture.logger))
        let library = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                       backgroundMediaService: nil, persistenceStore: store, taskScheduler: fixture.scheduler,
                                       logWriter: fixture.logger, wineVersionManager: fixture.wineManager)
        await session.loadSelection(settings: settings)
        let tasksBeforeConsent = await fixture.scheduler.allTaskSnapshots()
        XCTAssertFalse(tasksBeforeConsent.contains { $0.type == .wineRuntimeSetup || $0.type == .backgroundMediaLoad })
        let reopened = FirstLaunchSession(defaults: defaults)
        reopened.restore(from: store)
        XCTAssertEqual(reopened.phase, .choosingWine, "Existing preferences must still lead to the Wine configuration")
        XCTAssertFalse(reopened.needsBootConsole)

        await session.prepareResources(settings: settings, library: library)
        XCTAssertNotNil(library.startupFailureDetail)
        session.finish(library: library)
        XCTAssertEqual(session.phase, .wineSetup)
        let resumed = FirstLaunchSession(defaults: defaults)
        resumed.restore(from: store)
        XCTAssertEqual(resumed.phase, .wineSetup)
        XCTAssertFalse(resumed.needsBootConsole)
        let saved = try await store.readAppData()
        XCTAssertNil(saved.lastSelectedGame)

        // A setup saved by earlier releases may already contain a game preference.
        let lastGame = GameType.honkaiStarRail.rawValue
        try await store.updateAppData { $0.lastSelectedGame = lastGame }
        // WineForge now installs from a pinned signed image, so the retry
        // succeeds by starting from an installed fixed runtime pair instead of
        // reconfiguring the network mock.
        try await installFixedWineRuntimePair(into: fixture)
        await resumed.prepareResources(settings: settings, library: library)
        XCTAssertFalse(library.isPreparingStartup, library.startupFailure ?? "")
        resumed.finish(library: library)
        XCTAssertEqual(resumed.phase, .completed)
        resumed.restore(from: store)
        XCTAssertFalse(resumed.needsBootConsole, "Finishing setup must go straight to the library in every window")
        let nextLaunch = FirstLaunchSession(defaults: defaults)
        nextLaunch.restore(from: store)
        XCTAssertEqual(nextLaunch.phase, .completed)
        XCTAssertTrue(nextLaunch.needsBootConsole)
        let completed = try await store.readAppData()
        XCTAssertEqual(completed.lastSelectedGame, lastGame)
    }

    func testFirstDownloadWaitsForBackgroundButAllowsEntryAfterMediaFailure() async throws {
        let suite = "MiPlay.FirstDownloadTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(baseURL: root)
        let session = FirstLaunchSession(defaults: defaults)
        session.restore(from: store)

        let gate = DispatchGroup()
        MockURLProtocol.configure { _ in .init(data: Data(), statusCode: 503, deliveryGate: gate) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let network = NetworkDownloadProvider(session: URLSession(configuration: config))
        let fixture = try await makeScheduler(store: store, networkProvider: network)
        let settings = SettingsViewModel(systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
                                        gameRegistry: fixture.registry, fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root),
                                        taskScheduler: fixture.scheduler,
                                        performanceOptionManager: PerformanceOptionManager(persistenceStore: store, logWriter: fixture.logger))
        let library = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                       backgroundMediaService: fixture.backgroundMediaService, persistenceStore: store,
                                       taskScheduler: fixture.scheduler, logWriter: fixture.logger)
        await session.loadSelection(settings: settings)
        gate.enter()
        let download = Task { await session.prepareResources(settings: settings, library: library) }
        do {
            defer { gate.leave() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while library.isPreparingStartup && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(library.isPreparingStartup)
            session.finish(library: library)
            XCTAssertEqual(session.phase, .wineSetup)
        }
        await download.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if case .failed = library.firstRunMediaState { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .failed = library.firstRunMediaState else { return XCTFail("An unavailable background must be reported") }
        session.finish(library: library)
        XCTAssertEqual(session.phase, .completed)
    }

    func testExistingLibrarySkipsFirstRunWineSetup() async throws {
        let suite = "MiPlay.FirstLaunchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PersistenceStore(baseURL: root)
        try await store.writeAppData(AppData(lastSelectedGame: GameType.honkaiStarRail.rawValue))
        let session = FirstLaunchSession(defaults: defaults)
        session.restore(from: store)
        XCTAssertEqual(session.phase, .completed)
        let saved = try await store.readAppData()
        XCTAssertEqual(saved.lastSelectedGame, GameType.honkaiStarRail.rawValue)
    }

    func testStartupPreparationProjectsProgressSeparatelyFromPrimaryAction() async throws {
        let fixture = try await makeScheduler()
        let viewModel = LibraryViewModel(
            gameRegistry: fixture.registry,
            launchOrchestrator: fixture.launchOrchestrator,
            // 不注入媒体服务，避免真实下载与转码。
            backgroundMediaService: nil,
            persistenceStore: fixture.persistence,
            taskScheduler: fixture.scheduler,
            logWriter: fixture.logger
        )

        XCTAssertEqual(viewModel.startupPhase, .preparingWine)
        XCTAssertTrue(viewModel.isPreparingStartup)
        XCTAssertNotNil(viewModel.startupOperationProgress)
        XCTAssertNil(viewModel.startupFailureDetail)
        XCTAssertFalse(viewModel.primaryButtonState.isEnabled)
        XCTAssertFalse(viewModel.primaryButtonState.isLoading)
        XCTAssertNil(viewModel.primaryButtonState.action)
        XCTAssertNil(viewModel.primaryOperationProgress)
        XCTAssertNil(viewModel.primaryDetail)

        await viewModel.initialize()

        XCTAssertEqual(viewModel.startupPhase, .ready)
        XCTAssertFalse(viewModel.isPreparingStartup)
        XCTAssertFalse(viewModel.primaryButtonState.isLoading)
        XCTAssertNil(viewModel.startupDetail)
        XCTAssertNil(viewModel.startupOperationProgress)
        XCTAssertNil(viewModel.startupFailureDetail)
        let startupLines = viewModel.startupLogLines
        XCTAssertEqual(startupLines.filter { $0.step == "settings" }.map(\.status), [.running, .succeeded])
        XCTAssertEqual(startupLines.filter { $0.step == "library" }.map(\.status), [.running, .succeeded])
        XCTAssertFalse(startupLines.contains { $0.step == "wine" }, "No Wine setup was configured in this fixture")
        let lineIDs = startupLines.map(\.id)
        XCTAssertEqual(lineIDs, lineIDs.sorted())
        XCTAssertEqual(Set(lineIDs).count, lineIDs.count)
    }

    func testStartupMediaFinishesWhileWinePreparesAndStartupFailureOffersRetry() async throws {
        // A slow pinned-image download keeps the Wine task running while the
        // media tasks finish; it then fails on the pinned size mismatch.
        let slowArchive = try makeWineArchive(fillerBytes: 20_000)
        let fixture = try await makeScheduler(
            networkProvider: makeWineNetwork(archive: slowArchive, chunkDelay: 0.5)
        )
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("background.png")
        try Data("local background".utf8).write(to: image)
        try await fixture.persistence.updateAppData { data in
            for game in GameType.allCases {
                data.backgroundModes[game.rawValue] = BackgroundMediaService.BackgroundMode.custom.rawValue
                data.customImagePaths[game.rawValue] = image.path
            }
        }
        let viewModel = LibraryViewModel(
            gameRegistry: fixture.registry,
            launchOrchestrator: fixture.launchOrchestrator,
            backgroundMediaService: fixture.backgroundMediaService,
            persistenceStore: fixture.persistence,
            taskScheduler: fixture.scheduler,
            logWriter: fixture.logger,
            wineVersionManager: fixture.wineManager
        )
        let initialization = Task { await viewModel.initialize() }
        let deadline = ContinuousClock.now + .seconds(5)
        var overlapped = false
        while ContinuousClock.now < deadline {
            let tasks = await fixture.scheduler.allTaskSnapshots()
            let mediaFinished = tasks.filter { $0.type == .backgroundMediaLoad && $0.state == .completed }.count == GameType.allCases.count
            let wineRunning = tasks.contains { $0.type == .wineRuntimeSetup && $0.state == .running }
            if mediaFinished && wineRunning {
                overlapped = true
                break
            }
            if viewModel.isInitialized { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(overlapped, "素材应在 Wine 尚未完成时准备完毕")
        XCTAssertEqual(viewModel.startupPhase, .preparingWine)
        XCTAssertTrue(viewModel.isPreparingStartup)
        await initialization.value
        XCTAssertNotNil(viewModel.startupFailure)
        XCTAssertTrue(viewModel.isPreparingStartup, "素材已完成也不能放行失败的 Wine 环境")
        XCTAssertNotNil(viewModel.startupFailureDetail)
        XCTAssertNil(viewModel.startupOperationProgress)
        XCTAssertFalse(viewModel.primaryButtonState.isEnabled)
        XCTAssertNil(viewModel.primaryButtonState.action)
        XCTAssertNil(viewModel.primaryDetail)
        let failedWineLines = viewModel.startupLogLines.filter { $0.step == "wine" }
        XCTAssertEqual(failedWineLines.map(\.status), [.running, .failed])
        XCTAssertTrue(failedWineLines.last?.message.isEmpty == false)

        // WineForge installs from a pinned signed image; the retry succeeds by
        // starting from an installed fixed runtime pair.
        try await installFixedWineRuntimePair(into: fixture)
        let retry = Task { await viewModel.retryStartupPreparation() }
        let retryDeadline = ContinuousClock.now + .seconds(2)
        while viewModel.startupFailureDetail != nil, ContinuousClock.now < retryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(viewModel.startupFailureDetail)
        XCTAssertNil(viewModel.primaryButtonState.action)
        await retry.value

        XCTAssertEqual(viewModel.startupPhase, .ready, viewModel.startupFailure ?? "")
        XCTAssertFalse(viewModel.isPreparingStartup)
        XCTAssertNil(viewModel.startupFailureDetail)
        XCTAssertNil(viewModel.startupOperationProgress)
        let retriedWineLines = viewModel.startupLogLines.filter { $0.step == "wine" }
        XCTAssertEqual(retriedWineLines.map(\.status), [.running, .failed, .running, .succeeded])
        XCTAssertEqual(Array(retriedWineLines.prefix(failedWineLines.count)), failedWineLines)
        // The retry now short-circuits through the already-installed fixed
        // runtime pair; the wine log sequence above still proves one failed
        // attempt followed by a successful one.
    }

    func testStartupShowsStillWhileVideoRunsAndPublishesFinishedVideoAfterGameSwitch() async throws {
        let directory = try makeTemporaryDirectory()
        let gate = directory.appendingPathComponent("release-video")
        defer {
            try? Data().write(to: gate)
            try? FileManager.default.removeItem(at: directory)
        }
        let script = directory.appendingPathComponent("ffmpeg.sh")
        try Data(#"""
        #!/bin/sh
        control="$(dirname "$0")"
        for last; do :; done
        case "$last" in
          *.mp4)
            touch "$control/video-started"
            count=0
            while [ ! -f "$control/release-video" ] && [ "$count" -lt 200 ]; do
              sleep 0.05
              count=$((count + 1))
            done
            [ -f "$control/release-video" ] || exit 42
            printf 'finished-video' > "$last"
            ;;
          *) exit 43 ;;
        esac
        """#.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let metadata = Self.backgroundResponseJSON(
            groupIDs: ["progressive"], videoURLs: ["progressive": "https://example.com/video.webm"]
        )
        MockURLProtocol.configure { request in
            if request.url?.lastPathComponent == "getAllGameBasicInfo" { return .init(data: metadata) }
            return .init(data: request.url?.pathExtension == "webp" ? Self.backgroundWebPFixture : Data("media".utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let fixture = try await makeScheduler(
            networkProvider: NetworkDownloadProvider(session: URLSession(configuration: configuration)),
            backgroundFFmpegPath: script.path
        )
        let model = LibraryViewModel(
            gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
            backgroundMediaService: fixture.backgroundMediaService, persistenceStore: fixture.persistence,
            taskScheduler: fixture.scheduler, logWriter: fixture.logger
        )
        let initialization = Task { await model.initialize() }
        let deadline = ContinuousClock.now + .seconds(5)
        while (!model.isInitialized || !FileManager.default.fileExists(atPath: directory.appendingPathComponent("video-started").path)),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let enteredBeforeVideoCompleted = model.isInitialized
        // Release even on failure so the pre-change implementation terminates
        // cleanly instead of leaving the fixture process running.
        if !enteredBeforeVideoCompleted { try Data().write(to: gate) }
        await initialization.value
        XCTAssertTrue(enteredBeforeVideoCompleted, "Startup must not wait for the video encoder")
        XCTAssertEqual(model.startupPhase, .ready)
        XCTAssertFalse(model.isPreparingStartup)
        XCTAssertNotNil(model.backgroundMedia[.genshinImpact]?.imagePath)
        XCTAssertTrue(model.backgroundMedia[.genshinImpact]?.imagePath.hasSuffix("background.webp") == true)
        XCTAssertNil(model.backgroundMedia[.genshinImpact]?.videoPath)
        let snapshots = await fixture.scheduler.allTaskSnapshots()
        let mediaTask = try XCTUnwrap(snapshots.first {
            $0.type == .backgroundMediaLoad && $0.gameId == GameType.genshinImpact.rawValue
        })
        XCTAssertEqual(mediaTask.state, .running, "The scheduler must keep owning the unfinished video")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("video-started").path))

        model.selectGame(id: GameType.honkaiStarRail.rawValue)
        try Data().write(to: gate)
        let finished = try await waitForTask(mediaTask.id, scheduler: fixture.scheduler)
        XCTAssertEqual(finished.state, .completed)
        let publicationDeadline = ContinuousClock.now + .seconds(2)
        while model.backgroundMedia[.genshinImpact]?.videoPath == nil, ContinuousClock.now < publicationDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(model.backgroundMedia[.genshinImpact]?.videoPath,
                        "Task completion must update non-selected games without another reload")
        XCTAssertEqual(model.selectedGameId, GameType.honkaiStarRail.rawValue)
        model.selectGame(id: GameType.genshinImpact.rawValue)
        XCTAssertNotNil(model.backgroundMedia[.genshinImpact]?.videoPath,
                        "Switching back must display the completed video")
    }

    func testStartupDisplaysCachedBackgroundBeforeAPIRespondsAndSwitchesWhenReady() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let replacementRequested = directory.appendingPathComponent("replacement-requested")
        let metadata = Self.backgroundResponseJSON(groupIDs: ["new"])
        let (model, fixture, previous) = try await makeCachedBackgroundStartup { request in
            if request.url?.lastPathComponent == "getAllGameBasicInfo" {
                return .init(data: metadata, delay: 1)
            }
            try? Data().write(to: replacementRequested)
            return .init(data: Self.backgroundWebPFixture, delay: 0.5)
        }

        await model.initialize()

        XCTAssertEqual(model.startupPhase, .ready)
        XCTAssertFalse(model.isPreparingStartup)
        XCTAssertEqual(model.backgroundMedia[.genshinImpact]?.imagePath, previous.path)
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: replacementRequested.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacementRequested.path))
        let visibleWhileDownloading = try XCTUnwrap(model.backgroundMedia[.genshinImpact]?.imagePath)
        XCTAssertFalse(visibleWhileDownloading.hasSuffix("/new/background.webp"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: visibleWhileDownloading)), Self.backgroundWebPFixture)

        let tasks = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .backgroundMediaLoad }
        let replacement = try XCTUnwrap(tasks.first { $0.gameId == GameType.genshinImpact.rawValue })
        for task in tasks { _ = try await waitForTask(task.id, scheduler: fixture.scheduler) }
        let result = try await fixture.scheduler.taskSnapshot(id: replacement.id)
        XCTAssertEqual(result.state, .completed)
        let updated = try XCTUnwrap(model.backgroundMedia[.genshinImpact]?.imagePath)
        XCTAssertTrue(updated.hasSuffix("/new/background.webp"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: updated)), Self.backgroundWebPFixture)
    }

    func testStartupKeepsCachedBackgroundWhenAPIRequestFails() async throws {
        let (model, fixture, previous) = try await makeCachedBackgroundStartup { _ in
            .init(data: Data(), statusCode: 503)
        }

        await model.initialize()

        XCTAssertEqual(model.startupPhase, .ready)
        _ = try await waitForStartupBackgroundTasks(fixture)
        XCTAssertEqual(model.backgroundMedia[.genshinImpact]?.imagePath, previous.path)
        XCTAssertEqual(try Data(contentsOf: previous), Self.backgroundWebPFixture)
    }

    func testStartupRestoresOldBackgroundAfterSameGroupReplacementFails() async throws {
        let gameID = GameType.genshinImpact.rawValue
        let metadata = Self.backgroundResponseJSON(
            groupIDs: ["previous"], resourceURLs: ["previous": "https://example.com/replacement.webp"]
        )
        let (model, fixture, previous) = try await makeCachedBackgroundStartup { request in
            if request.url?.lastPathComponent == "getAllGameBasicInfo" {
                return .init(data: metadata)
            }
            return .init(data: Data(), statusCode: 503)
        }

        await model.initialize()
        let results = try await waitForStartupBackgroundTasks(fixture)
        let replacement = try XCTUnwrap(results.first { $0.gameId == gameID })
        XCTAssertEqual(replacement.state, .failed)
        let logDeadline = ContinuousClock.now + .seconds(2)
        while !model.startupLogLines.contains(where: { $0.step == "background" && $0.status == .failed }),
              ContinuousClock.now < logDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.startupLogLines.filter { $0.step == "background" }.map(\.status), [.background, .failed])
        XCTAssertEqual(model.startupPhase, .ready, "A background refresh failure must not block launch")
        XCTAssertNil(model.startupFailureDetail)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.path), "The old group must have been reconciled")
        let preserved = try XCTUnwrap(model.backgroundMedia[.genshinImpact]?.imagePath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preserved)), Self.backgroundWebPFixture)

        let service = fixture.backgroundMediaService
        await service.waitForRetainedBackgrounds(for: gameID)
        let restarted = BackgroundMediaService(
            mediaTranscoder: service.mediaTranscoder,
            mediaCacheManager: service.mediaCacheManager,
            networkProvider: service.networkProvider,
            persistenceStore: fixture.persistence,
            logWriter: fixture.logger
        )
        await restarted.loadSettings()
        await restarted.restoreCachedMedia(preferredGameID: gameID)
        guard case .ready(let restoredPath, false) = restarted.getMediaState(for: gameID) else {
            return XCTFail("A new session must display the old background after the failed replacement")
        }
        XCTAssertEqual(restoredPath, preserved)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: restoredPath)), Self.backgroundWebPFixture)
    }

    private func waitForStartupBackgroundTasks(_ fixture: SchedulerFixture) async throws -> [ScheduledTask] {
        let deadline = ContinuousClock.now + .seconds(5)
        var tasks = [ScheduledTask]()
        while ContinuousClock.now < deadline {
            tasks = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .backgroundMediaLoad }
            if tasks.count == GameType.allCases.count { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tasks.count, GameType.allCases.count)
        var results = [ScheduledTask]()
        for task in tasks { results.append(try await waitForTask(task.id, scheduler: fixture.scheduler)) }
        return results
    }

    private func makeCachedBackgroundStartup(
        respondingWith response: @escaping @Sendable (URLRequest) -> MockURLProtocol.Response
    ) async throws -> (LibraryViewModel, SchedulerFixture, URL) {
        MockURLProtocol.configure(handler: response)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let fixture = try await makeScheduler(
            networkProvider: NetworkDownloadProvider(session: URLSession(configuration: configuration))
        )
        let gameID = GameType.genshinImpact.rawValue
        let previousGroup = "previous"
        try await fixture.persistence.updateAppData { data in
            data.lastSelectedGame = gameID
            data.lastCachedBackgroundIds[gameID] = previousGroup
            data.backgroundModes[gameID] = BackgroundMediaService.BackgroundMode.static.rawValue
        }
        let service = fixture.backgroundMediaService
        let previous = await service.cacheURL(
            gameId: gameID, backgroundId: previousGroup, type: .background, ext: "webp"
        )
        try Self.backgroundWebPFixture.write(to: previous)
        let fingerprint = BackgroundMediaService.BackgroundGroupFingerprint(
            groupID: previousGroup, type: "BACKGROUND_TYPE_STATIC", version: previousGroup,
            backgroundIdentity: "https://example.com/previous.webp", videoIdentity: nil, themeIdentity: nil
        )
        await service.persistCollectionFingerprint(
            .init(sourceID: "hoyoPlay", groups: [fingerprint]), for: gameID
        )
        let model = LibraryViewModel(
            gameRegistry: fixture.registry,
            launchOrchestrator: fixture.launchOrchestrator,
            backgroundMediaService: service,
            persistenceStore: fixture.persistence,
            taskScheduler: fixture.scheduler,
            logWriter: fixture.logger
        )
        return (model, fixture, previous)
    }

    func testMetalHUDPresetsRoundTripAndConfigureLaunch() throws {
        XCTAssertEqual(MetalHUDPreset.allCases.map(\.rawValue), ["FPS", "Lite", "Default", "Rich", "Full"])
        for preset in MetalHUDPreset.allCases {
            var settings = GameEnvironmentSettings(metalHUD: true, metalHUDPreset: preset)
            let variables = settings.environmentVariables
            XCTAssertEqual(variables["MTL_HUD_ENABLED"], "1")
            XCTAssertEqual(variables["MTL_HUD_ELEMENTS"] ?? "Lite", preset.rawValue)
            settings.metalHUD = false
            XCTAssertTrue(settings.environmentVariables.isEmpty)
            let data = try JSONEncoder().encode(settings)
            var saved = try JSONDecoder().decode(GameEnvironmentSettings.self, from: data)
            XCTAssertEqual(saved.metalHUDPreset, preset)
            saved.metalHUD = true
            XCTAssertEqual(saved.environmentVariables, variables)
        }
        let legacy = try JSONDecoder().decode(GameEnvironmentSettings.self, from: Data(#"{"metalHUD":true}"#.utf8))
        XCTAssertEqual(legacy.metalHUDPreset, .lite)
    }

    func testGameEnvironmentTogglesApplySynchronouslyAndPersist() async throws {
        let fixture = try await makeScheduler()
        let viewModel = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(),
            wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory()),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(
                persistenceStore: fixture.persistence,
                logWriter: fixture.logger
            )
        )
        await viewModel.loadSettings()

        // 默认：HUD 关、Retina 开、左 Command 不映射。
        XCTAssertEqual(
            viewModel.gameEnvironmentSettings,
            GameEnvironmentSettings(metalHUD: false, retinaMode: true, leftCommandIsCtrl: false)
        )

        // 保留的开关同步生效（Toggle 不回弹）。
        XCTAssertTrue(try JSONDecoder().decode(GameEnvironmentSettings.self, from: Data("{}".utf8)).immersiveWindow)
        viewModel.applyImmersiveWindow(false)
        XCTAssertFalse(viewModel.gameEnvironmentSettings.immersiveWindow)
        viewModel.applyMetalHUD(true)
        viewModel.applyMetalHUDPreset(.rich)
        XCTAssertEqual(viewModel.gameEnvironmentSettings.metalHUDPreset, .rich)
        XCTAssertTrue(viewModel.gameEnvironmentSettings.metalHUD)
        viewModel.applyRetinaMode(false)
        XCTAssertFalse(viewModel.gameEnvironmentSettings.retinaMode)
        viewModel.applyLeftCommandIsCtrl(true)
        XCTAssertTrue(viewModel.gameEnvironmentSettings.leftCommandIsCtrl)

        // 后台持久化落到 AppData；注册表写入发生在下次准备 prefix / 启动游戏时，
        // HUD 环境变量在下次启动游戏时注入。
        let expected = GameEnvironmentSettings(
            metalHUD: true,
            metalHUDPreset: .rich,
            retinaMode: false,
            immersiveWindow: false,
            leftCommandIsCtrl: true
        )
        let deadline = Date().addingTimeInterval(3)
        var persisted = GameEnvironmentSettings()
        while Date() < deadline {
            persisted = try await fixture.persistence.readAppData().gameEnvironmentSettings
            if persisted == expected { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(
            persisted,
            expected,
            "开关状态必须持久化，否则下次启动游戏时不会生效"
        )
    }

    /// 隔离诊断：下载器必须持续产出进度（不是只有首尾两个值）。
    /// 进度来源为 `URLSessionTask.countOfBytesReceived` 轮询（见
    /// `NetworkDownloadProvider.download` 注释：KVO 只有首尾几个值）。
    func testNetworkDownloadProviderEmitsContinuousProgress() async throws {
        let payload = Data(repeating: 0x5a, count: 512 * 1024)
        let provider = try makeDownloadNetwork(
            response: MockURLProtocol.Response(data: payload, chunkDelay: 0.02)
        )
        let destination = try makeTemporaryDirectory().appendingPathComponent("payload.bin")
        var values: [Double] = []
        var transfers: [String] = []
        let stream = await provider.download(
            from: URL(string: "https://github.com/yaagl/anime-game-wine/releases/download/x/wine.tar.xz")!,
            to: destination.path
        )
        for await progress in stream {
            values.append(progress.fractionCompleted)
            transfers.append("\(progress.bytesReceived)/\(progress.totalBytes)")
        }
        XCTAssertGreaterThanOrEqual(
            Set(values).count,
            3,
            "下载必须持续上报进度，实际: \(values)；字节: \(Set(transfers).sorted())"
        )
    }


    // MARK: - bundle 组装：图标挂载

    func testPrepareAppBundleAttachesCachedIcon() throws {
        let assetRootURL = try makeTemporaryDirectory()
        let launcherRootURL = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: assetRootURL)
            try? FileManager.default.removeItem(at: launcherRootURL)
        }
        let launcherURL = launcherRootURL.appendingPathComponent("GameLauncher")
        try Data("launcher-binary".utf8).write(to: launcherURL)

        // 主界面缓存存在（由 GameIconProvider 生成）→ 环境里带上原始方图。
        let iconURL = GameIconAssets.cacheURL(
            for: .genshinImpact,
            assetRootURL: assetRootURL
        )
        let rawIconData = try Data(contentsOf: XCTUnwrap(GameIconAssets.bundledURL(for: .genshinImpact)))
        try FileManager.default.createDirectory(
            at: iconURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try rawIconData.write(to: iconURL)

        // Dock 缓存存在 → bundle 必须带上圆角网格图标和 CFBundleIconFile。
        let dockIconURL = GameIconAssets.dockCacheURL(
            for: .genshinImpact,
            assetRootURL: assetRootURL
        )
        let dockIconData = try Data(contentsOf: XCTUnwrap(GameIconAssets.bundledDockURL(for: .genshinImpact)))
        try FileManager.default.createDirectory(
            at: dockIconURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try dockIconData.write(to: dockIconURL)

        let bundle = try XCTUnwrap(GameAppRegistration.prepareAppBundle(
            gameType: .genshinImpact,
            assetRootURL: assetRootURL,
            launcherResourceURL: launcherURL
        ))
        let bundleIconURL = bundle.bundleURL.appendingPathComponent("Contents/Resources/AppIcon.icns")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleIconURL.path))
        XCTAssertEqual(try Data(contentsOf: bundleIconURL), dockIconData)

        let plist = try XCTUnwrap(
            NSDictionary(contentsOf: bundle.bundleURL.appendingPathComponent("Contents/Info.plist"))
        )
        XCTAssertEqual(plist["CFBundleIconFile"] as? String, "AppIcon")
        XCTAssertEqual(plist["CFBundleName"] as? String, L10n.text("原神"))
        XCTAssertEqual(plist["LSUIElement"] as? Bool, true)

        let windowEnvironment = GameAppRegistration.gameWindowEnvironment(
            for: .genshinImpact, executablePath: "/Games/原神/YuanShen.exe", assetRootURL: assetRootURL
        )
        XCTAssertEqual(windowEnvironment["MIPLAY_GUI_GAME_EXECUTABLE"], #"Z:\Games\原神\YuanShen.exe"#)
        XCTAssertEqual(windowEnvironment["MIPLAY_GUI_GAME_NAME"], L10n.text("原神"))
        XCTAssertEqual(windowEnvironment["MIPLAY_GUI_GAME_ICON"], iconURL.path)
        XCTAssertEqual(windowEnvironment["WINEDLLPATH"], "")

        let runtimeURL = assetRootURL.appendingPathComponent("runtime")
        let runtimeUnix = runtimeURL.appendingPathComponent("lib/wine/x86_64-unix")
        try FileManager.default.createDirectory(at: runtimeUnix, withIntermediateDirectories: true)
        let nativeLoader = runtimeUnix.appendingPathComponent("wine")
        let ntdll = runtimeUnix.appendingPathComponent("ntdll.so")
        let assetURL = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
            .appendingPathComponent("wine-window/wine-crossover-11.0-1-signed/wine")
        try FileManager.default.copyItem(at: assetURL, to: nativeLoader)
        try Data("ntdll-module".utf8).write(to: ntdll)
        let gameWindow = try XCTUnwrap(GameAppRegistration.prepareGameWindowBundle(
            gameType: .genshinImpact, executablePath: "/Games/原神/YuanShen.exe",
            runtimeRootURL: runtimeURL, launchApp: bundle, assetRootURL: assetRootURL
        ))
        let gameWindowExecutable = gameWindow.executableURL
        let macOS = gameWindowExecutable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let gameWindowInfo = try XCTUnwrap(NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")))
        XCTAssertEqual(gameWindowInfo["CFBundleExecutable"] as? String, "YuanShen.exe")
        XCTAssertEqual(gameWindowInfo["CFBundleIconFile"] as? String, "AppIcon")
        XCTAssertNil(gameWindowInfo["LSUIElement"])
        XCTAssertNil(gameWindowInfo["LSApplicationCategoryType"])
        let loaderAttributes = try FileManager.default.attributesOfItem(atPath: nativeLoader.path)
        let executableAttributes = try FileManager.default.attributesOfItem(atPath: gameWindowExecutable.path)
        XCTAssertEqual(executableAttributes[.systemFileNumber] as? NSNumber, loaderAttributes[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(gameWindow.runtimeNTDLLURL, ntdll)
        XCTAssertFalse(FileManager.default.fileExists(atPath: macOS.appendingPathComponent("ntdll.so").path))
        XCTAssertEqual(try Data(contentsOf: contents.appendingPathComponent("Resources/AppIcon.icns")), dockIconData)
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", contents.deletingLastPathComponent().path]
        try verify.run()
        verify.waitUntilExit()
        XCTAssertEqual(verify.terminationStatus, 0)

        // 二次组装是幂等的（入口程序与图标都未变化，不应破坏现有 bundle）。
        let second = try XCTUnwrap(GameAppRegistration.prepareAppBundle(
            gameType: .genshinImpact,
            assetRootURL: assetRootURL,
            launcherResourceURL: launcherURL
        ))
        XCTAssertEqual(second.bundleURL, bundle.bundleURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleIconURL.path))

        // 没有图标缓存时，后台 App 和 Wine 均使用随包图标。
        let emptyAssetRootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: emptyAssetRootURL) }
        let offlineBundle = try XCTUnwrap(GameAppRegistration.prepareAppBundle(
            gameType: .zenlessZoneZero,
            assetRootURL: emptyAssetRootURL,
            launcherResourceURL: launcherURL
        ))
        let offlinePlist = try XCTUnwrap(
            NSDictionary(contentsOf: offlineBundle.bundleURL.appendingPathComponent("Contents/Info.plist"))
        )
        let offlineRawIconURL = try XCTUnwrap(GameIconAssets.bundledURL(for: .zenlessZoneZero))
        let offlineDockIconURL = try XCTUnwrap(GameIconAssets.bundledDockURL(for: .zenlessZoneZero))
        XCTAssertEqual(offlinePlist["CFBundleIconFile"] as? String, "AppIcon")
        XCTAssertEqual(
            try Data(contentsOf: offlineBundle.bundleURL.appendingPathComponent("Contents/Resources/AppIcon.icns")),
            try Data(contentsOf: offlineDockIconURL)
        )
        XCTAssertEqual(GameAppRegistration.gameWindowEnvironment(
            for: .zenlessZoneZero, executablePath: "/Games/ZenlessZoneZero.exe", assetRootURL: emptyAssetRootURL
        )["MIPLAY_GUI_GAME_ICON"], offlineRawIconURL.path)
    }

    func testWineCompatibilityCatalogResolvesSharedArtifactsAndRejectsInvalidProfiles() throws {
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let forgeTag = WineRuntimeVariant.wine1122X86_64.runtimeTag
        let catalog = try Data(contentsOf: assets.appendingPathComponent("wine-compatibility.json"))
        let decoded = WineCompatibilityCatalog.decode(catalog)
        // One WineForge profile ships per adapted release.
        XCTAssertTrue(decoded.keys.contains(forgeTag))
        for profile in decoded.values {
            for artifact in profile.bundledArtifacts(in: assets).values {
                XCTAssertTrue(FileManager.default.isReadableFile(atPath: artifact.path))
            }
        }
        XCTAssertNil(decoded[forgeTag]?.artifact(.exit, in: assets))
        XCTAssertEqual(decoded[forgeTag]?.exitCleanupBuiltIn, true)
        XCTAssertEqual(decoded[forgeTag]?.graphicsEnvironment, .componentDirectories)
        XCTAssertEqual(decoded[forgeTag]?.prefixBootstrap.dllOverrides, "winemenubuilder.exe=d;mscoree,mshtml=d")
        // WineForge's window driver now carries the memory-diagnostics hook.
        XCTAssertEqual(decoded[forgeTag]?.providesMemoryDiagnostics, true)
        XCTAssertFalse(WineCompatibilityCatalog.supportsLSFG(runtimeTag: forgeTag, backend: .dxmt))
        XCTAssertFalse(WineCompatibilityCatalog.supportsLSFG(runtimeTag: "unregistered", backend: .dxmt))

        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: catalog) as? [String: Any])
        var entries = try XCTUnwrap(document["profiles"] as? [String: [String: Any]])
        var forge = try XCTUnwrap(entries[forgeTag])
        var artifacts = try XCTUnwrap(forge["artifacts"] as? [String: String])
        artifacts["audio"] = "wine-audio/\(forgeTag)/winecoreaudio.so"
        forge["artifacts"] = artifacts
        entries[forgeTag] = forge
        document["profiles"] = entries
        let resolved = WineCompatibilityCatalog.decode(try JSONSerialization.data(withJSONObject: document))
        XCTAssertNotNil(resolved[forgeTag]?.artifact(.audio, in: assets))

        artifacts["audio"] = "../outside.so"
        forge["artifacts"] = artifacts
        entries[forgeTag] = forge
        document["profiles"] = entries
        let unsafe = WineCompatibilityCatalog.decode(try JSONSerialization.data(withJSONObject: document))
        XCTAssertNil(unsafe[forgeTag])
    }

    func testGameAppRegistrationRebuildsTheSameWindowAppForEachSelectedWineProfile() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assetRoot = root.appendingPathComponent("RuntimeAssets")
        let iconURL = try XCTUnwrap(GameIconAssets.bundledURL(for: .genshinImpact))
        _ = try Data(contentsOf: iconURL)
        let dockIconData = try Data(
            contentsOf: XCTUnwrap(GameIconAssets.bundledDockURL(for: .genshinImpact))
        )
        let bundledAssets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        var windowExecutable: String?
        for variant in WineRuntimeVariant.selectableCases where !variant.usesARM64Graphics {
            let tag = variant.runtimeTag
            let profile = try XCTUnwrap(WineCompatibilityCatalog.profile(for: tag))
            let registration = try XCTUnwrap(profile.windowRegistration)
            let runtime = root.appendingPathComponent(tag)
            let unix = runtime.appendingPathComponent("lib/wine/x86_64-unix")
            try FileManager.default.createDirectory(at: unix, withIntermediateDirectories: true)
            let loader = unix.appendingPathComponent("wine")
            let ntdll = unix.appendingPathComponent("ntdll.so")
            let patch = try XCTUnwrap(profile.artifact(.windowLoader, in: bundledAssets))
            try FileManager.default.copyItem(at: patch, to: loader)
            try Data().write(to: ntdll)
            let result = GameAppRegistration.prepare(
                gameType: .genshinImpact, executablePath: "/Games/Genshin/YuanShen.exe",
                runtimeRootURL: runtime, assetRootURL: assetRoot, profile: profile,
                driverApplied: registration.entryPoint == .driver, loaderApplied: true
            )
            XCTAssertTrue(result.windowBundlePrepared)
            if registration.usesGameIdentityEnvironment {
                XCTAssertEqual(result.environment["MIPLAY_GUI_GAME_ICON"], iconURL.path)
                XCTAssertEqual(result.environment["MIPLAY_GUI_GAME_NAME"], L10n.text("原神"))
            } else {
                // Loader-only drivers take name and icon from the signed bundle.
                XCTAssertNil(result.environment["MIPLAY_GUI_GAME_ICON"])
                XCTAssertNil(result.environment["MIPLAY_GUI_GAME_NAME"])
            }
            XCTAssertEqual(result.environment["MIPLAY_GUI_GAME_RUNTIME_NTDLL"], ntdll.path)
            XCTAssertEqual(result.environment["WINEDLLPATH"], registration.usesCrossOverLoaderPaths ? "" : nil)
            let executable = try XCTUnwrap(result.environment["MIPLAY_GUI_GAME_BUNDLE_EXECUTABLE"])
            let contents = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent()
            XCTAssertEqual(try Data(contentsOf: contents.appendingPathComponent("Resources/AppIcon.icns")), dockIconData)
            if let windowExecutable { XCTAssertEqual(executable, windowExecutable) }
            windowExecutable = executable
            let loaderID = try FileManager.default.attributesOfItem(atPath: loader.path)[.systemFileNumber] as? NSNumber
            let bundleID = try FileManager.default.attributesOfItem(atPath: executable)[.systemFileNumber] as? NSNumber
            XCTAssertNotNil(loaderID)
            XCTAssertEqual(bundleID, loaderID)
        }
        XCTAssertNil(WineCompatibilityCatalog.profile(for: WineRuntimeVariant.wine1122ARM64.runtimeTag))
    }

    // MARK: - runtime 探针缓存

    func testRuntimeVerificationProbeRunsOncePerBinaryFingerprint() async throws {
        let versionsRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: versionsRoot) }
        let counterURL = try makeTemporaryDirectory().appendingPathComponent("probe-count")
        defer { try? FileManager.default.removeItem(at: counterURL.deletingLastPathComponent()) }

        let runtimeRoot = versionsRoot
            .appendingPathComponent("WineVersions", isDirectory: true)
            .appendingPathComponent(WineVersionManager.fixedRuntimeTag, isDirectory: true)
        let binURL = runtimeRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binURL, withIntermediateDirectories: true)
        let wineURL = binURL.appendingPathComponent("wine")
        try """
        #!/bin/sh
        echo probe >> "\(counterURL.path)"
        echo wine-11.0
        """.write(to: wineURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wineURL.path)

        let provider = WineRuntimeProvider(
            processManager: ProcessManager(),
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        )
        let runtime = ManagedWineRuntime(tagName: WineVersionManager.fixedRuntimeTag, rootURL: runtimeRoot)

        _ = try await provider.load(runtime: runtime)
        _ = try await provider.load(runtime: runtime)
        _ = try await provider.load(runtime: runtime)
        XCTAssertEqual(probeCount(at: counterURL), 1, "同一 binary（路径+大小+修改时间）只探针一次")

        // binary 被替换（修改时间变化）后必须重新探针。
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)],
            ofItemAtPath: wineURL.path
        )
        _ = try await provider.load(runtime: runtime)
        XCTAssertEqual(probeCount(at: counterURL), 2)
    }

    private func probeCount(at url: URL) -> Int {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return content.split(whereSeparator: \.isNewline).count
    }

    // MARK: - 侧栏官方游戏图标

    func testGameIconsFallBackToBundledArtworkWhenCacheIsMissingOrCorrupt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiPlayIconTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("GameIcons", isDirectory: true),
            withIntermediateDirectories: true
        )

        XCTAssertTrue(
            LibraryViewModel.cachedGameIconURLs(assetRootURL: root).isEmpty,
            "空缓存目录不应产生任何图标"
        )
        var bundledIcons = Set<URL>()
        for gameType in GameType.allCases {
            let bundled = try XCTUnwrap(GameIconAssets.bundledURL(for: gameType))
            XCTAssertTrue(GameIconAssets.isUsable(bundled))
            XCTAssertEqual(GameIconAssets.resolvedURL(for: gameType, assetRootURL: root), bundled)
            bundledIcons.insert(bundled)
        }
        XCTAssertEqual(bundledIcons.count, GameType.allCases.count)

        let target = GameIconAssets.cacheURL(
            for: .genshinImpact,
            assetRootURL: root
        )
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let bundled = try XCTUnwrap(GameIconAssets.bundledURL(for: .genshinImpact))
        try Data("corrupt-icns".utf8).write(to: target)
        XCTAssertEqual(GameIconAssets.resolvedURL(for: .genshinImpact, assetRootURL: root), bundled)
        XCTAssertTrue(LibraryViewModel.cachedGameIconURLs(assetRootURL: root).isEmpty)

        try Data(contentsOf: bundled).write(to: target, options: .atomic)
        XCTAssertEqual(GameIconAssets.resolvedURL(for: .genshinImpact, assetRootURL: root), target)

        let urls = LibraryViewModel.cachedGameIconURLs(assetRootURL: root)
        XCTAssertEqual(urls.count, 1)
        XCTAssertEqual(urls[.genshinImpact], target)
        XCTAssertNil(urls[.zenlessZoneZero])
    }

    // MARK: - 窗口身份与图标失效

    func testBundleVersionTracksArtworkAndWindowBundleIdentifierIsStable() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let launcherRoot = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: launcherRoot) }
        let launcherURL = launcherRoot.appendingPathComponent("GameLauncher")
        try Data("launcher-binary".utf8).write(to: launcherURL)

        // Two valid but different icons must produce different versions, so
        // LaunchServices/Dock reload changed artwork instead of reusing it.
        let genshin = try XCTUnwrap(GameIconAssets.bundledURL(for: .genshinImpact))
        let zzz = try XCTUnwrap(GameIconAssets.bundledURL(for: .zenlessZoneZero))
        let genshinData = try Data(contentsOf: genshin)
        let genshinVersion = GameIconAssets.bundleVersion(iconData: genshinData, displayName: "原神")
        let zzzVersion = GameIconAssets.bundleVersion(
            iconData: try Data(contentsOf: zzz), displayName: "绝区零")
        XCTAssertNotEqual(genshinVersion, zzzVersion)
        XCTAssertEqual(genshinVersion, GameIconAssets.bundleVersion(
            iconData: genshinData, displayName: "原神"))
        XCTAssertTrue(genshinVersion.hasPrefix("2."))

        let bundle = try XCTUnwrap(GameAppRegistration.prepareAppBundle(
            gameType: .genshinImpact, assetRootURL: root, launcherResourceURL: launcherURL))
        let plist = try XCTUnwrap(NSDictionary(
            contentsOf: bundle.bundleURL.appendingPathComponent("Contents/Info.plist")))
        // The app bundle carries the rounded Dock artwork, not the launcher-UI square.
        let dockIcon = try XCTUnwrap(GameIconAssets.bundledDockURL(for: .genshinImpact))
        let dockVersion = GameIconAssets.bundleVersion(
            iconData: try Data(contentsOf: dockIcon), displayName: "原神")
        XCTAssertEqual(plist["CFBundleVersion"] as? String, dockVersion)
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, dockVersion)

        XCTAssertEqual(GameAppRegistration.windowBundleIdentifier(for: .petitPlanet),
                       "dev.miplay.game.PetitPlanet.window")
        XCTAssertEqual(ApplicationLauncher.windowBundleIdentifier(for: .petitPlanet),
                       GameAppRegistration.windowBundleIdentifier(for: .petitPlanet))
    }

    func testWineForgeIdentityIsBundleOnlyWhileBrandedProfilesKeepNameEnvironment() throws {
        let forge = try XCTUnwrap(WineCompatibilityCatalog.profile(
            for: WineRuntimeVariant.wine1122X86_64.runtimeTag))
        let stable = try XCTUnwrap(WineCompatibilityCatalog.profile(
            for: WineRuntimeVariant.stable.runtimeTag))
        XCTAssertEqual(forge.windowRegistration?.usesGameIdentityEnvironment, false)
        // `.stable` is WineForge now; both resolve to the loader-only profile.
        XCTAssertEqual(stable.windowRegistration?.usesGameIdentityEnvironment, false)

        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let envWith = GameAppRegistration.gameWindowEnvironment(
            for: .genshinImpact, executablePath: "/Games/YuanShen.exe", assetRootURL: root)
        XCTAssertEqual(envWith["MIPLAY_GUI_GAME_NAME"], "原神")
        XCTAssertNotNil(envWith["MIPLAY_GUI_GAME_ICON"])
        XCTAssertNotNil(envWith["MIPLAY_GUI_GAME_EXECUTABLE"])

        let envWithout = GameAppRegistration.gameWindowEnvironment(
            for: .genshinImpact, executablePath: "/Games/YuanShen.exe", assetRootURL: root,
            providesGameIdentity: false)
        XCTAssertNil(envWithout["MIPLAY_GUI_GAME_NAME"])
        XCTAssertNil(envWithout["MIPLAY_GUI_GAME_ICON"])
        XCTAssertNotNil(envWithout["MIPLAY_GUI_GAME_EXECUTABLE"])
    }
}

extension MiPlayCoreTests {
    private func makeGraphicsDeploymentFixture(at root: URL) throws -> (URL, URL, GraphicsComponentStore.Component, GraphicsComponentStore.Component) {
        let runtime = root.appendingPathComponent("runtime")
        let prefix = root.appendingPathComponent("prefix")
        let dxmt = root.appendingPathComponent("dxmt")
        let gptk = root.appendingPathComponent("gptk")
        func write(_ url: URL, _ value: String) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(value.utf8).write(to: url)
        }
        for name in ["d3d10", "d3d10core", "d3d11", "d3d12", "d3d12core", "dxgi", "winemetal", "nvapi64", "nvngx"] {
            try write(runtime.appendingPathComponent("lib/wine/x86_64-windows/\(name).dll"), "wine-\(name)")
            try write(prefix.appendingPathComponent("drive_c/windows/system32/\(name).dll"), "prefix-\(name)")
        }
        try write(runtime.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll.bak"), "pristine-d3d11")
        try write(runtime.appendingPathComponent("lib/wine/x86_64-unix/winemetal.so"), "wine-winemetal")
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll", "winemetal.so", "nvapi64.dll", "nvngx.dll"] {
            try write(dxmt.appendingPathComponent(name), "dxmt-\(name)")
        }
        for name in ["d3d10", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx-on-metalfx"] {
            try write(gptk.appendingPathComponent("wine/x86_64-windows/\(name).dll"), "gptk-\(name)")
        }
        try write(gptk.appendingPathComponent("external/libd3dshared.dylib"), "gptk-bridge")
        return (runtime, prefix, .init(backend: .dxmt, id: "dxmt", displayName: "DXMT", directoryURL: dxmt),
                .init(backend: .gptk, id: "gptk", displayName: "GPTK", directoryURL: gptk))
    }

    func testGraphicsDeploymentRoundTripRestoresFilesAndRemovesPreviousBackendBridges() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let pe = runtime.appendingPathComponent("lib/wine/x86_64-windows")
        let unix = runtime.appendingPathComponent("lib/wine/x86_64-unix")
        let system32 = prefix.appendingPathComponent("drive_c/windows/system32")
        _ = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime, prefixURL: prefix, enableVendorExtensions: true)
        XCTAssertEqual(try String(contentsOf: pe.appendingPathComponent("d3d11.dll"), encoding: .utf8), "dxmt-d3d11.dll")
        _ = try GraphicsRuntimeDeployment.stage(component: gptk, runtimeRootURL: runtime, prefixURL: prefix, enableVendorExtensions: false)
        XCTAssertEqual(try String(contentsOf: pe.appendingPathComponent("d3d11.dll"), encoding: .utf8), "gptk-d3d11")
        XCTAssertEqual(try String(contentsOf: system32.appendingPathComponent("d3d11.dll"), encoding: .utf8), "pristine-d3d11")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pe.appendingPathComponent("nvapi64.dll").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unix.appendingPathComponent("winemetal.so").path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: unix.appendingPathComponent("d3d11.so").path),
                       gptk.directoryURL.appendingPathComponent("external/libd3dshared.dylib").resolvingSymlinksInPath().path)
        _ = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime, prefixURL: prefix, enableVendorExtensions: false)
        XCTAssertEqual(try String(contentsOf: pe.appendingPathComponent("d3d11.dll"), encoding: .utf8), "dxmt-d3d11.dll")
        XCTAssertFalse(FileManager.default.fileExists(atPath: unix.appendingPathComponent("d3d11.so").path))
        let legacyJournal = prefix.appendingPathComponent(ExperimentalDXMTDeployment.journalName)
        try FileManager.default.createDirectory(at: legacyJournal, withIntermediateDirectories: false)
        XCTAssertThrowsError(try GraphicsRuntimeDeployment.recoverPending(runtimeRootURL: runtime, prefixURL: prefix))
        XCTAssertTrue(GraphicsRuntimeDeployment.hasPendingRecovery(prefixURL: prefix))
        XCTAssertTrue(ExperimentalDXMTDeployment.hasPendingRecovery(prefixURL: prefix))
        try FileManager.default.removeItem(at: legacyJournal)
        try GraphicsRuntimeDeployment.recoverPending(runtimeRootURL: runtime, prefixURL: prefix)
        try GraphicsRuntimeDeployment.recoverPending(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try String(contentsOf: pe.appendingPathComponent("d3d11.dll"), encoding: .utf8), "wine-d3d11")
        XCTAssertEqual(try String(contentsOf: system32.appendingPathComponent("d3d11.dll"), encoding: .utf8), "prefix-d3d11")
        XCTAssertEqual(try String(contentsOf: pe.appendingPathComponent("nvapi64.dll"), encoding: .utf8), "wine-nvapi64")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.appendingPathComponent(".miplay-graphics-deployment").path))
    }

    func testGraphicsDeploymentUsesAppleVendorPairAndDoesNotMutateOnIncompleteInput() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let output = try GraphicsRuntimeDeployment.stage(component: gptk, runtimeRootURL: runtime, prefixURL: prefix, enableVendorExtensions: true)
        XCTAssertTrue(output.vendorExtensionsReady)
        let nvngx = prefix.appendingPathComponent("drive_c/windows/system32/nvngx.dll")
        XCTAssertEqual(try String(contentsOf: nvngx, encoding: .utf8), "gptk-nvngx-on-metalfx")
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try FileManager.default.removeItem(at: dxmt.directoryURL.appendingPathComponent("dxgi.dll"))
        XCTAssertThrowsError(try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime, prefixURL: prefix, enableVendorExtensions: false))
        XCTAssertEqual(try String(contentsOf: runtime.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll"), encoding: .utf8), "wine-d3d11")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.appendingPathComponent(".miplay-graphics-deployment").path))
    }

    func testWindowDriverDeploymentSkipsUnknownWineWithoutChangingIt() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, _) = try makeGraphicsDeploymentFixture(at: root)
        let driver = runtime.appendingPathComponent("lib/wine/x86_64-unix/winemac.so")
        let replacement = root.appendingPathComponent("window-patch.so")
        try Data("different-wine-version".utf8).write(to: driver)
        try Data("replacement".utf8).write(to: replacement)
        let result = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineArtifacts: [.windowDriver: replacement])
        XCTAssertFalse(result.wineWindowDriverApplied)
        XCTAssertEqual(try String(contentsOf: driver, encoding: .utf8), "different-wine-version")
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try String(contentsOf: driver, encoding: .utf8), "different-wine-version")
    }

    /// Optional integration check: copy only the stock driver into an isolated
    /// fixture. It never changes or starts the supplied Wine installation.
    func testWindowDriverDeploymentAndRecoveryWithPinnedWine() throws {
        guard let source = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINE_RUNTIME"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINE_RUNTIME to the pinned Wine runtime for driver integration")
        }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let stockUnix = URL(fileURLWithPath: source).appendingPathComponent("lib/wine/x86_64-unix")
        let stock = stockUnix.appendingPathComponent("winemac.so")
        let driver = runtime.appendingPathComponent("lib/wine/x86_64-unix/winemac.so")
        let loader = driver.deletingLastPathComponent().appendingPathComponent("wine")
        try FileManager.default.copyItem(at: stock, to: driver)
        try FileManager.default.copyItem(at: stockUnix.appendingPathComponent("wine"), to: loader)
        let originalBytes = try Data(contentsOf: driver)
        let originalLoaderBytes = try Data(contentsOf: loader)
        let patches = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
            .appendingPathComponent("wine-window/wine-crossover-11.0-1-signed")
        let replacement = patches.appendingPathComponent("winemac.so")
        let loaderReplacement = patches.appendingPathComponent("wine")
        let patchedBytes = try Data(contentsOf: replacement)
        let patchedLoaderBytes = try Data(contentsOf: loaderReplacement)
        XCTAssertNotEqual(originalBytes, patchedBytes)
        XCTAssertNotEqual(originalLoaderBytes, patchedLoaderBytes)
        for component in [dxmt, gptk] {
            let result = try GraphicsRuntimeDeployment.stage(component: component, runtimeRootURL: runtime,
                prefixURL: prefix, enableVendorExtensions: false, wineArtifacts: [.windowDriver: replacement, .windowLoader: loaderReplacement])
            XCTAssertTrue(result.wineWindowDriverApplied)
            XCTAssertTrue(result.wineWindowLoaderApplied)
            XCTAssertEqual(try Data(contentsOf: driver), patchedBytes)
            XCTAssertEqual(try Data(contentsOf: loader), patchedLoaderBytes)
            // A repeated stage must first recover the stock hash, then reapply.
            let repeated = try GraphicsRuntimeDeployment.stage(component: component, runtimeRootURL: runtime,
                prefixURL: prefix, enableVendorExtensions: false, wineArtifacts: [.windowDriver: replacement, .windowLoader: loaderReplacement])
            XCTAssertTrue(repeated.wineWindowDriverApplied)
            XCTAssertTrue(repeated.wineWindowLoaderApplied)
            try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
            try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
            XCTAssertEqual(try Data(contentsOf: driver), originalBytes)
            XCTAssertEqual(try Data(contentsOf: loader), originalLoaderBytes)
        }
        let linkedReplacement = root.appendingPathComponent("linked-patch.so")
        try FileManager.default.createSymbolicLink(at: linkedReplacement, withDestinationURL: replacement)
        let rejected = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineArtifacts: [.windowDriver: linkedReplacement])
        XCTAssertFalse(rejected.wineWindowDriverApplied)
        XCTAssertEqual(try Data(contentsOf: driver), originalBytes)
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
    }

    func testPinnedWineForgeWindowDriverAndDockLoaderStageAndRecover() throws {
        guard let source = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINEFORGE_RUNTIME"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINEFORGE_RUNTIME to the pinned WineForge runtime")
        }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let unixPath = "lib/wine/x86_64-unix"
        let stockRuntime = URL(fileURLWithPath: source)
        let stock = stockRuntime.appendingPathComponent(unixPath)
        let unix = runtime.appendingPathComponent(unixPath)
        let loader = unix.appendingPathComponent("wine")
        let windowDriver = unix.appendingPathComponent("winemac.so")
        let win32u = unix.appendingPathComponent("win32u.so")
        try FileManager.default.copyItem(at: stock.appendingPathComponent("wine"), to: loader)
        try FileManager.default.copyItem(at: stock.appendingPathComponent("winemac.so"), to: windowDriver)
        let variant = WineRuntimeVariant.wine1122X86_64
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let patch = assets.appendingPathComponent("wine-window/\(variant.runtimeTag)/wine")
        let driverPatch = patch.deletingLastPathComponent().appendingPathComponent("winemac.so")
        let originalBytes = try Data(contentsOf: loader)
        let patchedBytes = try Data(contentsOf: patch)
        let originalDriver = try Data(contentsOf: windowDriver)
        let patchedDriver = try Data(contentsOf: driverPatch)
        XCTAssertNotEqual(originalBytes, patchedBytes)
        XCTAssertNotEqual(originalDriver, patchedDriver)
        let wrongVersion = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: "wineforge-12.0-rc2-0.6.11",
            wineArtifacts: [.windowLoader: patch])
        XCTAssertFalse(wrongVersion.wineWindowLoaderApplied)
        let mismatchedUnix = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: variant.runtimeTag,
            wineArtifacts: [.windowDriver: driverPatch, .windowLoader: patch])
        XCTAssertFalse(mismatchedUnix.wineWindowLoaderApplied)
        XCTAssertFalse(mismatchedUnix.wineWindowDriverApplied)
        try FileManager.default.copyItem(at: stock.appendingPathComponent("ntdll.so"), to: unix.appendingPathComponent("ntdll.so"))
        let missingWin32u = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: variant.runtimeTag,
            wineArtifacts: [.windowDriver: driverPatch, .windowLoader: patch])
        XCTAssertTrue(missingWin32u.wineWindowLoaderApplied)
        XCTAssertFalse(missingWin32u.wineWindowDriverApplied)
        XCTAssertEqual(try Data(contentsOf: windowDriver), originalDriver)
        try FileManager.default.copyItem(at: stock.appendingPathComponent("win32u.so"), to: win32u)
        let pePath = "lib/wine/x86_64-windows/ntdll.dll"
        let ntdll = runtime.appendingPathComponent(pePath)
        try FileManager.default.copyItem(at: stockRuntime.appendingPathComponent(pePath), to: ntdll)
        let originalExitModule = try Data(contentsOf: ntdll)
        let stableExitPatch = assets.appendingPathComponent("wine-exit/\(WineRuntimeVariant.stable.runtimeTag)/ntdll.dll")
        for component in [dxmt, gptk] {
            let deployed = try GraphicsRuntimeDeployment.stage(component: component, runtimeRootURL: runtime,
                prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: variant.runtimeTag,
                wineArtifacts: [.windowDriver: driverPatch, .windowLoader: patch, .exit: stableExitPatch])
            XCTAssertTrue(deployed.wineWindowLoaderApplied)
            XCTAssertTrue(deployed.wineWindowDriverApplied)
            XCTAssertTrue(deployed.wineExitCleanupBuiltIn)
            XCTAssertFalse(deployed.wineExitModuleApplied)
            XCTAssertEqual(try Data(contentsOf: ntdll), originalExitModule)
            XCTAssertEqual(try Data(contentsOf: loader), patchedBytes)
            XCTAssertEqual(try Data(contentsOf: windowDriver), patchedDriver)
            try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
            XCTAssertEqual(try Data(contentsOf: loader), originalBytes)
            XCTAssertEqual(try Data(contentsOf: windowDriver), originalDriver)
        }
    }

    func testWineForgePasswordFallbackRequiresMatchingDirectWriteAndRestoresOriginal() throws {
        guard let source = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINEFORGE_RUNTIME"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINEFORGE_RUNTIME to the pinned WineForge runtime")
        }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, _) = try makeGraphicsDeploymentFixture(at: root)
        let forge = WineRuntimeVariant.wine1122X86_64
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let patch = assets.appendingPathComponent("wine-fonts/\(forge.runtimeTag)/dwrite.dll")
        let stock = URL(fileURLWithPath: source)
        let pePath = "lib/wine/x86_64-windows/dwrite.dll"
        let unixPath = "lib/wine/x86_64-unix/dwrite.so"
        let pe = runtime.appendingPathComponent(pePath)
        let unix = runtime.appendingPathComponent(unixPath)
        try FileManager.default.copyItem(at: stock.appendingPathComponent(pePath), to: pe)
        let original = try Data(contentsOf: pe)
        let patched = try Data(contentsOf: patch)
        XCTAssertNotEqual(original, patched)

        let missingCompanion = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: forge.runtimeTag,
            wineArtifacts: [.passwordFallback: patch])
        XCTAssertFalse(missingCompanion.winePasswordFallbackApplied)
        try FileManager.default.copyItem(at: stock.appendingPathComponent(unixPath), to: unix)

        let mismatched = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: "wineforge-12.0-rc2-0.6.11",
            wineArtifacts: [.passwordFallback: patch])
        XCTAssertFalse(mismatched.winePasswordFallbackApplied)
        XCTAssertEqual(try Data(contentsOf: pe), original)

        let installed = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
            prefixURL: prefix, enableVendorExtensions: false, wineRuntimeTag: forge.runtimeTag,
            wineArtifacts: [.passwordFallback: patch])
        XCTAssertTrue(installed.winePasswordFallbackApplied)
        XCTAssertEqual(try Data(contentsOf: pe), patched)
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: pe), original)
    }

    func testWineExitPatchRequiresMatchingPEAndUnixModulesAndRestoresBothBackends() throws {
        guard let source = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINE_RUNTIME"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINE_RUNTIME to test the pinned Wine exit patch")
        }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let base = URL(fileURLWithPath: source)
        let pePath = "lib/wine/x86_64-windows/ntdll.dll"
        let unixPath = "lib/wine/x86_64-unix/ntdll.so"
        let pe = runtime.appendingPathComponent(pePath)
        let unix = runtime.appendingPathComponent(unixPath)
        try FileManager.default.copyItem(at: base.appendingPathComponent(pePath), to: pe)
        try FileManager.default.copyItem(at: base.appendingPathComponent(unixPath), to: unix)
        let originalPE = try Data(contentsOf: pe)
        let originalUnix = try Data(contentsOf: unix)
        let replacement = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
            .appendingPathComponent("wine-exit/wine-crossover-11.0-1-signed/ntdll.dll")
        let patchedPE = try Data(contentsOf: replacement)
        XCTAssertNotEqual(patchedPE, originalPE)
        let prefixPE = prefix.appendingPathComponent("drive_c/windows/system32/ntdll.dll")
        try Data("prefix-original".utf8).write(to: prefixPE)
        for backend in [dxmt, gptk] {
            for _ in 0..<2 {
                let result = try GraphicsRuntimeDeployment.stage(component: backend, runtimeRootURL: runtime,
                    prefixURL: prefix, enableVendorExtensions: false, wineArtifacts: [.exit: replacement])
                XCTAssertTrue(result.wineExitModuleApplied)
                XCTAssertEqual(try Data(contentsOf: pe), patchedPE)
                XCTAssertEqual(try Data(contentsOf: unix), originalUnix)
                XCTAssertEqual(try String(contentsOf: prefixPE, encoding: .utf8), "prefix-original")
            }
            try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
            try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
            XCTAssertEqual(try Data(contentsOf: pe), originalPE)
        }
        // A matching PE alone does not prove compatibility with ntdll.so.
        // Either half of the pinned pair changing must disable the backport.
        for changed in [pe, unix] {
            let unknown = Data("different-wine-build".utf8)
            try unknown.write(to: changed)
            let result = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime,
                prefixURL: prefix, enableVendorExtensions: false, wineArtifacts: [.exit: replacement])
            XCTAssertFalse(result.wineExitModuleApplied)
            XCTAssertEqual(try Data(contentsOf: changed), unknown)
            try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
            try (changed == pe ? originalPE : originalUnix).write(to: changed)
        }
    }

    func testNativeDualSenseDeploymentRequiresCompleteMatchedSetAndRecovers() throws {
        guard let source = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINE_RUNTIME"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINE_RUNTIME to the pinned Wine runtime for DualSense deployment")
        }
        try assertNativeDualSenseDeployment(source: source, variant: .stable)
    }

    func testWineForgeDualSenseAndAudioDeploymentRequiresMatchingModulesAndRecovers() throws {
        guard let source = ProcessInfo.processInfo.environment["MIPLAY_TEST_WINEFORGE_RUNTIME"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINEFORGE_RUNTIME to the pinned WineForge runtime")
        }
        try assertNativeDualSenseDeployment(source: source, variant: .wine1122X86_64)
    }

    private func assertNativeDualSenseDeployment(source: String, variant: WineRuntimeVariant) throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let (runtime, prefix, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let modules = root.appendingPathComponent("native-dualsense")
        try fm.createDirectory(at: modules, withIntermediateDirectories: true)
        let audioName = "winecoreaudio.so"
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
        let fallbackAudio = assets.appendingPathComponent("wine-audio/\(variant.runtimeTag)/\(audioName)")
        let replacements = assets.appendingPathComponent("wine-dualsense/\(variant.runtimeTag)")
        let stock = URL(fileURLWithPath: source)
        let names = ["winebus.so", audioName, "winebus.sys", "mmdevapi.dll"]
        func relative(_ name: String) -> String {
            let architecture = name.hasSuffix(".so") ? "x86_64-unix" : "x86_64-windows"
            return "lib/wine/\(architecture)/\(name)"
        }
        func target(_ name: String) -> URL { runtime.appendingPathComponent(relative(name)) }
        func candidate(_ name: String) -> URL { modules.appendingPathComponent(name) }
        var originalBytes: [String: Data] = [:]
        for name in names {
            try fm.copyItem(at: stock.appendingPathComponent(relative(name)), to: target(name))
            originalBytes[name] = try Data(contentsOf: target(name))
            try fm.copyItem(at: replacements.appendingPathComponent(name), to: candidate(name))
            XCTAssertNotEqual(try Data(contentsOf: candidate(name)), originalBytes[name])
        }
        let prefixAudio = prefix.appendingPathComponent("drive_c/windows/system32/mmdevapi.dll")
        try Data("prefix-audio".utf8).write(to: prefixAudio)
        let lookup = "dinput8.dll"
        let stockLookup = try Data(contentsOf: stock.appendingPathComponent(relative(lookup)))
        let patchedLookup = try Data(contentsOf: replacements.appendingPathComponent(lookup))
        XCTAssertNotEqual(stockLookup, patchedLookup)
        try stockLookup.write(to: target(lookup))
        try patchedLookup.write(to: candidate(lookup))
        var bridgeAttempts = 0
        func stage(_ component: GraphicsComponentStore.Component, bridgeAvailable: Bool = true,
                   deviceLookup: Bool = false, enabled: Bool = true) throws -> GraphicsRuntimeDeployment.Result {
            var artifacts: [WineCompatibilityCatalog.Role: URL] = [.audio: fallbackAudio, .input: candidate(lookup)]
            for role in WineCompatibilityCatalog.Role.haptics { artifacts[role] = candidate(role.target.name) }
            return try GraphicsRuntimeDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix,
                enableVendorExtensions: false, wineRuntimeTag: variant.runtimeTag, wineArtifacts: artifacts,
                enableNativeDualSense: enabled,
                enableDualSenseDeviceLookup: deviceLookup,
                acquireNativeDualSenseBridge: {
                    bridgeAttempts += 1
                    return bridgeAvailable
                })
        }
        for component in [dxmt, gptk] {
            let result = try stage(component)
            XCTAssertTrue(result.nativeDualSenseApplied)
            XCTAssertTrue(result.wineAudioDriverApplied)
            XCTAssertFalse(result.dualSenseDeviceLookupApplied)
            XCTAssertTrue(result.wineInputModuleApplied)
            XCTAssertEqual(try Data(contentsOf: target(lookup)), patchedLookup)
            for name in names { XCTAssertEqual(try Data(contentsOf: target(name)), try Data(contentsOf: candidate(name))) }
            XCTAssertEqual(try String(contentsOf: prefixAudio, encoding: .utf8), "prefix-audio")
        }
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        for name in names { XCTAssertEqual(try Data(contentsOf: target(name)), originalBytes[name]) }
        XCTAssertEqual(bridgeAttempts, 2)

        // Star Rail keeps the working native Bluetooth DirectInput layout.
        // Even with a complete compatible bridge set, its policy must leave
        // WineBus untouched and must not claim the shared Bluetooth writer.
        let disabled = try stage(dxmt, deviceLookup: true,
            enabled: LaunchCompatibilityEnvironment.profile(for: .honkaiStarRail).supportsNativeDualSenseHaptics)
        XCTAssertFalse(disabled.nativeDualSenseApplied)
        XCTAssertFalse(disabled.dualSenseDeviceLookupApplied)
        XCTAssertTrue(disabled.wineInputModuleApplied)
        XCTAssertTrue(disabled.wineAudioDriverApplied)
        XCTAssertEqual(bridgeAttempts, 2)
        XCTAssertEqual(try Data(contentsOf: target(lookup)), patchedLookup)
        for name in names where name != audioName {
            XCTAssertEqual(try Data(contentsOf: target(name)), originalBytes[name])
        }
        XCTAssertEqual(try Data(contentsOf: target(audioName)), try Data(contentsOf: fallbackAudio))
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)

        let busy = try stage(dxmt, bridgeAvailable: false, deviceLookup: true)
        XCTAssertFalse(busy.nativeDualSenseApplied)
        XCTAssertFalse(busy.dualSenseDeviceLookupApplied)
        XCTAssertTrue(busy.wineInputModuleApplied)
        XCTAssertEqual(try Data(contentsOf: target(lookup)), patchedLookup)
        XCTAssertTrue(busy.wineAudioDriverApplied)
        XCTAssertEqual(bridgeAttempts, 3)
        for name in names where name != audioName {
            XCTAssertEqual(try Data(contentsOf: target(name)), originalBytes[name])
        }
        XCTAssertEqual(try Data(contentsOf: target(audioName)), try Data(contentsOf: fallbackAudio))
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)

        let changedName = "winebus.sys"
        let incompatible = Data("different Wine build".utf8)
        try incompatible.write(to: target(changedName))
        let rejected = try stage(dxmt)
        XCTAssertFalse(rejected.nativeDualSenseApplied)
        XCTAssertEqual(bridgeAttempts, 3)
        XCTAssertTrue(rejected.wineAudioDriverApplied)
        XCTAssertEqual(try Data(contentsOf: target(changedName)), incompatible)
        XCTAssertEqual(try Data(contentsOf: target("winebus.so")), originalBytes["winebus.so"])
        XCTAssertEqual(try Data(contentsOf: target("mmdevapi.dll")), originalBytes["mmdevapi.dll"])
        XCTAssertEqual(try Data(contentsOf: target(audioName)), try Data(contentsOf: fallbackAudio))
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        try XCTUnwrap(originalBytes[changedName]).write(to: target(changedName))

        let hotplug = try stage(dxmt, deviceLookup: true)
        XCTAssertTrue(hotplug.dualSenseDeviceLookupApplied)
        XCTAssertEqual(try Data(contentsOf: target(lookup)), patchedLookup)
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: target(lookup)), stockLookup)
        try incompatible.write(to: target(lookup))
        let fallback = try stage(dxmt, deviceLookup: true)
        XCTAssertTrue(fallback.nativeDualSenseApplied)
        XCTAssertFalse(fallback.dualSenseDeviceLookupApplied)
        XCTAssertEqual(try Data(contentsOf: target(lookup)), incompatible)
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)

        let inputRejected = try stage(dxmt, enabled: false)
        XCTAssertFalse(inputRejected.wineInputModuleApplied)
        XCTAssertFalse(inputRejected.nativeDualSenseApplied)
        XCTAssertEqual(bridgeAttempts, 5)
        XCTAssertEqual(try Data(contentsOf: target(lookup)), incompatible)
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)

        try fm.removeItem(at: candidate(changedName))
        try fm.createSymbolicLink(at: candidate(changedName), withDestinationURL: target(changedName))
        XCTAssertFalse(try stage(gptk).nativeDualSenseApplied)
        XCTAssertEqual(bridgeAttempts, 5)
        XCTAssertEqual(try Data(contentsOf: target("winebus.so")), originalBytes["winebus.so"])
        XCTAssertEqual(try Data(contentsOf: target(audioName)), try Data(contentsOf: fallbackAudio))
    }

    func testGraphicsRecoveryRejectsDifferentRuntimeAndOutsideDestination() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (runtime, prefix, dxmt, _) = try makeGraphicsDeploymentFixture(at: root)
        _ = try GraphicsRuntimeDeployment.stage(component: dxmt, runtimeRootURL: runtime, prefixURL: prefix, enableVendorExtensions: false)
        XCTAssertThrowsError(try GraphicsRuntimeDeployment.recover(runtimeRootURL: root.appendingPathComponent("other"), prefixURL: prefix))
        let journal = prefix.appendingPathComponent(".miplay-graphics-deployment/journal.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        let original = try Data(contentsOf: journal)
        object["entries"] = [["area": "windows", "name": "../../outside.dll", "hadOriginal": false]]
        try JSONSerialization.data(withJSONObject: object).write(to: journal)
        XCTAssertThrowsError(try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix))
        try original.write(to: journal)
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
    }

    func testCXPreviewARMVendorTransaction() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime")
        let prefix = root.appendingPathComponent("prefix")
        let gptk = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RuntimeAssets/gptk")
        let bridge = runtime.appendingPathComponent("lib/external/libd3dshared.dylib")
        let system = prefix.appendingPathComponent("drive_c/windows/system32")
        try fm.createDirectory(at: bridge.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: system, withIntermediateDirectories: true)
        try fm.copyItem(at: gptk.appendingPathComponent("external/libd3dshared.dylib"), to: bridge)
        let old = system.appendingPathComponent("nvngx.dll")
        try Data("previous".utf8).write(to: old)
        func stage() throws -> Int {
            try GraphicsRuntimeDeployment.stageCXVendorModules(runtime: runtime, prefix: prefix, gptk: gptk, includeNGXAlias: true)
        }
        XCTAssertThrowsError(try stage())
        let owner: [String: Any] = ["schema": 1, "tag": "cxpreview-1123-arm64", "runtimePath": runtime.path]
        try JSONSerialization.data(withJSONObject: owner).write(to: prefix.appendingPathComponent(".miplay-experimental-prefix.json"))
        XCTAssertEqual(try stage(), 9)
        XCTAssertThrowsError(try stage())
        for name in ["nvapi64", "nvngx", "_nvngx"] {
            let dll = runtime.appendingPathComponent("lib/wine/aarch64-windows/" + name + ".dll")
            let alias = runtime.appendingPathComponent("lib/wine/aarch64-unix/" + name + ".so")
            let source = name.hasSuffix("nvngx") ? "nvngx-on-metalfx.dll" : "nvapi64.dll"
            let expected = try Data(contentsOf: gptk.appendingPathComponent("wine/aarch64-windows/" + source))
            XCTAssertEqual(try Data(contentsOf: dll), expected)
            XCTAssertEqual(try Data(contentsOf: system.appendingPathComponent(name + ".dll")), expected)
            XCTAssertEqual(alias.resolvingSymlinksInPath().path, bridge.resolvingSymlinksInPath().path)
        }
        try GraphicsRuntimeDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: old), Data("previous".utf8))
        XCTAssertFalse(fm.fileExists(atPath: system.appendingPathComponent("nvapi64.dll").path))
        XCTAssertFalse(fm.fileExists(atPath: runtime.appendingPathComponent("lib/wine/aarch64-unix/nvngx.so").path))
        try Data("wrong bridge".utf8).write(to: bridge)
        XCTAssertThrowsError(try stage())
        XCTAssertFalse(GraphicsRuntimeDeployment.hasPendingRecovery(prefixURL: prefix))
    }

    func testCXPreviewVendorEnvironment() throws {
        let runtime = URL(fileURLWithPath: "/private/tmp/cx-test/runtime")
        let component = GraphicsComponentStore.Component(backend: .gptk, id: "test", displayName: "GPTK",
                                                         directoryURL: runtime.appendingPathComponent("lib"))
        for enabled in [false, true] {
            let env = GraphicsLaunchEnvironment.applying(component: component, vendorExtensions: enabled,
                useDLSSAdapterDescription: true, runtime: .arm64ComponentDirectories(runtime), useRTX5090: enabled, includeNGXAlias: enabled, to: [:])
            XCTAssertEqual(env["D3DM_ENABLE_METALFX"], enabled ? "1" : "0")
            XCTAssertEqual(env["D3DM_VENDOR_ID"], enabled ? "0x10de" : nil)
            XCTAssertEqual(env["D3DM_DEVICE_ID"], enabled ? "0x2b85" : nil)
            XCTAssertEqual(env["D3DM_DEVICE_DESCRIPTION"], enabled ? "NVIDIA GeForce RTX 5090" : nil)
            XCTAssertTrue(env["WINEDLLOVERRIDES"]?.hasSuffix(enabled ? "nvapi,nvapi64,nvngx,_nvngx=b" : "nvapi,nvapi64,nvngx=d") == true)
            XCTAssertNil(env["NOTPROTON_NGX_SIGNER"])
        }
    }

    func testDirectX12DLSSAdapterDescriptionRequiresGPTKAndVendorExtensions() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, _, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let descriptionKey = "D3DM_DEVICE_DESCRIPTION"

        for component in [dxmt, gptk] {
            for vendorExtensions in [false, true] {
                for useDLSSAdapterDescription in [false, true] {
                    let environment = GraphicsLaunchEnvironment.applying(
                        component: component, vendorExtensions: vendorExtensions,
                        useDLSSAdapterDescription: useDLSSAdapterDescription, to: [:]
                    )
                    let expected = component.backend == .gptk && vendorExtensions && useDLSSAdapterDescription
                    XCTAssertEqual(environment[descriptionKey], expected ? "NVIDIA GeForce RTX 4090" : nil)
                    XCTAssertNil(environment["D3DM_VENDOR_ID"])
                    XCTAssertNil(environment["D3DM_DEVICE_ID"])
                    let launchEnvironment = try ApplicationLauncher.launchServicesEnvironment(environment)
                    let allowlist = launchEnvironment[ApplicationLauncher.runtimeVariableAllowlistKey]?.split(separator: ",") ?? []
                    XCTAssertEqual(allowlist.contains(Substring(descriptionKey)), expected)
                }
            }
        }
    }

    func testWineForgeLaunchServicesKeepsVerifiedRendererPathsAndVendorSelection() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, _, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let runtime = root.appendingPathComponent("game runtime")
        let normal = ["WINEDLLOVERRIDES": "winemenubuilder.exe=d", "MTL_HUD_ENABLED": "1", "LC_ALL": "zh_CN.UTF-8"]
        let inherited = ["GRAPHICS_BACKEND": "stale", "WFDXCOMPAT_RUNTIME_DIR": "/old",
                         "D3DMETAL_RUNTIME_DIR": "/old", "D3DMETAL_UNIXLIB_DIR": "/old",
                         "D3DMETAL_UPSCALER_PROFILE": "amd", "WINEUSYNC": "untrusted"]
        XCTAssertTrue(ProcessManager.filteredChildEnvironment(base: inherited).isEmpty)
        let helper = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let probe = try await makeLSFGRuntimeEnvironmentProbe(at: root)
        for vendor in [false, true] {
            let env = GraphicsLaunchEnvironment.applying(component: gptk, vendorExtensions: vendor,
                useDLSSAdapterDescription: true, runtime: .componentDirectories(runtime), to: normal)
            XCTAssertEqual(env["GRAPHICS_BACKEND"], "d3dmetal")
            XCTAssertEqual(env["D3DMETAL_RUNTIME_DIR"], gptk.directoryURL.path)
            XCTAssertEqual(env["D3DMETAL_UNIXLIB_DIR"], runtime.appendingPathComponent("lib/wine/x86_64-unix").path)
            XCTAssertEqual(env["D3DMETAL_UPSCALER_PROFILE"], vendor ? "nvidia" : nil)
            XCTAssertEqual(env["D3DM_VENDOR_ID"], vendor ? "0x10de" : nil)
            XCTAssertEqual(env["D3DM_DEVICE_ID"], vendor ? "0x2684" : nil)
            XCTAssertEqual(env["D3DM_ENABLE_METALFX"], vendor ? "1" : "0")
            XCTAssertEqual(env["WINEDLLOVERRIDES"], "winemenubuilder.exe=d;dxgi,d3d10,d3d10core,d3d11,d3d12=n,b;nvapi,nvapi64,nvngx=" + (vendor ? "b" : "d"))
            let relay = try ApplicationLauncher.launchServicesEnvironment(env)
            let keys = Set(inherited.keys).union(normal.keys)
            let output = try await ProcessManager().launchAndWait(executablePath: helper.path,
                arguments: [probe.path] + keys.sorted(), environment: inherited.merging(relay) { _, value in value }, timeout: 5)
            for key in keys { XCTAssertTrue(output.contains("\(key)=\(env[key] ?? "<unset>")\n"), key) }
        }
        XCTAssertNil(GraphicsLaunchEnvironment.applying(component: gptk, vendorExtensions: true, to: normal)["GRAPHICS_BACKEND"])
        let dxmtEnvironment = GraphicsLaunchEnvironment.applying(component: dxmt, vendorExtensions: true,
            runtime: .componentDirectories(runtime), to: normal)
        XCTAssertEqual(dxmtEnvironment["GRAPHICS_BACKEND"], "dxmt")
        XCTAssertEqual(dxmtEnvironment["DXMT_RUNTIME_DIR"], dxmt.directoryURL.path)
        XCTAssertEqual(dxmtEnvironment["DXMT_ENABLE_NVEXT"], "1")
        XCTAssertEqual(dxmtEnvironment["WINEDLLOVERRIDES"], "winemenubuilder.exe=d;dxgi,d3d10,d3d10core,d3d11,d3d12,winemetal=b")
        let relay = try ApplicationLauncher.launchServicesEnvironment(dxmtEnvironment)
        let keys = ["GRAPHICS_BACKEND", "DXMT_RUNTIME_DIR", "DXMT_ENABLE_NVEXT"]
        let output = try await ProcessManager().launchAndWait(executablePath: helper.path,
            arguments: [probe.path] + keys, environment: relay, timeout: 5)
        for key in keys { XCTAssertTrue(output.contains("\(key)=\(dxmtEnvironment[key] ?? "<unset>")\n"), key) }
    }

    func testGraphicsEnvironmentSelectsOnlyRequestedBackendAndHelperFiltersInheritance() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, _, dxmt, gptk) = try makeGraphicsDeploymentFixture(at: root)
        let pollution = ["D3DM_MAX_FPS": "20", "D3DMETAL_FRAMEWORK_PATH": "/unexpected/framework", "DXMT_CONFIG": "untrusted", "DXVK_CONFIG": "untrusted",
                         "CX_APPLEGPTK_LIBD3DSHARED_PATH": "/unexpected/lib.dylib", "CX_ACTIVE_GRAPHICS_BACKEND": "stale",
                         "WINEDLLPATH": "/unexpected", "WINEDLLPATH_PREPEND": "/unexpected",
                         "MIPLAY_DUALSENSE_DIR": "/unexpected/pad",
                         "MIPLAY_FIRST_FRAME_PATH": "/unexpected/first-frame",
                         "MIPLAY_MEMORY_DIRECTORY": "/unexpected/memory", "MIPLAY_MEMORY_EXPERIMENT": "1",
                         "MIPLAY_MEMORY_AUTOMATIC": "1",
                         "MIPLAY_GUI_GAME_NAME": "stale", "MIPLAY_GUI_GAME_ICON": "/unexpected/icon.icns",
                          "HTTP_PROXY": "http://127.0.0.1:7892", "https_proxy": "http://127.0.0.1:7892",
                          "ALL_PROXY": "socks5://127.0.0.1:7892", "no_proxy": "localhost"]
        XCTAssertTrue(pollution.keys.allSatisfy { ProcessManager.filteredChildEnvironment(base: pollution)[$0] == nil })
        let base = ["WINEDLLOVERRIDES": "winemenubuilder.exe=d", "DXMT_CONFIG": "selected", "MTL_HUD_ENABLED": "1",
                    "MIPLAY_DUALSENSE_DIR": "/tmp/selected-pad",
                    "MIPLAY_FIRST_FRAME_PATH": "/tmp/selected-first-frame",
                    "MIPLAY_MEMORY_DIRECTORY": "/tmp/selected-memory", "MIPLAY_MEMORY_AUTOMATIC": "0"]
        let helper = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let probe = try await makeLSFGRuntimeEnvironmentProbe(at: root)
        for component in [gptk, dxmt] {
            var planned = GraphicsLaunchEnvironment.applying(component: component, vendorExtensions: false, to: base)
            planned.merge(GameAppRegistration.gameWindowEnvironment(
                for: .zenlessZoneZero, executablePath: "/Games/ZenlessZoneZero.exe", assetRootURL: root
            )) { _, value in value }
            if component.backend == .gptk {
                XCTAssertNil(planned["DXMT_CONFIG"])
                XCTAssertEqual(planned["D3DM_ENABLE_METALFX"], "0")
            } else {
                XCTAssertNil(planned["CX_APPLEGPTK_LIBD3DSHARED_PATH"])
                XCTAssertEqual(planned["DXMT_CONFIG"], "selected")
            }
            let relay = try ApplicationLauncher.launchServicesEnvironment(planned)
            let output = try await ProcessManager().launchAndWait(executablePath: helper.path,
                arguments: [probe.path] + pollution.keys.sorted(), environment: pollution.merging(relay) { _, value in value }, timeout: 5)
            for key in pollution.keys {
                XCTAssertTrue(output.contains("\(key)=\(planned[key] ?? "<unset>")\n"), "\(key): \(output)")
            }
        }
    }

}

@MainActor extension MiPlayCoreTests {
    func testOptiScalerScopeAndRecovery() throws {
        let cx = try XCTUnwrap(WineRuntimeVariant.allCases.first { $0.usesCXPreview })
        var settings = GraphicsLaunchSettings(backend: .gptk, useDirectX12: true, runtimeVariant: cx)
        XCTAssertTrue(OptiScalerDeployment.enabled(.zenlessZoneZero, settings))
        XCTAssertFalse(OptiScalerDeployment.enabled(.honkaiStarRail, settings))
        settings.useDirectX12 = false
        XCTAssertFalse(OptiScalerDeployment.enabled(.zenlessZoneZero, settings))
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
            .appendingPathComponent(OptiScalerDeployment.folder)
        guard FileManager.default.fileExists(atPath: assets.path) else { throw XCTSkip("Local OptiScaler kit absent") }
        let proxy = root.appendingPathComponent("winmm.dll")
        let ini = root.appendingPathComponent("OptiScaler.ini")
        try OptiScalerDeployment.stage(root, assets: assets)
        XCTAssertTrue(OptiScalerDeployment.pending(root))
        XCTAssertThrowsError(try OptiScalerDeployment.stage(root, assets: assets))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("dxgi.dll").path))
        XCTAssertTrue(try String(contentsOf: ini, encoding: .utf8).contains("LogAsync=false"))
        try FileManager.default.removeItem(at: proxy)
        try OptiScalerDeployment.recover(root)
        try OptiScalerDeployment.recover(root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ini.path))
        let custom = Data("third party".utf8)
        try custom.write(to: proxy)
        XCTAssertThrowsError(try OptiScalerDeployment.stage(root, assets: assets))
        XCTAssertEqual(try Data(contentsOf: proxy), custom)
        XCTAssertFalse(OptiScalerDeployment.pending(root))
    }
}

@MainActor extension MiPlayCoreTests {
    func testMetalTracePrettyPrintedWindows() throws {
        var decoder = MetalFXDiagnostics.Objects()
        let lines = [
            #"{"PID":95,"Layers":[{"Configuration":{"Name":"a}b"},"Performance Stats":{"#,
            #""Presented Frame Stats":{"Frame Count":120,"Metal FX Temporal Scaling Frames":98,"#,
            #""MetalFX Frame Interpolator Enabled Frames":17,"Metal FX Spatial Scaling Frames":0}}}]}"#
        ]
        let records = lines.flatMap { decoder.consume($0) }
        XCTAssertEqual(records.count, 1)
        let row = try XCTUnwrap(MetalFXDiagnostics.samples(XCTUnwrap(records.first), pid: 95).first)
        XCTAssertEqual(row["temporal"], 98)
        XCTAssertEqual(row["interpolation"], 17)
        XCTAssertEqual(row["spatial"], 0)
    }

    func testTemporalCountersRequireExplicitLayerEvidence() throws {
        let data = Data(#"{"PID":95,"Layers":[{"Performance Stats":{"Presented Frame Stats":{"Frame Count":95,"metalFXTemporalScalingCount":79,"metalFXSpatialScalingCount":0}}},{"Performance Stats":{"Presented Frame Stats":{"Frame Count":22,"metalFXEnabledCount":22}}}]}"#.utf8)
        XCTAssertTrue(MetalFXDiagnostics.samples(data, pid: 96).isEmpty)
        let rows = MetalFXDiagnostics.samples(data, pid: 95)
        XCTAssertEqual(rows.first?["temporal"], 79)
        XCTAssertEqual(rows.first?["spatial"], 0)
        XCTAssertNil(rows.last?["temporal"])
        var stream = MetalFXDiagnostics.Streamline()
        stream.consume(Data("[streamline] error: Result::eErrorInv".utf8))
        stream.consume(Data("alidState\r\n[streamline] DLSS-G resources freed for viewport 4.\n".utf8))
        XCTAssertEqual(stream.counts, ["invalidState": 1, "fgReleased": 1])
    }

    func testNGXOnlyRecoveryNeverOwnsProxyFiles() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("winmm.dll")
        let data = Data("user".utf8)
        try data.write(to: file)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(OptiScalerDeployment.coreJournal),
                                                withIntermediateDirectories: false)
        try OptiScalerDeployment.recover(root)
        XCTAssertFalse(OptiScalerDeployment.pending(root))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}

@MainActor extension MiPlayCoreTests {
    func testStreamlineNestedProxyRelease() {
        var log = MetalFXDiagnostics.Streamline()
        log.consume(Data("[tid:1] Destroyed DXGISwapChain proxy 0xA - native swap-chain 0x123\n".utf8))
        log.consume(Data("[tid:1] Destroyed DXGISwapChain proxy 0xb - native swap-chain 0x000a\r\n".utf8))
        log.consume(Data("[tid:2] Destroyed DXGISwapChain proxy 0xc - native swap-chain 0xb\n".utf8))
        XCTAssertEqual(log.counts["nestedProxyReleases"], 1)
        XCTAssertEqual(log.counts["proxyReleases"], 3)
    }

    func testFramePriorityAndStreamlineStatus() throws {
        typealias Policy = GameLaunchConfiguration.Presentation
        XCTAssertFalse(Policy(srOnly: false, lowLatency: true, priority: true).doubleBuffer)
        XCTAssertTrue(Policy(srOnly: false, lowLatency: true, priority: false).doubleBuffer)
        XCTAssertTrue(Policy(srOnly: true, lowLatency: true, priority: true).doubleBuffer)
        XCTAssertFalse(Policy(srOnly: true, lowLatency: false, priority: true).preferFrameGeneration)
        var log = MetalFXDiagnostics.Streamline()
        log.consume(Data("Error: DLSS-G is in invalid state - eDLSSGStatusFailReflexNotDetectedAtRuntime\n".utf8))
        XCTAssertEqual(log.counts["eDLSSGStatusFailReflexNotDetectedAtRuntime"], 1)
        log.consume(Data("Skipping some Present() ho".utf8))
        log.consume(Data("oks for DXGISwapChain\r\nFailed to set flip config, status: -1\n".utf8))
        XCTAssertEqual(log.counts["presentHookWarnings"], 1)
        XCTAssertEqual(log.counts["flipConfigFailures"], 1)
        XCTAssertNil(log.counts["invalidState"])
        let data = Data(#"{"PID":7,"Layers":[{"Layer ID":37,"Performance Stats":{"Duration MCT Seconds":1,"Frame-On-Glass Interval Stats":{"StdDev (ms)":4.17},"Presented Frame Stats":{"Frame Count":80,"Metal FX Temporal Scaling Frames":40,"MetalFX Frame Interpolator Enabled Frames":35,"On-GPU Walltime Stats":{"Average (ms)":0}}}}]}"#.utf8)
        let row = try XCTUnwrap(MetalFXDiagnostics.samples(data, pid: 7).first)
        XCTAssertEqual(row["presentedMilliFPS"], 80000)
        XCTAssertEqual(row["intervalStdDevUs"], 4170)
        XCTAssertNil(row["gpuUs"])
    }
}
