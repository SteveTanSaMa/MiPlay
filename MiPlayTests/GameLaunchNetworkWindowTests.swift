import XCTest
@testable import MiPlay

private actor OfflineWindowAuthorizationCapture {
    var helper: URL?
    var stop: URL?

    func record(helper: URL, stop: URL) {
        self.helper = helper
        self.stop = stop
    }
}

private actor OfflineWindowAuthorizationGate {
    private var continuation: CheckedContinuation<String, Never>?
    private var released = false

    var isWaiting: Bool { continuation != nil }

    func waitForReady() async -> String {
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume(returning: "MIPLAY_OFFLINE_READY\n")
            } else {
                self.continuation = continuation
            }
        }
    }

    func release() {
        released = true
        continuation?.resume(returning: "MIPLAY_OFFLINE_READY\n")
        continuation = nil
    }
}

@MainActor extension MiPlayCoreTests {
    private func makeOfflineWindowHelper(in directory: URL) throws -> URL {
        let helper = directory.appendingPathComponent("Network helper's executable")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        return helper
    }

    func testGameLaunchNetworkWindowRequiresOfflineReadyAndProvidesIdempotentStop() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeOfflineWindowHelper(in: directory)
        let capture = OfflineWindowAuthorizationCapture()
        let window = try await GameLaunchNetworkWindow.begin(
            gameName: "测试游戏", processManager: ProcessManager(), helperURL: helper,
            authorize: { selectedHelper, stop in
                await capture.record(helper: selectedHelper, stop: stop)
                return "MIPLAY_OFFLINE_READY\n"
            }
        )
        defer { try? FileManager.default.removeItem(at: window.stopPath.deletingLastPathComponent()) }
        let authorizedHelper = await capture.helper
        let authorizedStop = await capture.stop
        XCTAssertEqual(authorizedHelper, helper)
        XCTAssertEqual(authorizedStop, window.stopPath)
        XCTAssertEqual(window.firstFramePath, window.stopPath.deletingLastPathComponent().appendingPathComponent("first-frame"))
        XCTAssertEqual(window.environment, ["MIPLAY_FIRST_FRAME_PATH": window.firstFramePath.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: window.firstFramePath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: window.stopPath.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: window.stopPath.deletingLastPathComponent().path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        window.requestEnd()
        window.requestEnd()
        XCTAssertTrue(FileManager.default.fileExists(atPath: window.stopPath.path))
    }

    func testGameLaunchNetworkWindowFailureOrCancellationRequestsRestoration() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeOfflineWindowHelper(in: directory)
        for scenario in ["missingReady", "authorizationFailure", "authorizationCancelled", "cancelledAfterReady"] {
            let capture = OfflineWindowAuthorizationCapture()
            let attempt = Task {
                try await GameLaunchNetworkWindow.begin(
                    gameName: "测试游戏", processManager: ProcessManager(), helperURL: helper,
                    authorize: { selectedHelper, stop in
                        await capture.record(helper: selectedHelper, stop: stop)
                        if scenario == "authorizationFailure" { throw CocoaError(.userCancelled) }
                        if scenario == "authorizationCancelled" { throw CancellationError() }
                        if scenario == "cancelledAfterReady" {
                            withUnsafeCurrentTask { $0?.cancel() }
                            return "MIPLAY_OFFLINE_READY\n"
                        }
                        return "Network services are still available\n"
                    }
                )
            }
            do {
                _ = try await attempt.value
                XCTFail("The launch window must not begin for \(scenario)")
            } catch {
                if scenario == "cancelledAfterReady" || scenario == "authorizationCancelled" {
                    XCTAssertTrue(error is CancellationError)
                }
                if scenario == "authorizationFailure" {
                    XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)
                    XCTAssertEqual((error as NSError).code, NSUserCancelledError)
                }
            }
            let capturedStop = await capture.stop
            let stop = try XCTUnwrap(capturedStop)
            defer { try? FileManager.default.removeItem(at: stop.deletingLastPathComponent()) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path),
                          "A failed or cancelled authorization must request helper restoration")
        }
    }

    func testGameLaunchNetworkWindowProcessFailuresReportNetworkPreparationWithoutRawOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeOfflineWindowHelper(in: directory)
        let privateDetail = "sensitive authorization fixture output"
        let failures: [(error: ProcessManager.ProcessError, evidence: GameLaunchNetworkWindow.FailureEvidence)] = [
            (.exitWithError(exitCode: 1, signal: nil, output: privateDetail),
             .init(category: "processExitedAbnormally", exitCode: 1)),
            (.timeout(privateDetail), .init(category: "processTimedOut")),
            (.launchFailed(privateDetail), .init(category: "processStartFailed"))
        ]
        for failure in failures {
            let capture = OfflineWindowAuthorizationCapture()
            do {
                _ = try await GameLaunchNetworkWindow.begin(
                    gameName: "测试游戏", processManager: ProcessManager(), helperURL: helper,
                    authorize: { selectedHelper, stop in
                        await capture.record(helper: selectedHelper, stop: stop)
                        throw failure.error
                    }
                )
                XCTFail("A failed network helper must prevent the launch window from beginning")
            } catch let error as GameLaunchNetworkWindow.PreparationError {
                XCTAssertEqual(error.localizedDescription, L10n.text("断网启动准备失败，已请求恢复网络"))
                XCTAssertEqual(error.evidence, failure.evidence)
                XCTAssertFalse(error.localizedDescription.contains(privateDetail))
            } catch {
                XCTFail("Helper errors must be attributed to network preparation, received: \(type(of: error))")
            }
            let capturedStop = await capture.stop
            let stop = try XCTUnwrap(capturedStop)
            defer { try? FileManager.default.removeItem(at: stop.deletingLastPathComponent()) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path),
                          "Network preparation failures must still request restoration")
        }
    }

    func testGameLaunchNetworkWindowCancellationRequestsStopWhileAuthorizationIsPending() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeOfflineWindowHelper(in: directory)
        let capture = OfflineWindowAuthorizationCapture()
        let gate = OfflineWindowAuthorizationGate()
        let attempt = Task {
            try await GameLaunchNetworkWindow.begin(
                gameName: "测试游戏", processManager: ProcessManager(), helperURL: helper,
                authorize: { selectedHelper, stop in
                    await capture.record(helper: selectedHelper, stop: stop)
                    return await gate.waitForReady()
                }
            )
        }
        defer {
            attempt.cancel()
            Task { await gate.release() }
        }
        let authorizationDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < authorizationDeadline {
            if await gate.isWaiting { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let authorizationIsPending = await gate.isWaiting
        XCTAssertTrue(authorizationIsPending, "The fixture authorization must be suspended before cancellation")
        let stop = await capture.stop
        defer {
            if let stop { try? FileManager.default.removeItem(at: stop.deletingLastPathComponent()) }
        }
        attempt.cancel()
        if let stop {
            let restorationDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: stop.path), ContinuousClock.now < restorationDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path),
                          "Cancellation must leave a stop request before authorization returns")
        } else {
            XCTFail("The suspended authorization must have received its stop path")
        }
        let stillWaiting = await gate.isWaiting
        XCTAssertTrue(stillWaiting, "The authorization closure must still be pending when its stop marker is checked")
        await gate.release()
        do {
            _ = try await attempt.value
            XCTFail("The cancelled launch window must not return ready")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testGameLaunchNetworkWindowRejectsMissingHelperBeforeAuthorization() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = OfflineWindowAuthorizationCapture()
        do {
            _ = try await GameLaunchNetworkWindow.begin(
                gameName: "测试游戏", processManager: ProcessManager(), helperURL: directory.appendingPathComponent("missing helper"),
                authorize: { helper, stop in
                    await capture.record(helper: helper, stop: stop)
                    return "MIPLAY_OFFLINE_READY\n"
                }
            )
            XCTFail("A missing privileged helper must prevent authorization")
        } catch {}
        let authorizedHelper = await capture.helper
        XCTAssertNil(authorizedHelper)
    }

    func testGameLaunchNetworkWindowAuthorizationCompilesWithoutExecutingIt() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("authorization.applescript")
        let helper = directory.appendingPathComponent("helper's \"network\" tool")
        let script = try GameLaunchNetworkWindow.authorizationScript(
            gameName: "测试游戏", helperPath: helper.path, stopPath: directory.appendingPathComponent("window's stop").path
        )
        try script.write(to: source, atomically: true, encoding: .utf8)
        _ = try await ProcessManager().launchAndWait(
            executablePath: "/usr/bin/osacompile",
            arguments: ["-o", directory.appendingPathComponent("authorization.scpt").path, source.path], timeout: 10
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("authorization.scpt").path))
    }

    func testGameLaunchNetworkWindowAuthorizationUsesGameNameAndCustomPolicy() throws {
        let policy = GameLaunchNetworkWindow.Policy(maximumDurationSeconds: 45, firstFrameDelaySeconds: 1.5)
        let script = try GameLaunchNetworkWindow.authorizationScript(
            gameName: "自定义游戏", policy: policy, helperPath: "/tmp/network helper", stopPath: "/tmp/game/stop"
        )
        XCTAssertTrue(script.contains("自定义游戏"))
        XCTAssertTrue(script.contains("--duration 45"))
        XCTAssertTrue(script.contains("--first-frame-delay 1.5"))
        XCTAssertEqual(GameLaunchNetworkWindow.Policy.standard.maximumDurationSeconds, 30)
        XCTAssertEqual(GameLaunchNetworkWindow.Policy.standard.firstFrameDelaySeconds, 0)
        let immediateScript = try GameLaunchNetworkWindow.authorizationScript(
            gameName: "测试游戏", helperPath: "/tmp/network helper", stopPath: "/tmp/game/stop"
        )
        XCTAssertTrue(immediateScript.contains("--first-frame-delay 0.0"))

        XCTAssertNoThrow(try GameLaunchNetworkWindow.authorizationScript(
            gameName: "自定义游戏", policy: .init(maximumDurationSeconds: 1, firstFrameDelaySeconds: 120),
            helperPath: "/tmp/network helper", stopPath: "/tmp/game/stop"
        ), "The maximum duration must remain the fallback when the presentation delay is longer")
    }

    func testGameLaunchNetworkWindowRejectsInvalidPolicyBeforeAuthorization() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeOfflineWindowHelper(in: directory)
        let invalidPolicies: [GameLaunchNetworkWindow.Policy] = [
            .init(maximumDurationSeconds: 0),
            .init(maximumDurationSeconds: -1),
            .init(maximumDurationSeconds: 121),
            .init(firstFrameDelaySeconds: -1),
            .init(firstFrameDelaySeconds: 120.5),
            .init(firstFrameDelaySeconds: .infinity),
            .init(firstFrameDelaySeconds: .nan)
        ]
        for policy in invalidPolicies {
            let capture = OfflineWindowAuthorizationCapture()
            do {
                _ = try await GameLaunchNetworkWindow.begin(
                    gameName: "测试游戏", policy: policy,
                    processManager: ProcessManager(), helperURL: helper,
                    authorize: { selectedHelper, stop in
                        await capture.record(helper: selectedHelper, stop: stop)
                        return "MIPLAY_OFFLINE_READY\n"
                    }
                )
                XCTFail("An invalid policy must be rejected before authorization")
            } catch {}
            let authorizedHelper = await capture.helper
            XCTAssertNil(authorizedHelper)
            XCTAssertThrowsError(try GameLaunchNetworkWindow.authorizationScript(
                gameName: "测试游戏", policy: policy, helperPath: helper.path,
                stopPath: directory.appendingPathComponent("stop").path
            ))
        }
    }

    func testGameLaunchNetworkWindowsUseIndependentTemporaryPaths() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeOfflineWindowHelper(in: directory)
        var windows: [GameLaunchNetworkWindow.Window] = []
        defer {
            for window in windows {
                window.requestEnd()
                try? FileManager.default.removeItem(at: window.stopPath.deletingLastPathComponent())
            }
        }
        for name in ["测试游戏一", "测试游戏二"] {
            windows.append(try await GameLaunchNetworkWindow.begin(
                gameName: name, processManager: ProcessManager(), helperURL: helper,
                authorize: { _, _ in "MIPLAY_OFFLINE_READY\n" }
            ))
        }
        XCTAssertNotEqual(windows[0].stopPath, windows[1].stopPath)
        XCTAssertNotEqual(windows[0].firstFramePath, windows[1].firstFramePath)
        XCTAssertNotEqual(windows[0].stopPath.deletingLastPathComponent(), windows[1].stopPath.deletingLastPathComponent())
        windows[0].requestEnd()
        XCTAssertTrue(FileManager.default.fileExists(atPath: windows[0].stopPath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: windows[1].stopPath.path),
                       "Ending one launch must not stop another game's network window")
    }

    func testPasswordlessNetworkHelperArgumentsMatchHelperContract() {
        XCTAssertEqual(PasswordlessNetworkHelper.arguments(
            duration: 30, firstFrameDelay: 0,
            stopPath: "/tmp/stop", firstFramePath: "/tmp/frame"
        ), ["--duration", "30", "--first-frame-delay", "0.0",
            "--stop-path", "/tmp/stop", "--first-frame-path", "/tmp/frame"])
        XCTAssertEqual(PasswordlessNetworkHelper.arguments(
            duration: 30, firstFrameDelay: 0,
            stopPath: "/tmp/stop", firstFramePath: "/tmp/frame",
            blockedHosts: GameLaunchNetworkWindow.Policy.starRail.blockedHosts
        ), ["--duration", "30", "--first-frame-delay", "0.0",
            "--stop-path", "/tmp/stop", "--first-frame-path", "/tmp/frame",
            "--block-host", "globaldp-prod-cn01.bhsr.com",
            "--block-host", "globaldp-prod-os01.starrails.com"])
        XCTAssertFalse(PasswordlessNetworkHelper.Status.notInstalled.installed)
    }

    func testStarRailPolicyBlocksBothRegionsAndKeepsFirstFrameRestore() throws {
        let policy = GameLaunchNetworkWindow.Policy.starRail
        XCTAssertEqual(policy.maximumDurationSeconds, 30)
        XCTAssertEqual(policy.firstFrameDelaySeconds, 0)
        XCTAssertEqual(policy.blockedHosts, [
            "globaldp-prod-cn01.bhsr.com",
            "globaldp-prod-os01.starrails.com",
        ])
        let script = try GameLaunchNetworkWindow.authorizationScript(
            gameName: "崩铁", policy: policy,
            helperPath: "/tmp/helper", stopPath: "/tmp/stop"
        )
        XCTAssertTrue(script.contains("--block-host 'globaldp-prod-cn01.bhsr.com'"))
        XCTAssertTrue(script.contains("--block-host 'globaldp-prod-os01.starrails.com'"))
        XCTAssertTrue(script.contains("--first-frame-path '/tmp/first-frame'"))
    }
}
