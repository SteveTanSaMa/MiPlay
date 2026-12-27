// Source: Implementation maintenance split -> process lifecycle and structured logging
import XCTest
import Darwin
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    private func versionedLSFGFixture(major: UInt16 = 3, minor: UInt16 = 2, build: UInt16 = 2,
                                      revision: UInt16 = 0, pe32: Bool = false) -> Data {
        var data = Data(repeating: 0, count: 1024)
        func put16(_ offset: Int, _ value: UInt16) {
            data.replaceSubrange(offset..<offset + 2, with: [UInt8(truncatingIfNeeded: value), UInt8(value >> 8)])
        }
        func put32(_ offset: Int, _ value: UInt32) {
            data.replaceSubrange(offset..<offset + 4, with: (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        let pe = 128, optional = pe + 24, optionalSize = pe32 ? 224 : 240
        let directories = optional + (pe32 ? 96 : 112), section = optional + optionalSize, resource = 512
        put16(0, 0x5A4D); put32(60, UInt32(pe)); put32(pe, 0x00004550)
        put16(pe + 6, 1); put16(pe + 20, UInt16(optionalSize)); put16(optional, pe32 ? 0x10B : 0x20B)
        put32(directories - 4, 3); put32(directories + 16, 0x1000); put32(directories + 20, 512)
        put32(section + 8, 512); put32(section + 12, 0x1000)
        put32(section + 16, 512); put32(section + 20, UInt32(resource))
        put16(resource + 14, 1); put32(resource + 16, 16); put32(resource + 20, 0x80000018)
        put16(resource + 24 + 14, 1); put32(resource + 40, 1); put32(resource + 44, 0x80000030)
        put16(resource + 48 + 14, 1); put32(resource + 64, 0x409); put32(resource + 68, 72)
        put32(resource + 72, 0x1060); put32(resource + 76, 92)
        let version = resource + 96
        put16(version, 92); put16(version + 2, 52)
        for (index, code) in (Array("VS_VERSION_INFO".utf16) + [0]).enumerated() { put16(version + 6 + index * 2, code) }
        put32(version + 40, 0xFEEF04BD); put32(version + 44, 0x00010000)
        put32(version + 48, UInt32(major) << 16 | UInt32(minor))
        put32(version + 52, UInt32(build) << 16 | UInt32(revision))
        return data
    }

    private func makeLSFGVersionTestComponents(at root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var hashes: [String: String] = [:]
        for name in LSFGResources.componentFiles {
            var header = Data(repeating: 0, count: 32)
            header.replaceSubrange(0..<8, with: [0xCF, 0xFA, 0xED, 0xFE, 7, 0, 0, 1])
            header[12] = name.hasSuffix(".dylib") ? 6 : 2
            let file = root.appendingPathComponent(name)
            try header.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            hashes[name] = LSFGResources.digest(header)
        }
        try JSONEncoder().encode(LSFGResources.Manifest(schema: 1, sha256: hashes))
            .write(to: root.appendingPathComponent("manifest.json"))
    }

    func testLSFGFileVersionReadsOnlyFixedVersionResourceAndRejectsMalformedPE() throws {
        XCTAssertEqual(PEFileVersion.version(in: versionedLSFGFixture()), "3.2.2.0")
        XCTAssertEqual(PEFileVersion.version(in: versionedLSFGFixture(major: 4, minor: 1, build: 65535, revision: 12, pe32: true)), "4.1.65535.12")
        let valid = versionedLSFGFixture()
        for size in [0, 1, 63, 128, 400, 700, 1023] { XCTAssertNil(PEFileVersion.version(in: valid.prefix(size))) }
        var wrongType = valid
        wrongType[512 + 16] = 10 // An RCDATA string is not an RT_VERSION resource.
        XCTAssertNil(PEFileVersion.version(in: wrongType))
        var badSignature = valid
        badSignature[512 + 96 + 40] = 0
        XCTAssertNil(PEFileVersion.version(in: badSignature))
        var cycle = valid
        cycle.replaceSubrange(512 + 44..<512 + 48, with: [0, 0, 0, 0x80])
        XCTAssertNil(PEFileVersion.version(in: cycle))
        var outOfBounds = valid
        outOfBounds.replaceSubrange(512 + 72..<512 + 76, with: [0xF0, 0xFF, 0xFF, 0xFF])
        XCTAssertNil(PEFileVersion.version(in: outOfBounds))
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("lsfg-vk.dll")
        try valid.write(to: file)
        XCTAssertEqual(LSFGResources.shaderFileVersion(at: file), "3.2.2.0")
        XCTAssertNil(LSFGResources.shaderFileVersion(at: root))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(PEFileVersion.maximumFileSize + 1)); try handle.close()
        XCTAssertNil(LSFGResources.shaderFileVersion(at: file))
    }

    func testLSFGShaderHistorySwitchesVersionsAndPreservesSelectionOnFailure() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appendingPathComponent("support"), components = root.appendingPathComponent("components")
        try makeLSFGVersionTestComponents(at: components)
        let source = root.appendingPathComponent("source.dll")
        let runner: LSFGResources.ToolRunner = { _, _, _, _ in "Shader image-view checks passed: 2048 bindings" }
        let first = versionedLSFGFixture(build: 1), second = versionedLSFGFixture(build: 2)
        try first.write(to: source)
        try await LSFGResources.importShaderPackage(from: source, into: support, components: components, toolRunner: runner)
        let originalFile = try LSFGResources.selectedShader(in: support)
        try second.write(to: source)
        try await LSFGResources.importShaderPackage(from: source, into: support, components: components, toolRunner: runner)
        let firstID = LSFGResources.digest(first), secondID = LSFGResources.digest(second)
        XCTAssertEqual(LSFGResources.selectedShaderID(in: support), secondID)
        let history = try LSFGResources.shaderPackages(in: support)
        XCTAssertEqual(history.map(\.version), ["3.2.2.0", "3.2.1.0"])
        XCTAssertEqual(Set(history.map(\.id)), Set([firstID, secondID]))
        try await LSFGResources.selectShaderPackage(id: firstID, in: support, components: components, toolRunner: runner)
        XCTAssertEqual(LSFGResources.selectedShaderID(in: support), firstID)
        XCTAssertEqual(try Data(contentsOf: originalFile), first)
        do {
            try await LSFGResources.selectShaderPackage(id: secondID, in: support, components: components,
                toolRunner: { _, _, _, _ in "Validation failed" })
            XCTFail("Validation failure must not select the candidate")
        } catch { }
        XCTAssertEqual(LSFGResources.selectedShaderID(in: support), firstID)
        do {
            try await LSFGResources.selectShaderPackage(id: secondID, in: support, components: components,
                toolRunner: { _, _, _, _ in throw CancellationError() })
            XCTFail("Cancellation must not select the candidate")
        } catch is CancellationError { }
        XCTAssertEqual(LSFGResources.selectedShaderID(in: support), firstID)
        do {
            try await LSFGResources.selectShaderPackage(id: "../../source.dll", in: support, components: components, toolRunner: runner)
            XCTFail("IDs must be content hashes")
        } catch { }
        XCTAssertEqual(LSFGResources.selectedShaderID(in: support), firstID)
        let broken = support.appendingPathComponent("LSFG/Shaders/\(secondID)/lsfg-vk.dll")
        try Data("corrupt".utf8).write(to: broken)
        XCTAssertEqual(try LSFGResources.shaderPackages(in: support).map(\.id), [firstID])
        var unversioned = versionedLSFGFixture()
        unversioned[512 + 16] = 10
        try unversioned.write(to: source)
        try await LSFGResources.importShaderPackage(from: source, into: support, components: components, toolRunner: runner)
        let unversionedID = LSFGResources.digest(unversioned)
        let updatedHistory = try LSFGResources.shaderPackages(in: support)
        XCTAssertNil(updatedHistory.first { $0.id == unversionedID }?.version,
                     "A valid imported package without RT_VERSION must not invent a version")
        XCTAssertEqual(updatedHistory.count, 2)
        XCTAssertEqual(LSFGResources.selectedShaderID(in: support), unversionedID)
    }

    func testApplicationLaunchReceiptRequiresCurrentTokenAndHelperProcessGroup() throws {
        let token = UUID()
        let text = "v1:\(token.uuidString):4321:4321\n"
        let receipt = try XCTUnwrap(ApplicationLauncher.LaunchReceipt(contents: text, expectedToken: token))
        XCTAssertEqual(receipt.pid, 4321)
        XCTAssertTrue(receipt.matches(observedProcessGroup: 4321, hasTerminalStatus: false))
        XCTAssertFalse(receipt.matches(observedProcessGroup: 4320, hasTerminalStatus: true))
        XCTAssertFalse(receipt.matches(observedProcessGroup: nil, hasTerminalStatus: false))
        XCTAssertTrue(receipt.matches(observedProcessGroup: nil, hasTerminalStatus: true))
        XCTAssertNil(ApplicationLauncher.LaunchReceipt(contents: text, expectedToken: UUID()))
        for invalid in [
            "", "v2:\(token):4321:4321", "v1:\(token):0:0", "v1:\(token):1:1",
            "v1:\(token):-1:-1", "v1:\(token):4322:4321", "v1:\(token):+4321:+4321",
            "v1:\(token):999999999999:999999999999", "v1:\(token):4321:4321:extra",
            "v1:\(token):4321:4321\nv1:\(token):4322:4322"
        ] {
            XCTAssertNil(ApplicationLauncher.LaunchReceipt(contents: invalid, expectedToken: token), invalid)
        }
    }

    func testApplicationLaunchReceiptRejectsLinksAndAcceptanceFailureNeverPublishes() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let receipt = root.appendingPathComponent("launch.pid")
        XCTAssertNil(try ApplicationLauncher.readLaunchReceipt(at: receipt))
        let token = UUID()
        let text = "v1:\(token):4321:4321\n"
        try Data(text.utf8).write(to: receipt)
        XCTAssertEqual(try ApplicationLauncher.readLaunchReceipt(at: receipt), text)
        let link = root.appendingPathComponent("linked.pid")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: receipt)
        XCTAssertThrowsError(try ApplicationLauncher.readLaunchReceipt(at: link))
        XCTAssertThrowsError(try ApplicationLauncher.readLaunchReceipt(at: root))
        try Data(repeating: 65, count: 257).write(to: receipt)
        XCTAssertThrowsError(try ApplicationLauncher.readLaunchReceipt(at: receipt))

        let acceptance = root.appendingPathComponent("launch.pid.accepted")
        let temporary = URL(fileURLWithPath: acceptance.path + ".tmp")
        try Data("occupied".utf8).write(to: temporary)
        XCTAssertThrowsError(try ApplicationLauncher.publishLaunchAcceptance(token: token, at: acceptance))
        XCTAssertFalse(FileManager.default.fileExists(atPath: acceptance.path))
        XCTAssertEqual(try String(contentsOf: temporary, encoding: .utf8), "occupied")
        try FileManager.default.removeItem(at: temporary)
        try ApplicationLauncher.publishLaunchAcceptance(token: token, at: acceptance)
        XCTAssertEqual(try String(contentsOf: acceptance, encoding: .utf8), token.uuidString + "\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testGameLauncherHandshakeWaitsForAcceptanceAndTracksFastExit() async throws {
        let launcherURL = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let token = UUID()
        let receiptURL = root.appendingPathComponent("launch.pid")
        let status = root.appendingPathComponent("launch.status")
        let log = root.appendingPathComponent("launch.log")
        let marker = root.appendingPathComponent("child-started")
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: launcherURL.path,
            arguments: ["/bin/sh", "-c", "test -z \"$MIPLAY_LAUNCH_TOKEN\" && test -z \"$MIPLAY_LAUNCH_PID_FILE\" && printf started > \"$MIPLAY_TEST_MARKER\""],
            environment: ["MIPLAY_LAUNCH_PID_FILE": receiptURL.path, "MIPLAY_LAUNCH_TOKEN": token.uuidString,
                          "MIPLAY_LAUNCH_STATUS": status.path, "MIPLAY_LAUNCH_LOG": log.path,
                          "MIPLAY_TEST_MARKER": marker.path], captureOutput: true
        )
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: receiptURL.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let receipt = try XCTUnwrap(ApplicationLauncher.LaunchReceipt(
            contents: try XCTUnwrap(ApplicationLauncher.readLaunchReceipt(at: receiptURL)), expectedToken: token
        ))
        guard case .running(let ownedPID) = await manager.status(processID: processID) else {
            return XCTFail("Helper exited before receiving launch acceptance")
        }
        XCTAssertEqual(receipt.pid, ownedPID)
        XCTAssertEqual(getpgid(receipt.pid), ownedPID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: status.path))
        let acceptance = URL(fileURLWithPath: receiptURL.path + ".accepted")
        try ApplicationLauncher.publishLaunchAcceptance(token: token, at: acceptance)
        let result = try await manager.waitForTermination(processID: processID, timeout: 5)
        XCTAssertEqual(result.statusCode, 0, result.output)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "started")
        XCTAssertEqual(ApplicationLauncher().exitResult(logURL: log, statusURL: status).statusCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: acceptance.path))
    }

    func testGameLauncherWithoutValidAcceptanceNeverStartsChildOrOverwritesNewSessionStatus() async throws {
        let launcherURL = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = ProcessManager()
        for sendWrongAcceptance in [true, false] {
            let token = UUID()
            let receipt = root.appendingPathComponent("\(token).pid")
            let acceptance = URL(fileURLWithPath: receipt.path + ".accepted")
            let marker = root.appendingPathComponent("child-started")
            let status = root.appendingPathComponent("launch.status")
            try Data("new-session-status".utf8).write(to: status)
            if sendWrongAcceptance {
                try Data((UUID().uuidString + "\n").utf8).write(to: acceptance)
            }
            let processID = try await manager.launch(
                executablePath: launcherURL.path,
                arguments: ["/bin/sh", "-c", "printf started > \"$MIPLAY_TEST_MARKER\""],
                environment: ["MIPLAY_LAUNCH_PID_FILE": receipt.path, "MIPLAY_LAUNCH_TOKEN": token.uuidString,
                              "MIPLAY_LAUNCH_STATUS": status.path, "MIPLAY_TEST_MARKER": marker.path], captureOutput: true
            )
            let result = try await manager.waitForTermination(processID: processID, timeout: 15)
            XCTAssertEqual(result.statusCode, 78, result.output)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: receipt.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: acceptance.path))
            XCTAssertEqual(try String(contentsOf: status, encoding: .utf8), "new-session-status")
        }
    }

    func testApplicationLaunchOfMissingBundleDoesNotPublishAcceptance() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await ApplicationLauncher().launch(
                bundleURL: root.appendingPathComponent("missing.app"), arguments: [], environment: [:],
                logURL: root.appendingPathComponent("launch.log"), statusURL: root.appendingPathComponent("launch.status")
            )
            XCTFail("A missing application must not launch")
        } catch ApplicationLauncher.ApplicationLaunchError.invalidBundle(let detail) {
            XCTAssertTrue(detail.contains("missing.app"))
            let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
            XCTAssertTrue(files.isEmpty, "Missing bundles must fail before launch receipts or log files are created")
        }
    }

    func testApplicationMissingOrInvalidExitStatusRemainsUnknown() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("launch.log")
        let status = root.appendingPathComponent("launch.status")
        try Data("Library WDFLDR.SYS not found".utf8).write(to: log)
        let launcher = ApplicationLauncher()
        let missing = launcher.exitResult(logURL: log, statusURL: status)
        XCTAssertEqual(missing.statusCode, -1)
        XCTAssertFalse(missing.terminatedBySignal)
        for value in ["", "signal:0", "signal:999", "exit:-1", "exit:999", "garbage"] {
            try Data(value.utf8).write(to: status)
            let exit = launcher.exitResult(logURL: log, statusURL: status)
            XCTAssertEqual(exit.statusCode, -1, value)
            XCTAssertFalse(exit.terminatedBySignal, value)
            XCTAssertEqual(
                GameExitDiagnostic.summary(statusCode: exit.statusCode, terminatedBySignal: exit.terminatedBySignal, output: exit.output),
                L10n.text("游戏进程已结束，但未取得有效退出状态，无法区分闪退与外部强制退出")
            )
        }
    }

    func testApplicationSessionResetPreventsPreviousExitAndLogFromBeingReused() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("launch.log")
        let status = root.appendingPathComponent("launch.status")
        try Data("Library WDFLDR.SYS not found".utf8).write(to: log)
        try Data("exit:5".utf8).write(to: status)
        try ApplicationLauncher.prepareSessionFiles(logURL: log, statusURL: status)
        let killedWrapper = ApplicationLauncher().exitResult(logURL: log, statusURL: status)
        XCTAssertEqual(killedWrapper.statusCode, -1)
        XCTAssertFalse(killedWrapper.terminatedBySignal)
        XCTAssertEqual(killedWrapper.output, "")
        try Data("this session only".utf8).write(to: log)
        try Data("signal:9\n".utf8).write(to: status)
        let killedChild = ApplicationLauncher().exitResult(logURL: log, statusURL: status)
        XCTAssertEqual(killedChild.statusCode, SIGKILL)
        XCTAssertTrue(killedChild.terminatedBySignal)
        XCTAssertEqual(killedChild.output, "this session only")
    }

    func testRawGameOutputKeepsTheLatestLaunchSeparateByRegion() throws {
        let support = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: support) }
        let logs = support.appendingPathComponent("Logs", isDirectory: true)
        let cn = try XCTUnwrap(ApplicationLauncher.GameOutputLog(
            context: GameLogContext(gameID: "GenshinImpact", gameType: .genshinImpact, region: .cn), logs: logs))
        let global = try XCTUnwrap(ApplicationLauncher.GameOutputLog(
            context: GameLogContext(gameID: "GenshinImpact", gameType: .genshinImpact, region: .global), logs: logs))
        XCTAssertTrue(cn.prepareForLaunch())
        XCTAssertTrue(global.prepareForLaunch())
        XCTAssertEqual(cn.finishDirectOutput("direct Wine output"), "direct Wine output")
        XCTAssertEqual(try String(contentsOf: logs.appendingPathComponent("GenshinImpact/cn/launch.log"), encoding: .utf8),
                       "direct Wine output")
        try Data("game child output".utf8).write(to: global.url)
        XCTAssertEqual(global.finishDirectOutput("helper output"), "game child output\nhelper output")
        XCTAssertEqual(try String(contentsOf: logs.appendingPathComponent("GenshinImpact/global/launch.log"), encoding: .utf8),
                       "game child output\nhelper output")

        XCTAssertTrue(cn.prepareForLaunch())
        XCTAssertEqual(try Data(contentsOf: cn.url), Data())
        XCTAssertEqual(try String(contentsOf: global.url, encoding: .utf8), "game child output\nhelper output")
        let mode = try FileManager.default.attributesOfItem(atPath: global.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testLockDiagnosticsKeepExitFactsAndSeparateWineFromCrossArch() {
        let cross = "CrossArchitecture error: ulock_wait failure: 105"
        let window = "0070:err:system:user_check_not_lock BUG: holding USER lock"
        let assertion = "Assertion failed: (0), function user_check_not_lock, file sysparams.c, line 351."
        func summary(_ text: String, code: Int32 = 5, signal: Bool = false) -> String {
            GameExitDiagnostic.summary(statusCode: code, terminatedBySignal: signal, output: text)
        }
        XCTAssertTrue(summary(cross).contains("CrossArch"))
        XCTAssertTrue(summary(cross).contains("105"))
        XCTAssertEqual(summary(cross + "0"), summary(""))
        XCTAssertEqual(summary(cross + "_ignored"), summary(""))
        XCTAssertEqual(summary("Fake" + cross), summary(""))
        XCTAssertEqual(summary("user_check_not_lock\nBUG: holding USER lock"), summary(""))
        XCTAssertTrue(summary(cross + "\r\n" + window).contains("USER"))
        XCTAssertTrue(summary(assertion, code: SIGABRT, signal: true).contains("SIGABRT"))
        XCTAssertTrue(summary(assertion, code: SIGABRT, signal: true).contains("USER"))
        XCTAssertEqual(summary(cross, code: 0), "")
        XCTAssertEqual(summary(cross, code: -1), summary("", code: -1))
        XCTAssertEqual(summary(cross, code: SIGTERM, signal: true), summary("", code: SIGTERM, signal: true))
        XCTAssertEqual(summary(window, code: SIGKILL, signal: true), summary("", code: SIGKILL, signal: true))
    }

    func testDriverNamesAndOrdinaryExitNumbersDoNotProveAnticheatFailure() {
        for output in ["loaded HoYoKProtect.sys", "WDFLDR.SYS", "err:graphics: failed initialization", "HoYoKProtect.sys\nunrelated operation failed"] {
            let summary = GameExitDiagnostic.summary(statusCode: 5, terminatedBySignal: false, output: output)
            let expected = L10n.text("%@；具体原因请查看本次启动日志", L10n.text("游戏进程异常退出（退出码 %@）", "5"))
            XCTAssertEqual(summary, expected, output)
        }
        // exit(137) 是退出码事实，不能仅按 128+9 反推 SIGKILL。
        let summary = GameExitDiagnostic.summary(statusCode: 137, terminatedBySignal: false, output: "")
        XCTAssertTrue(summary.contains(L10n.text("游戏进程异常退出（退出码 %@）", "137")))
        XCTAssertFalse(summary.contains("SIGKILL"))
        let term = GameExitDiagnostic.summary(statusCode: SIGTERM, terminatedBySignal: true, output: "Library WDFLDR.SYS not found")
        XCTAssertEqual(term, L10n.text("游戏进程收到终止信号（%@）；无法确认是否由用户发起", "SIGTERM"))
    }

    func testGameLauncherWritesKilledChildStatusForCurrentSession() async throws {
        let launcherURL = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("launch.log")
        let status = root.appendingPathComponent("launch.status")
        try Data("Library WDFLDR.SYS not found".utf8).write(to: log)
        try Data("exit:5".utf8).write(to: status)
        try ApplicationLauncher.prepareSessionFiles(logURL: log, statusURL: status)
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: launcherURL.path,
            arguments: ["/bin/sh", "-c", "printf 'current session\\n'; kill -9 $$"],
            environment: ["MIPLAY_LAUNCH_LOG": log.path, "MIPLAY_LAUNCH_STATUS": status.path],
            captureOutput: true
        )
        _ = try await manager.waitForTermination(processID: processID, timeout: 5)
        let exit = ApplicationLauncher().exitResult(logURL: log, statusURL: status)
        XCTAssertEqual(exit.statusCode, SIGKILL)
        XCTAssertTrue(exit.terminatedBySignal)
        XCTAssertTrue(exit.output.contains("current session"))
        XCTAssertFalse(exit.output.contains("WDFLDR"))
    }

    func testDirectGameLauncherStatusPreservesSignalsAndNormalExitCodes() async throws {
        let launcherURL = try XCTUnwrap(Bundle.main.url(forResource: "GameLauncher", withExtension: nil))
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = ProcessManager()
        let scenarios: [(command: String, code: Int32, signaled: Bool)] = [
            ("kill -9 $$", SIGKILL, true), ("kill -15 $$", SIGTERM, true),
            ("exit 137", 137, false), ("exit 143", 143, false)
        ]
        var observedDirectories = Set<URL>()
        for scenario in scenarios {
            let directory: URL
            do {
                let status = ApplicationLauncher.DirectHelperStatus(temporaryRoot: root)
                let statusURL = try XCTUnwrap(status.statusURL)
                directory = statusURL.deletingLastPathComponent()
                XCTAssertTrue(observedDirectories.insert(directory).inserted)
                let beforeLaunch = status.exitResult(output: "")
                XCTAssertEqual(beforeLaunch.statusCode, -1)
                XCTAssertFalse(beforeLaunch.terminatedBySignal)

                let processID = try await manager.launch(executablePath: launcherURL.path,
                    arguments: ["/bin/sh", "-c", "printf 'current child'; \(scenario.command)"],
                    environment: ["MIPLAY_LAUNCH_STATUS": statusURL.path], captureOutput: true)
                let wrapper = try await manager.waitForTermination(processID: processID, timeout: 5)
                XCTAssertEqual(wrapper.statusCode, scenario.signaled ? 128 + scenario.code : scenario.code)
                XCTAssertFalse(wrapper.terminatedBySignal)
                let result = status.exitResult(output: wrapper.output)
                XCTAssertEqual(result.statusCode, scenario.code)
                XCTAssertEqual(result.terminatedBySignal, scenario.signaled)
                XCTAssertEqual(result.output, "current child")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testActualKilledChildIsNotDiagnosedAsAnticheatFailure() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "printf 'Library WDFLDR.SYS not found\\n'; kill -9 $$"],
            captureOutput: true
        )
        let exit = try await manager.waitForTermination(processID: processID, timeout: 5)
        XCTAssertTrue(exit.terminatedBySignal)
        XCTAssertEqual(exit.statusCode, SIGKILL)
        let diagnosis = LaunchOrchestrator.LaunchError.processExited(
            exitCode: exit.statusCode, signal: exit.statusCode, output: exit.output
        ).localizedDescription
        XCTAssertEqual(diagnosis, L10n.text("游戏进程被强制终止（SIGKILL）；可能是手动强制退出或系统终止，无法确认发起方"))
    }

    func testProcessManagerCollectsOutputAndExitStatus() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "printf stdout; printf stderr >&2"],
            captureOutput: true
        )

        let result = try await manager.waitForTermination(processID: processID, timeout: 5)

        XCTAssertEqual(result.statusCode, 0)
        XCTAssertFalse(result.terminatedBySignal)
        XCTAssertTrue(result.output.contains("stdout"))
        XCTAssertTrue(result.output.contains("stderr"))
    }

    func testProcessManagerDrainsLargeConcurrentOutput() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "yes A | head -c 131072; yes B | head -c 131072 >&2"],
            captureOutput: true
        )

        let result = try await manager.waitForTermination(processID: processID, timeout: 5)

        XCTAssertEqual(result.statusCode, 0)
        XCTAssertEqual(result.output.filter { $0 == "A" }.count, 65536)
        XCTAssertEqual(result.output.filter { $0 == "B" }.count, 65536)
    }

    func testProcessManagerCompletesWhileDescendantRetainsOutputPipes() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 8 & printf 'descendant:%s\\n' \"$!\"; printf parent-out; printf parent-err >&2; exit 7"],
            captureOutput: true
        )
        let result = try await manager.waitForTermination(processID: processID, timeout: 5)
        let child = result.output.split(separator: "\n").first
            .flatMap { $0.hasPrefix("descendant:") ? Int32($0.dropFirst("descendant:".count)) : nil }
        defer { if let child { _ = kill(child, SIGTERM) } }

        XCTAssertEqual(result.statusCode, 7)
        XCTAssertFalse(result.terminatedBySignal)
        XCTAssertTrue(result.output.contains("parent-out"))
        XCTAssertTrue(result.output.contains("parent-err"))
        let childPID = try XCTUnwrap(child)
        var childInfo = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        XCTAssertEqual(proc_pidinfo(childPID, PROC_PIDTBSDINFO, 0, &childInfo, infoSize), infoSize)
        XCTAssertNotEqual(childInfo.pbi_status, UInt32(SZOMB), "The owned shell should finish before its descendant")
    }

    func testProcessManagerReportsNonZeroExit() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "printf failure >&2; exit 7"],
            captureOutput: true
        )

        let result = try await manager.waitForTermination(processID: processID, timeout: 5)

        XCTAssertEqual(result.statusCode, 7)
        XCTAssertFalse(result.terminatedBySignal)
        XCTAssertTrue(result.output.contains("failure"))
    }

    func testProcessManagerTimeoutTerminatesAndResumesOnce() async throws {
        let manager = ProcessManager()

        do {
            _ = try await manager.launchAndWait(
                executablePath: "/bin/sh",
                arguments: ["-c", "sleep 30"],
                timeout: 0.1
            )
            XCTFail("Expected timeout")
        } catch let error as ProcessManager.ProcessError {
            guard case .timeout = error else {
                return XCTFail("Unexpected process error: \(error)")
            }
        }
    }

    func testProcessManagerCancellationDoesNotDoubleResume() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30"]
        )
        let waiter = Task {
            try await manager.waitForCompletion(processID: processID, timeout: 30)
        }

        try await Task.sleep(for: .milliseconds(100))
        waiter.cancel()

        do {
            _ = try await waiter.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected. The cancellation handler also requests child cleanup.
        }
        _ = try? await manager.terminateAndWait(processID: processID, force: true, timeout: 5)
    }

    func testProcessManagerRejectsSecondCancelledWaiter() async throws {
        let manager = ProcessManager()
        let processID = try await manager.launch(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30"]
        )
        let firstWaiter = Task {
            try await manager.waitForTermination(processID: processID, timeout: 30)
        }

        try await Task.sleep(for: .milliseconds(100))
        let secondWaiter = Task {
            try await manager.waitForTermination(processID: processID, timeout: 30)
        }
        secondWaiter.cancel()

        do {
            _ = try await secondWaiter.value
            XCTFail("Expected duplicate wait to be rejected")
        } catch let error as ProcessManager.ProcessError {
            guard case .unsupportedOperation = error else {
                return XCTFail("Unexpected duplicate wait error: \(error)")
            }
        }

        firstWaiter.cancel()
        _ = try? await firstWaiter.value
        _ = try? await manager.terminateAndWait(processID: processID, force: true, timeout: 5)
    }

    func testStructuredLogFlushExportAndSanitization() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let secret = "token-secret-(UUID().uuidString)"
        let since = Date()

        await logger.record(.init(
            timestamp: since.addingTimeInterval(-60),
            level: .error,
            module: "ProcessManager",
            eventName: "process.failure",
            operationID: UUID(),
            taskID: "task-1",
            gameID: "genshinImpact",
            phase: "termination",
            result: "failed",
            errorCategory: "processExitedAbnormally",
            messageCode: "process.failure",
            fields: [
                "wineAudioDriverApplied": "true",
                "wineWindowDriverApplied": "true",
                "wineExitModuleApplied": "true",
                "graphicsBackend": "gptk",
                "directX12Requested": "true",
                "directX12ArgumentApplied": "true",
                "automaticReliefRequested": "true",
                "reasonCode": "https://example.com/download?token=\(secret) /Users/private/\(secret)",
                "path": "/Users/private/\(secret)",
                "token": secret
            ]
        ))

        let pending = await logger.pendingEventsForTesting()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.sequence, 1)
        XCTAssertEqual(pending.first?.fields["path"], nil)
        XCTAssertEqual(pending.first?.fields["token"], nil)
        XCTAssertNotEqual(pending.first?.fields["reasonCode"], "https://example.com/download?token=\(secret) /Users/private/\(secret)")
        XCTAssertTrue(pending.first?.sanitizationApplied == true)

        let receipt = try await logger.flush(reason: "explicit")
        XCTAssertEqual(receipt.eventCount, 1)
        let exported = try await logger.exportLogs()
        XCTAssertTrue(exported.contains("process.failure"))
        XCTAssertTrue(exported.contains("\"wineAudioDriverApplied\":\"true\""))
        XCTAssertTrue(exported.contains("\"wineWindowDriverApplied\":\"true\""))
        XCTAssertTrue(exported.contains("\"wineExitModuleApplied\":\"true\""))
        XCTAssertTrue(exported.contains("\"graphicsBackend\":\"gptk\""))
        XCTAssertTrue(exported.contains("\"directX12Requested\":\"true\""))
        XCTAssertTrue(exported.contains("\"directX12ArgumentApplied\":\"true\""))
        XCTAssertTrue(exported.contains("\"automaticReliefRequested\":\"true\""))
        XCTAssertFalse(exported.contains(secret))
        XCTAssertFalse(exported.contains("/Users/private"))
        XCTAssertEqual(exported.split(whereSeparator: \.isNewline).count, 1)

        await logger.record(.init(level: .error, module: "ProcessManager", eventName: "process.other_game",
                                  gameID: "otherGame", phase: "termination", result: "failed", messageCode: "process.other_game"))
        await logger.record(.init(level: .error, module: "ProcessManager", eventName: "process.latest_attempt",
                                  gameID: "genshinImpact", phase: "termination", result: "failed", messageCode: "process.latest_attempt"))
        let scoped = try await logger.exportLogs(forGameID: "genshinImpact", since: since)
        XCTAssertTrue(scoped.contains("process.latest_attempt"))
        XCTAssertFalse(scoped.contains("process.other_game"))
        XCTAssertFalse(scoped.contains("process.failure"))
    }

    func testARMFallbackSurvivesLogSanitization() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = LogWriter(fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root))
        await logger.record(.init(
            level: .warning, module: "LaunchOrchestrator", eventName: "launch.crossarch",
            phase: "running", result: "fallback", messageCode: "launch.crossarch_fallback_fex",
            fields: ["processIdentifier": "123", "arguments": "private-browser-arguments"]
        ))
        await logger.record(.init(
            level: .warning, module: "LaunchOrchestrator", eventName: "launch.arm_runtime",
            phase: "running", result: "fallback", messageCode: "launch.arm_runtime_fallback",
            fields: ["processIdentifier": "123", "armTranslator": "fex", "graphicsBackend": "gptk"]
        ))
        _ = try await logger.flush()
        let exported = try await logger.exportLogs()
        XCTAssertTrue(exported.contains(#""result":"fallback""#))
        XCTAssertTrue(exported.contains("launch.crossarch_fallback_fex"))
        XCTAssertTrue(exported.contains("launch.arm_runtime_fallback"))
        XCTAssertTrue(exported.contains(#""armTranslator":"fex""#))
        XCTAssertTrue(exported.contains(#""graphicsBackend":"gptk""#))
        XCTAssertTrue(exported.contains(#""processIdentifier":"123""#))
        XCTAssertFalse(exported.contains("private-browser-arguments"))
    }

    func testWineForgeRestoreProvenanceSurvivesLogSanitization() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = LogWriter(fileSystemRepository: GameFileSystemRepository(appSupportDirectory: root))
        let tag = WineRuntimeVariant.wine1122X86_64.runtimeTag
        await logger.record(.init(
            level: .info, module: "WineRuntimeProvider", eventName: "wine.storage",
            wineTag: tag, phase: "restore", result: "completed", messageCode: "wine.storage.restored",
            fields: ["archiveKind": "cdc"]
        ))
        _ = try await logger.flush()
        let exported = try await logger.exportLogs()
        XCTAssertTrue(exported.contains(#""archiveKind":"cdc""#))
        XCTAssertTrue(exported.contains(#""module":"WineRuntimeProvider""#))
        XCTAssertTrue(exported.contains("\"wineTag\":\"\(tag)\""))
    }

    func testLegacyLogEntryDoesNotPersistFreeText() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let privateError = "private localized error " + UUID().uuidString

        await logger.error(
            privateError,
            module: "ProcessManager",
            details: "user supplied detail " + privateError
        )

        let pending = await logger.pendingEventsForTesting()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.fields["reasonCode"], "legacy.message")
        XCTAssertTrue(pending.first?.sanitizationApplied == false)

        _ = try await logger.flush()
        let exported = try await logger.exportLogs()
        XCTAssertFalse(exported.contains(privateError))
        XCTAssertFalse(exported.contains("user supplied detail"))
    }

    func testLogFlushFailureRetainsBatchForRetry() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let logDirectory = await fileSystem.logDirectory()
        try Data("not a directory".utf8).write(to: logDirectory)

        await logger.record(.init(
            level: .info,
            module: "LogWriter",
            eventName: "test.flush",
            phase: "test",
            result: "completed",
            messageCode: "test.flush"
        ))

        do {
            _ = try await logger.flush()
            XCTFail("Expected flush to fail when the log directory is a file")
        } catch {
            XCTAssertTrue(error is LogWriter.LogWriterError)
        }
        let pendingAfterFailure = await logger.pendingEventsForTesting()
        XCTAssertEqual(pendingAfterFailure.count, 1)

        try FileManager.default.removeItem(at: logDirectory)
        _ = try await logger.flush()
        let pendingAfterRetry = await logger.pendingEventsForTesting()
        XCTAssertTrue(pendingAfterRetry.isEmpty)
    }

    func testStructuredLogSequenceIsActorSerializedAndRotationIsExported() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(
            fileSystemRepository: fileSystem,
            maxLogFileSize: 1_024,
            maxEventsBeforeFlush: 1_000
        )

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    await logger.record(.init(
                        level: .info,
                        module: "General",
                        eventName: "test.event",
                        phase: "test",
                        result: "completed",
                        messageCode: "test.event",
                        fields: ["reasonCode": "event-\(index)-\(String(repeating: "x", count: 120))"]
                    ))
                }
            }
        }

        let pending = await logger.pendingEventsForTesting()
        XCTAssertEqual(pending.count, 20)
        XCTAssertEqual(pending.map(\.sequence), Array(1...20))
        _ = try await logger.flush()

        for index in 20..<40 {
            await logger.record(.init(
                level: .info,
                module: "General",
                eventName: "test.event",
                phase: "test",
                result: "completed",
                messageCode: "test.event",
                fields: ["reasonCode": "event-\(index)-\(String(repeating: "y", count: 120))"]
            ))
        }
        _ = try await logger.flush()

        let logDirectory = await fileSystem.logDirectory().appendingPathComponent("App", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logDirectory.appendingPathComponent("miplay.log.1").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: logDirectory.appendingPathComponent("miplay.log.4").path))
        let exported = try await logger.exportLogs()
        XCTAssertEqual(exported.split(whereSeparator: \.isNewline).count, 40)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sequences = try exported.split(whereSeparator: \.isNewline).map { line -> UInt64 in
            let event = try decoder.decode(LogWriter.LogEvent.self, from: Data(line.utf8))
            return event.sequence
        }
        XCTAssertEqual(sequences, Array(1...40))
    }

    func testStructuredLogsSeparateGamesAndRegionsAndExportLegacyFiles() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(fileSystemRepository: repository)
        let logs = await repository.logDirectory()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let genshin = GameType.genshinImpact.rawValue
        let rail = GameType.honkaiStarRail.rawValue
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let legacy = LogWriter.LogEvent(timestamp: date, sequence: 99, level: .info, module: "General",
                                        eventName: "legacy.session", gameID: genshin, phase: "test",
                                        result: "completed", messageCode: "legacy.session")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var legacyData = try encoder.encode(legacy)
        legacyData.append(0x0A)
        let legacyURL = logs.appendingPathComponent("miplay.log.1")
        try legacyData.write(to: legacyURL)

        let cn = GameLogContext(gameID: genshin, gameType: .genshinImpact, region: .cn)
        let global = GameLogContext(gameID: genshin, gameType: .genshinImpact, region: .global)
        let secondGame = GameLogContext(gameID: rail, gameType: .honkaiStarRail, region: .cn)
        for (scope, eventName) in [(cn, "cn.session"), (global, "global.session"), (secondGame, "rail.session")] {
            await GameLogContext.$current.withValue(scope) {
                // A legacy call within the task inherits its game's scope.
                await logger.record(.init(timestamp: date.addingTimeInterval(60), level: .info,
                                          module: "General", eventName: eventName, phase: "test",
                                          result: "completed", messageCode: eventName))
            }
        }
        await logger.record(.init(level: .info, module: "General", eventName: "unknown.session", gameID: rail,
                                  phase: "test", result: "completed", messageCode: "unknown.session"))
        await logger.record(.init(level: .info, module: "General", eventName: "app.session", gameID: "..",
                                  phase: "test", result: "completed", messageCode: "app.session"))
        _ = try await logger.flush()

        for (scope, eventName) in [(cn, "cn.session"), (global, "global.session"), (secondGame, "rail.session")] {
            let url = scope.directory(in: logs).appendingPathComponent("miplay.log")
            let content = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(content.split(whereSeparator: \.isNewline).count, 1)
            XCTAssertTrue(content.contains(eventName))
        }
        let unknown = logs.appendingPathComponent(rail).appendingPathComponent("unknown/miplay.log")
        XCTAssertTrue(try String(contentsOf: unknown, encoding: .utf8).contains("unknown.session"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: logs.appendingPathComponent("App/miplay.log").path))
        XCTAssertEqual(try Data(contentsOf: legacyURL), legacyData)

        let scoped = try await logger.exportLogs(forGameID: genshin)
        XCTAssertEqual(scoped.split(whereSeparator: \.isNewline).count, 3)
        XCTAssertTrue(scoped.split(whereSeparator: \.isNewline).first?.contains("legacy.session") == true)
        XCTAssertTrue(scoped.contains("cn.session"))
        XCTAssertTrue(scoped.contains("global.session"))
        XCTAssertFalse(scoped.contains("rail.session"))

        let rawLog = cn.directory(in: logs).appendingPathComponent("launch.log")
        try Data("raw game output".utf8).write(to: rawLog)
        let all = try await logger.exportLogs()
        XCTAssertEqual(all.split(whereSeparator: \.isNewline).count, 6)
        XCTAssertFalse(all.contains("raw game output"))
        try await logger.clearLogs()
        let cleared = try await logger.exportLogs()
        XCTAssertEqual(cleared, "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rawLog.path))
    }

    func testPartitionFlushRetriesOnlyTheDirectoryThatFailed() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(fileSystemRepository: repository)
        let directory = await repository.logDirectory()
        let game = GameType.zenlessZoneZero
        let blocked = directory.appendingPathComponent(game.rawValue).appendingPathComponent("global")
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: blocked)

        for region: GameClientRegion in [.cn, .global] {
            await logger.record(.init(level: .info, module: "General", eventName: "test.partition",
                                      gameID: game.rawValue, gameType: game, gameRegion: region, phase: "test",
                                      result: "completed", messageCode: "test.partition"))
        }
        do {
            _ = try await logger.flush()
            XCTFail("Expected the blocked partition to fail")
        } catch LogWriter.LogWriterError.flushFailed {}
        let pending = await logger.pendingEventsForTesting()
        XCTAssertEqual(pending.map(\.gameRegion), [.global])
        try FileManager.default.removeItem(at: blocked)
        let retry = try await logger.flush()
        XCTAssertEqual(retry.eventCount, 1)
        let exported = try await logger.exportLogs(forGameID: game.rawValue)
        XCTAssertEqual(exported.split(whereSeparator: \.isNewline).count, 2)
    }

    func testLogExportUsesSchedulerTerminalFact() async throws {
        let fixture = try await makeScheduler()
        let receipt = try await fixture.scheduler.enqueueReceipt(type: .logExport, gameId: nil)
        let task = try await waitForTask(receipt.taskID, scheduler: fixture.scheduler)
        XCTAssertEqual(task.state, .completed)
        XCTAssertTrue(task.outcome == "exported" || task.outcome == "empty")
        let logExportResult = await fixture.scheduler.logExportResult(for: receipt.taskID)
        XCTAssertNotNil(logExportResult)
    }

}

@MainActor extension MiPlayCoreTests {
    private func graphicsPEFixture(marker: UInt8 = 0) -> Data {
        var bytes = [UInt8](repeating: 0, count: 256)
        bytes[0] = 0x4d; bytes[1] = 0x5a; bytes[60] = 64
        bytes[64] = 0x50; bytes[65] = 0x45
        bytes[68] = 0x64; bytes[69] = 0x86
        bytes[84] = 2; bytes[88] = 0x0b; bytes[89] = 2
        bytes[255] = marker
        return Data(bytes)
    }

    private func graphicsMachOFixture(fat: Bool = false) -> Data {
        var thin = [UInt8](repeating: 0, count: 32)
        thin[0] = 0xcf; thin[1] = 0xfa; thin[2] = 0xed; thin[3] = 0xfe
        thin[4] = 7; thin[7] = 1; thin[12] = 6
        guard fat else { return Data(thin) }
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes[0] = 0xca; bytes[1] = 0xfe; bytes[2] = 0xba; bytes[3] = 0xbe
        bytes[7] = 1; bytes[8] = 1; bytes[11] = 7
        bytes[19] = 32; bytes[23] = 32
        bytes.replaceSubrange(32..<64, with: thin)
        return Data(bytes)
    }

    private func writeDXMTComponentFixture(at root: URL, marker: UInt8 = 0, structured: Bool = false) throws {
        let windows = structured ? root.appendingPathComponent("x86_64-windows") : root
        let unix = structured ? root.appendingPathComponent("x86_64-unix") : root
        try FileManager.default.createDirectory(at: windows, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unix, withIntermediateDirectories: true)
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll", "nvapi64.dll", "nvngx.dll"] {
            try graphicsPEFixture(marker: marker).write(to: windows.appendingPathComponent(name))
        }
        try graphicsMachOFixture(fat: structured).write(to: unix.appendingPathComponent("winemetal.so"))
        try Data("test-\(marker)".utf8).write(to: root.appendingPathComponent("VERSION"))
    }

    private func writeGPTKComponentFixture(at outer: URL) throws -> URL {
        let root = outer.appendingPathComponent("redist/lib", isDirectory: true)
        let framework = root.appendingPathComponent("external/D3DMetal.framework", isDirectory: true)
        let version = framework.appendingPathComponent("Versions/A", isDirectory: true)
        let resources = version.appendingPathComponent("Resources", isDirectory: true)
        let windows = root.appendingPathComponent("wine/x86_64-windows", isDirectory: true)
        let unix = root.appendingPathComponent("wine/x86_64-unix", isDirectory: true)
        for directory in [resources, windows, unix] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try graphicsMachOFixture(fat: true).write(to: version.appendingPathComponent("D3DMetal"))
        try graphicsMachOFixture().write(to: root.appendingPathComponent("external/libd3dshared.dylib"))
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "4.0b3"], format: .xml, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        for (name, target) in [("Versions/Current", "A"), ("D3DMetal", "Versions/Current/D3DMetal"), ("Resources", "Versions/Current/Resources")] {
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent(name).path, withDestinationPath: target)
        }
        for name in ["d3d10", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx-on-metalfx"] {
            try graphicsPEFixture().write(to: windows.appendingPathComponent(name + ".dll"))
            try FileManager.default.createSymbolicLink(atPath: unix.appendingPathComponent(name + ".so").path,
                                                     withDestinationPath: "../../external/libd3dshared.dylib")
        }
        try Data("Test license".utf8).write(to: outer.appendingPathComponent("License.rtf"))
        return root
    }

    func testGraphicsStoreSeedsOncePreservesImportedDXMTAndSwitchesVersions() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("bundled")
        let imported = root.appendingPathComponent("new-dxmt")
        try writeDXMTComponentFixture(at: bundled)
        try writeDXMTComponentFixture(at: imported, marker: 1, structured: true)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.prepareDXMT(bundledDirectory: bundled)
        let update = try await store.importComponent(from: imported, backend: .dxmt)
        XCTAssertNotEqual(seed.id, update.id)
        XCTAssertEqual(update.directoryURL.deletingLastPathComponent(), store.rootURL.appendingPathComponent("dxmt"))
        XCTAssertEqual(try Data(contentsOf: update.directoryURL.appendingPathComponent("d3d11.dll")), graphicsPEFixture(marker: 1))
        let reseed = try await store.prepareDXMT(bundledDirectory: bundled)
        XCTAssertEqual(reseed, update, "A subsequent bundled seed must not downgrade the user's component")
        let versions = try await store.installedVersions(backend: .dxmt)
        XCTAssertEqual(Set(versions.map(\.id)), Set([seed.id, update.id]))
        let selected = try await store.select(id: seed.id, backend: .dxmt)
        XCTAssertEqual(selected, seed)
        let current = try await store.selected(backend: .dxmt)
        XCTAssertEqual(current, seed)
        let gptk = try await store.selected(backend: .gptk)
        XCTAssertNil(gptk)
    }

    func testGraphicsStoreRetainsBundledDXMTAfterImportWithoutChangingSelection() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("bundled")
        let downloaded = root.appendingPathComponent("downloaded")
        try writeDXMTComponentFixture(at: bundled)
        try writeDXMTComponentFixture(at: downloaded, marker: 1, structured: true)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let update = try await store.importComponent(from: downloaded, backend: .dxmt)
        let pointerURL = store.rootURL.appendingPathComponent("dxmt/current.json")
        let pointer = try Data(contentsOf: pointerURL)

        let seed = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
        let repeatedSeed = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
        XCTAssertEqual(repeatedSeed, seed)
        XCTAssertNotEqual(seed.id, update.id)
        XCTAssertEqual(try Data(contentsOf: pointerURL), pointer, "Making rollback available must not change the active version")
        let selectedUpdate = try await store.selected(backend: .dxmt)
        XCTAssertEqual(selectedUpdate, update)
        let versions = try await store.installedVersions(backend: .dxmt)
        XCTAssertEqual(Set(versions.map(\.id)), Set([seed.id, update.id]))

        let rollback = try await store.select(id: seed.id, backend: .dxmt)
        XCTAssertEqual(rollback, seed)
        XCTAssertEqual(try Data(contentsOf: rollback.directoryURL.appendingPathComponent("d3d11.dll")), graphicsPEFixture())
        XCTAssertEqual(try Data(contentsOf: update.directoryURL.appendingPathComponent("d3d11.dll")), graphicsPEFixture(marker: 1),
                       "Rollback must leave the former version valid for a running session")
    }

    func testGraphicsStoreRegistersBundledDXMTWithoutSelectingIt() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("bundled")
        try writeDXMTComponentFixture(at: bundled)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
        let current = try await store.selected(backend: .dxmt)
        XCTAssertNil(current)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.rootURL.appendingPathComponent("dxmt/current.json").path))
        let prepared = try await store.prepareDXMT(bundledDirectory: bundled)
        XCTAssertEqual(prepared, seed)
        let selected = try await store.selected(backend: .dxmt)
        XCTAssertEqual(selected, seed)
    }

    func testGraphicsStoreBundledRollbackDoesNotMaskCorruptCurrentSelection() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("bundled")
        let downloaded = root.appendingPathComponent("downloaded")
        try writeDXMTComponentFixture(at: bundled)
        try writeDXMTComponentFixture(at: downloaded, marker: 1)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let update = try await store.importComponent(from: downloaded, backend: .dxmt)
        let pointerURL = store.rootURL.appendingPathComponent("dxmt/current.json")
        let pointer = try Data(contentsOf: pointerURL)
        let corruptFile = update.directoryURL.appendingPathComponent("dxgi.dll")
        let corruptBytes = graphicsPEFixture(marker: 9)
        try corruptBytes.write(to: corruptFile)

        let seed = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
        XCTAssertEqual(try Data(contentsOf: pointerURL), pointer)
        do { _ = try await store.selected(backend: .dxmt); XCTFail("Corrupt selection still requires explicit recovery") }
        catch { }
        do { _ = try await store.prepareDXMT(bundledDirectory: bundled); XCTFail("Launching must not silently use the available fallback") }
        catch { }
        let rollback = try await store.select(id: seed.id, backend: .dxmt)
        XCTAssertEqual(rollback, seed)
        let current = try await store.selected(backend: .dxmt)
        XCTAssertEqual(current, seed)
        XCTAssertEqual(try Data(contentsOf: corruptFile), corruptBytes, "Do not overwrite an immutable old component in place")
    }

    func testGraphicsStoreFailedOrCancelledBundledRegistrationPreservesSelection() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("bundled")
        let downloaded = root.appendingPathComponent("downloaded")
        try writeDXMTComponentFixture(at: bundled)
        try writeDXMTComponentFixture(at: downloaded, marker: 1)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let update = try await store.importComponent(from: downloaded, backend: .dxmt)
        let pointerURL = store.rootURL.appendingPathComponent("dxmt/current.json")
        let pointer = try Data(contentsOf: pointerURL)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled)
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled registration must not publish a component") }
        catch is CancellationError { }
        catch { XCTFail("Expected cancellation, received \(error)") }
        try FileManager.default.removeItem(at: bundled.appendingPathComponent("d3d11.dll"))
        do { _ = try await store.ensureBundledDXMTAvailable(bundledDirectory: bundled); XCTFail("Incomplete bundled input must fail") }
        catch { }

        XCTAssertEqual(try Data(contentsOf: pointerURL), pointer)
        let current = try await store.selected(backend: .dxmt)
        XCTAssertEqual(current, update)
        let versions = try await store.installedVersions(backend: .dxmt)
        XCTAssertEqual(versions, [update])
        let remaining = try FileManager.default.contentsOfDirectory(atPath: store.rootURL.appendingPathComponent("dxmt").path)
        XCTAssertFalse(remaining.contains { $0.hasPrefix(".import-") }, "Failed registration must remove its staging directory")
    }

    func testGraphicsStoreRejectsIncompleteAndWrongArchitectureImportWithoutChangingSelection() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("dxmt")
        try writeDXMTComponentFixture(at: source)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.importComponent(from: source, backend: .dxmt)
        try FileManager.default.removeItem(at: source.appendingPathComponent("nvngx.dll"))
        do { _ = try await store.importComponent(from: source, backend: .dxmt); XCTFail("Unpaired NV extensions must be rejected") }
        catch { }
        var invalidPE = graphicsPEFixture()
        invalidPE[68] = 0x4c; invalidPE[69] = 1
        try invalidPE.write(to: source.appendingPathComponent("nvngx.dll"))
        do { _ = try await store.importComponent(from: source, backend: .dxmt); XCTFail("x86 PE cannot be imported for a 64-bit renderer") }
        catch { }
        let current = try await store.selected(backend: .dxmt)
        XCTAssertEqual(current, seed)
        let versions = try await store.installedVersions(backend: .dxmt)
        XCTAssertEqual(versions.count, 1)
    }

    func testGraphicsStoreDetectsTamperingAndDoesNotFallBackToBundledDXMT() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("dxmt")
        try writeDXMTComponentFixture(at: source)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.importComponent(from: source, backend: .dxmt)
        try graphicsPEFixture(marker: 9).write(to: seed.directoryURL.appendingPathComponent("dxgi.dll"))
        do { _ = try await store.selected(backend: .dxmt); XCTFail("Selected bytes changed") }
        catch { }
        do { _ = try await store.prepareDXMT(bundledDirectory: source); XCTFail("A corrupt explicit selection cannot silently fall back") }
        catch { }
        do { _ = try await store.select(id: "../../escape", backend: .dxmt); XCTFail("Selection IDs cannot address paths") }
        catch { }
        let pointer = try Data(contentsOf: store.rootURL.appendingPathComponent("dxmt/current.json"))
        XCTAssertTrue(String(decoding: pointer, as: UTF8.self).contains(seed.id))
    }

    func testBundledGPTKCrossArchitecture() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL())
            .appendingPathComponent("gptk")
        let store = GraphicsComponentStore(supportDirectory: root)
        let component = try await store.ensureBundledGPTKAvailable(bundledDirectory: bundled)
        let bridge = component.directoryURL.appendingPathComponent("wine/aarch64-unix/libcrossarchitecture.so")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bridge.path))
        let reloaded = try await store.ensureBundledGPTKAvailable(bundledDirectory: bundled)
        XCTAssertEqual(component, reloaded)
    }

    func testGraphicsStorePreservesGPTKFrameworkAndUnixBridgeLinksAndDocumentation() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("evaluation")
        _ = try writeGPTKComponentFixture(at: source)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let component = try await store.importComponent(from: source, backend: .gptk)
        XCTAssertTrue(component.displayName.contains("4.0b3"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: component.directoryURL.appendingPathComponent("external/D3DMetal.framework/Versions/Current").path), "A")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: component.directoryURL.appendingPathComponent("wine/x86_64-unix/nvngx-on-metalfx.so").path), "../../external/libd3dshared.dylib")
        XCTAssertTrue(FileManager.default.fileExists(atPath: component.directoryURL.appendingPathComponent("wine/x86_64-windows/d3d12core.dll").path))
        XCTAssertEqual(try Data(contentsOf: component.directoryURL.appendingPathComponent("License.rtf")), Data("Test license".utf8))
        let current = try await store.selected(backend: .gptk)
        XCTAssertEqual(current, component)
    }

    func testGraphicsStoreSeedsBundledGPTKOnlyWhenNoSelectionExists() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundledOuter = root.appendingPathComponent("bundled")
        let bundled = try writeGPTKComponentFixture(at: bundledOuter)
        let importedOuter = root.appendingPathComponent("imported")
        let importedRoot = try writeGPTKComponentFixture(at: importedOuter)
        let importedInfo = importedRoot.appendingPathComponent(
            "external/D3DMetal.framework/Versions/A/Resources/Info.plist"
        )
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": "4.0b4"],
            format: .xml, options: 0
        ).write(to: importedInfo)

        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.prepareGPTK(bundledDirectory: bundled)
        XCTAssertEqual(seed.backend, .gptk)
        let selectedSeed = try await store.selected(backend: .gptk)
        XCTAssertEqual(selectedSeed, seed)

        let imported = try await store.importComponent(from: importedOuter, backend: .gptk)
        XCTAssertNotEqual(imported.id, seed.id)
        let reseed = try await store.prepareGPTK(bundledDirectory: bundled)
        XCTAssertEqual(reseed, imported, "A bundled seed must not overwrite the user's GPTK selection")
    }

    func testGraphicsStoreIgnoresFinderMetadataInInstalledComponent() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("evaluation")
        _ = try writeGPTKComponentFixture(at: source)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let component = try await store.importComponent(from: source, backend: .gptk)
        try Data("finder".utf8).write(to: component.directoryURL.appendingPathComponent(".DS_Store"))
        try Data("finder".utf8).write(to: component.directoryURL.appendingPathComponent("wine/.DS_Store"))
        let selected = try await store.selected(backend: .gptk)
        XCTAssertEqual(selected, component)
    }

    func testGraphicsStoreRejectsLinksEscapingImportAndVersionDirectories() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("evaluation")
        let library = try writeGPTKComponentFixture(at: source)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let selected = try await store.importComponent(from: source, backend: .gptk)
        let link = library.appendingPathComponent("external/D3DMetal.framework/Resources")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        do { _ = try await store.importComponent(from: source, backend: .gptk); XCTFail("Framework cannot reference an outside directory") }
        catch { }
        let current = try await store.selected(backend: .gptk)
        XCTAssertEqual(current, selected)
        let bridge = selected.directoryURL.appendingPathComponent("wine/x86_64-unix/d3d11.so")
        try FileManager.default.removeItem(at: bridge)
        try FileManager.default.createSymbolicLink(atPath: bridge.path, withDestinationPath: "../../../outside.dylib")
        do { _ = try await store.selected(backend: .gptk); XCTFail("Stored version links are revalidated") }
        catch { }

        let dxmt = root.appendingPathComponent("dxmt")
        try writeDXMTComponentFixture(at: dxmt)
        let dll = dxmt.appendingPathComponent("d3d11.dll")
        try FileManager.default.removeItem(at: dll)
        try FileManager.default.createSymbolicLink(atPath: dll.path, withDestinationPath: "dxgi.dll")
        do { _ = try await store.importComponent(from: dxmt, backend: .dxmt); XCTFail("DLL symlinks outside the framework are not package files") }
        catch { }
    }
}

@MainActor extension MiPlayCoreTests {
    func testGraphicsStoreMutationLockPreservesSelectionAcrossStoreInstances() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("dxmt")
        try writeDXMTComponentFixture(at: source)
        let support = root.appendingPathComponent("support")
        let first = GraphicsComponentStore(supportDirectory: support)
        let second = GraphicsComponentStore(supportDirectory: support)
        let seed = try await first.prepareDXMT(bundledDirectory: source)
        let held = try SophonDirectoryLock.acquire(at: first.rootURL.appendingPathComponent("dxmt"))
        do { _ = try await second.importComponent(from: source, backend: .dxmt); XCTFail("Another process owns the component directory") }
        catch { }
        do { _ = try await second.prepareDXMT(bundledDirectory: source); XCTFail("Seed must observe the same mutation lock") }
        catch { }
        do { _ = try await second.ensureBundledDXMTAvailable(bundledDirectory: source); XCTFail("Rollback registration must observe the same mutation lock") }
        catch { }
        held.release()
        let result = try await second.prepareDXMT(bundledDirectory: source)
        XCTAssertEqual(result, seed)
    }
}

@MainActor extension MiPlayCoreTests {
    func testCrossArchStagesSelectedEmulatorAndRestoresPrivateGeneration() async throws {
        let fm = FileManager.default
        let support = try XCTUnwrap(fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let source = WineRuntimeDescriptor.wine1122ARM64.sourceRoot(support: support.appendingPathComponent("MiPlay"))
        try XCTSkipUnless(fm.isExecutableFile(atPath: source.appendingPathComponent("bin/wine").path),
                          "Requires the pinned ARM64 Wine installation in MiPlay")
        let root = try makeTemporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let runtime = root.appendingPathComponent("runtime")
        let prefix = root.appendingPathComponent("prefix")
        let system = prefix.appendingPathComponent("drive_c/windows/system32")
        try fm.createDirectory(at: system, withIntermediateDirectories: true)
        for arch in ["aarch64-unix", "aarch64-windows"] {
            let path = "lib/wine/" + arch
            let directory = runtime.appendingPathComponent(path)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let names = arch == "aarch64-unix" ? ["ntdll.so", "winemac.so", "libarm64ecfex.so"] :
                ["xtajit64.dll", "libarm64ecfex.dll", "d3d10.dll", "d3d11.dll", "d3d12.dll", "d3d12core.dll", "dxgi.dll"]
            for name in names {
                try fm.copyItem(at: source.appendingPathComponent(path + "/" + name), to: directory.appendingPathComponent(name))
            }
        }
        let marker: [String: Any] = ["schema": 1, "tag": "wine-11-22-alpha1", "runtimePath": runtime.resolvingSymlinksInPath().path]
        try JSONSerialization.data(withJSONObject: marker).write(to: prefix.appendingPathComponent(".miplay-experimental-prefix.json"))
        let bundled = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL()).appendingPathComponent("gptk")
        let component = try await GraphicsComponentStore(supportDirectory: root).ensureBundledGPTKAvailable(bundledDirectory: bundled)
        let loader = runtime.appendingPathComponent("lib/wine/aarch64-windows/xtajit64.dll")
        let original = try Data(contentsOf: loader)
        let installed = system.appendingPathComponent("xtajit64.dll")
        try original.write(to: installed)
        let apple = try Data(contentsOf: bundled.appendingPathComponent("wine/aarch64-windows/libcrossarchitecture.dll"))
        _ = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: loader), apple)
        XCTAssertEqual(try Data(contentsOf: installed), apple)
        let bridge = runtime.appendingPathComponent("lib/wine/aarch64-unix/d3d11.so")
        XCTAssertTrue(fm.fileExists(atPath: bridge.path))
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: loader), original)
        XCTAssertEqual(try Data(contentsOf: installed), original)
        XCTAssertFalse(fm.fileExists(atPath: bridge.path))
        try apple.write(to: installed)
        _ = try ExperimentalDXMTDeployment.stage(component: component, runtimeRootURL: runtime, prefixURL: prefix, useFEX: true)
        XCTAssertEqual(try Data(contentsOf: installed), original)
        XCTAssertFalse(fm.fileExists(atPath: runtime.appendingPathComponent("lib/external/CrossArchitecture.framework").path))
        XCTAssertTrue(fm.fileExists(atPath: bridge.path))
        try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtime, prefixURL: prefix)
        XCTAssertEqual(try Data(contentsOf: installed), apple)
        var overrides = GameCompatibilityOverrides()
        for enabled in [true, false] {
            overrides[.fex] = enabled
            XCTAssertEqual(LaunchCompatibilityEnvironment.profile(for: .genshinImpact, overrides: overrides).useFEX, enabled)
        }
    }
}

@MainActor extension MiPlayCoreTests {
    func testCrossArchEvidenceRequiresGameNameAndMappedModule() async throws {
        let executable = try XCTUnwrap(Bundle.main.executableURL).resolvingSymlinksInPath().path
        let module = try XCTUnwrap(Bundle(for: MiPlayCoreTests.self).executableURL).resolvingSymlinksInPath().path
        let mapped = await WineMappedFile.processMapping(executable, and: module)
        XCTAssertEqual(mapped, getpid())
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("unmapped")
        try Data([1]).write(to: file)
        let unmapped = await WineMappedFile.processMapping(file.path, and: module)
        XCTAssertNil(unmapped)
        let wrongModule = await WineMappedFile.processMapping(executable, and: file.path)
        XCTAssertNil(wrongModule)
        let summary = GameExitDiagnostic.summary(statusCode: 5, terminatedBySignal: false,
            output: "wine: Unhandled page fault on execute access to 000000019DC7ED9C at address 000000019DC7ED9C")
        XCTAssertTrue(summary.contains("执行访问冲突"))
    }
}
