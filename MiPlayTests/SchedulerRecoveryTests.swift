// Source: Implementation maintenance split -> task scheduling and restart recovery
import XCTest
import Darwin
@testable import MiPlay

private final class PatchCancellationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0
    func cancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        checks += 1
        return checks >= 4
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return checks }
}

@MainActor extension MiPlayCoreTests {
    func testContentCapabilitiesGateOperationsIndependentlyWithoutBlockingRecovery() {
        let noDownloads = GameContentCapabilities(sophonInstall: false, sophonUpdate: false, sophonPredownload: false)
        XCTAssertFalse(TaskScheduler.allowsContentTask(.gameInstall, context: [:], capabilities: noDownloads))
        XCTAssertFalse(TaskScheduler.allowsContentTask(.gameUpdate, context: [:], capabilities: noDownloads))
        XCTAssertFalse(TaskScheduler.allowsContentTask(.gamePredownload, context: [:], capabilities: noDownloads))
        XCTAssertTrue(TaskScheduler.allowsContentTask(.gameUpdate, context: ["recoveryOnly": "true"], capabilities: noDownloads))
        XCTAssertTrue(TaskScheduler.allowsContentTask(.gameLaunch, context: [:], capabilities: noDownloads))

        let onlyPredownload = GameContentCapabilities(sophonInstall: false, sophonUpdate: false, sophonPredownload: true)
        XCTAssertTrue(TaskScheduler.allowsContentTask(.gamePredownload, context: [:], capabilities: onlyPredownload))
        XCTAssertFalse(TaskScheduler.allowsContentTask(.gameUpdate, context: [:], capabilities: onlyPredownload))
        let onlyInstall = GameContentCapabilities(sophonInstall: true, sophonUpdate: false, sophonPredownload: false)
        XCTAssertTrue(TaskScheduler.allowsContentTask(.gameInstall, context: [:], capabilities: onlyInstall))
        XCTAssertFalse(TaskScheduler.allowsContentTask(.gamePredownload, context: [:], capabilities: onlyInstall))
    }

    func testNewFileZstdPatchRejectsBrokenFramesBeforePublishingOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("empty")
        let diff = directory.appendingPathComponent("diff")
        let output = directory.appendingPathComponent("new.bin")
        try Data().write(to: source)
        let target = Data(repeating: 0x41, count: 8192)
        // An HDIFF13 new-file literal stream with a checksummed Zstd frame,
        // independently decoded with hpatchz against a zero-length old file.
        let valid = try XCTUnwrap(Data(base64Encoded: "SERJRkYxMyZ6c3RkAMAAAAAAAAMAAADAABYgv38otS/9BFhNAAAQQUEBAPvfAyyx3Wzs"))
        var corrupt = valid
        corrupt[corrupt.count - 1] ^= 1
        var truncated = Data(valid.dropLast())
        truncated[25] -= 1 // Advertise the shorter frame so the outer HDiff slice still fits.

        let installer = SophonInstaller()
        for bytes in [corrupt, truncated, valid] {
            let entry = SophonPatchFile(path: "new.bin", size: UInt64(target.count), md5: SophonMetadataClient.md5(target),
                objectID: "fixture", objectSize: UInt64(bytes.count), offset: 0, length: UInt64(bytes.count),
                originalPath: nil, originalSize: 0, originalMD5: nil)
            try bytes.write(to: diff)
            let applied = try await installer.stagePatch(source: source, diff: diff, output: output, entry: entry)
            XCTAssertEqual(applied, bytes == valid)
            XCTAssertEqual(FileManager.default.fileExists(atPath: output.path), bytes == valid)
        }
        XCTAssertEqual(try Data(contentsOf: output), target)
    }

    func testPatchDecoderDistinguishesIOFailuresFromInvalidPatch() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        let patch = try XCTUnwrap(Data(base64Encoded: "SERJRkYxMyYAkACQAAIIAAIAAAAFAAAAhTwFBYo/L39BQkNERQ=="))
        let oldURL = directory.appendingPathComponent("old")
        let patchURL = directory.appendingPathComponent("patch")
        let badURL = directory.appendingPathComponent("invalid-patch")
        let outputURL = directory.appendingPathComponent("output")
        try old.write(to: oldURL)
        try patch.write(to: patchURL)
        try Data(repeating: 0, count: patch.count).write(to: badURL)
        XCTAssertTrue(FileManager.default.createFile(atPath: outputURL.path, contents: nil))

        let oldFD = Darwin.open(oldURL.path, O_RDONLY)
        let oldWriteOnlyFD = Darwin.open(oldURL.path, O_WRONLY)
        let patchFD = Darwin.open(patchURL.path, O_RDONLY)
        let patchWriteOnlyFD = Darwin.open(patchURL.path, O_WRONLY)
        let badFD = Darwin.open(badURL.path, O_RDONLY)
        let outputFD = Darwin.open(outputURL.path, O_RDWR)
        let outputReadOnlyFD = Darwin.open(outputURL.path, O_RDONLY)
        let descriptors = [oldFD, oldWriteOnlyFD, patchFD, patchWriteOnlyFD, badFD, outputFD, outputReadOnlyFD]
        defer { for descriptor in descriptors where descriptor >= 0 { Darwin.close(descriptor) } }
        XCTAssertTrue(descriptors.allSatisfy { $0 >= 0 })

        func assertIOError(old: Int32, diff: Int32, output: Int32,
                           file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try SophonHDiff.apply(oldFD: old, diffFD: diff, outputFD: output,
                offset: 0, length: UInt64(patch.count), oldSize: 2048, newSize: 2048),
                file: file, line: line) { error in
                    XCTAssertEqual((error as? POSIXError)?.code, .EBADF, file: file, line: line)
                }
        }
        // The descriptors all pass fstat, but the requested read or write is
        // rejected by the kernel. None should be treated as a bad patch.
        assertIOError(old: oldFD, diff: patchWriteOnlyFD, output: outputFD)
        assertIOError(old: oldWriteOnlyFD, diff: patchFD, output: outputFD)
        assertIOError(old: oldFD, diff: patchFD, output: outputReadOnlyFD)
        assertIOError(old: -1, diff: patchFD, output: outputFD)
        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: badFD, outputFD: outputFD,
            offset: 0, length: UInt64(patch.count), oldSize: UInt64(old.count), newSize: UInt64(old.count))) { error in
                XCTAssertTrue(error is SophonHDiff.Error, "Malformed patch must remain eligible for fallback")
            }
        XCTAssertEqual(try Data(contentsOf: oldURL), old)
        XCTAssertEqual(try Data(contentsOf: outputURL), Data())
    }

    func testPatchDecoderStopsWhenCancellationArrivesDuringRead() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        let patch = try XCTUnwrap(Data(base64Encoded: "SERJRkYxMyYAkACQAAIIAAIAAAAFAAAAhTwFBYo/L39BQkNERQ=="))
        let oldURL = directory.appendingPathComponent("old")
        let patchURL = directory.appendingPathComponent("patch")
        let outputURL = directory.appendingPathComponent("output")
        try old.write(to: oldURL)
        try patch.write(to: patchURL)
        XCTAssertTrue(FileManager.default.createFile(atPath: outputURL.path, contents: nil))
        let oldFD = Darwin.open(oldURL.path, O_RDONLY)
        let patchFD = Darwin.open(patchURL.path, O_RDONLY)
        let outputFD = Darwin.open(outputURL.path, O_RDWR)
        defer { Darwin.close(oldFD); Darwin.close(patchFD); Darwin.close(outputFD) }
        XCTAssertGreaterThanOrEqual(min(oldFD, patchFD, outputFD), 0)
        let counter = PatchCancellationCounter()
        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: patchFD, outputFD: outputFD,
            offset: 0, length: UInt64(patch.count), oldSize: UInt64(old.count), newSize: UInt64(old.count),
            isCancelled: { counter.cancelled() })) { error in
                XCTAssertTrue(error is CancellationError)
            }
        XCTAssertGreaterThanOrEqual(counter.count, 4, "Cancellation must be observed inside the decoder")
        XCTAssertEqual(try Data(contentsOf: oldURL), old)
    }

    func testProcessExitPromotesOnlyFreshAndStillMatchingUpdateEvidence() async throws {
        let cases = ["valid", "stale", "future", "gameID", "metadataGameID", "revision", "relocated", "resolvedPathChanged", "scopeDenied", "staleBookmark",
                     "metadataFailure", "conflicting", "sameVersion", "olderVersion", "invalidVersion",
                     "gameVersion", "pkgMismatch", "missingChannel", "configVersion", "configChannel", "configIdentity", "duplicateChannel"]
        for scenario in cases {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let type = GameType.genshinImpact
            let launched = Date(timeIntervalSinceNow: -120)
            let readAt = scenario == "stale" ? launched.addingTimeInterval(-10) :
                (scenario == "future" ? Date(timeIntervalSinceNow: 120) : Date(timeIntervalSinceNow: -10))
            let identity = "{\"hk4e_cn\":{}}"
            let diskIdentity = scenario == "configIdentity" ? "{\"hk4e_global\":{}}" : identity
            let diskVersion = scenario == "configVersion" ? "1.0.1" : "1.0.0"
            let diskChannel = scenario == "configChannel" ? "14" : "1"
            let duplicate = scenario == "duplicateChannel" ? "channel=1\n" : ""
            let config = "[General]\ngame_version=\(diskVersion)\nchannel=\(diskChannel)\n\(duplicate)sub_channel=1\ncps=mihoyo\nuapc=\(diskIdentity)\n"
            try config.write(to: directory.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
            let resolved = scenario == "resolvedPathChanged" ? directory.appendingPathComponent("other", isDirectory: true) : directory
            if scenario == "resolvedPathChanged" {
                try FileManager.default.createDirectory(at: resolved, withIntermediateDirectories: true)
                try config.write(to: resolved.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
            }
            let location = GameLocation(gameID: type.rawValue, bookmarkData: Data([1]), lastKnownPath: directory.path,
                                        scope: .readWrite, resolutionState: .resolvable,
                                        lastResolvedAt: scenario == "relocated" ? readAt.addingTimeInterval(1) : nil,
                                        bookmarkVersion: 1)
            let evidence = VersionChecker.LocalEvidence(
                gameVersion: "1.0.0", channel: scenario == "missingChannel" ? nil : "1", subChannel: "1", cps: "mihoyo", sdkVersion: nil,
                configFields: [.init(section: "General", key: "uapc", value: identity)],
                pkgVersionValidationErrors: scenario == "pkgMismatch" ? ["mismatch"] : [],
                gameID: scenario == "gameID" ? "other-game" : type.rawValue,
                locationRevision: scenario == "revision" ? 2 : 1, readAt: readAt
            )
            let latest = scenario == "sameVersion" ? "1.0.0" :
                (scenario == "olderVersion" ? "0.9.0" : (scenario == "invalidVersion" ? "test-release" : "1.1.0"))
            let metadata = GameMetadata(gameID: scenario == "metadataGameID" ? "other-game" : type.rawValue, latestVersion: latest, outcome: .updateAvailable,
                                        localEvidence: evidence, conflictDetails: scenario == "conflicting" ? ["conflict"] : [])
            let game = Game(id: type.rawValue, type: type, location: location, state: .installed,
                            version: scenario == "gameVersion" ? "1.0.1" : "1.0.0", lastMetadata: metadata,
                            metadataFailure: scenario == "metadataFailure" ? "untrusted" : nil,
                            lastLaunchDate: nil, solutionApplications: [])
            let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
            try await store.writeAppData(AppData(games: [game]))
            let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: resolved, isStale: scenario == "staleBookmark") },
                refresh: { _, _ in Data([2]) },
                startAccessing: { _ in scenario != "scopeDenied" }, stopAccessing: { _ in }
            ))
            let registry = GameRegistry(persistenceStore: store, fileSystemRepository: repository,
                                        stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(),
                                        logWriter: LogWriter(fileSystemRepository: repository))
            await registry.initialize()
            try await registry.transitionGame(id: type.rawValue, to: .launching)
            try await registry.recordLaunchConfirmed(id: type.rawValue, date: launched)
            let processID = UUID()
            try await registry.commitProcessExit(gameID: type.rawValue, processID: processID, statusCode: 0, terminatedBySignal: false)
            let expected: GameBusinessState = scenario == "valid" ? .updateAvailable : .installed
            let first = await registry.getGame(by: type)
            XCTAssertEqual(first?.state, expected, "\(scenario)")
            let persisted = try await store.readAppData()
            XCTAssertEqual(persisted.games.first?.state, expected, "\(scenario)")
            try await registry.commitProcessExit(gameID: type.rawValue, processID: processID, statusCode: 0, terminatedBySignal: false)
            let repeated = await registry.getGame(by: type)
            XCTAssertEqual(repeated?.state, expected, "重复退出必须保持结果：\(scenario)")
        }
    }

    func testPredownloadUsesGameFileLocksAndCanRunInBackground() async throws {
        let fixture = try await makeScheduler()
        let gameID = GameType.genshinImpact.rawValue
        let task = ScheduledTask(type: .gamePredownload, gameId: gameID, context: ["predownloadVersion": "9.9.0"])
        let keys = await fixture.scheduler.resourceKeys(for: task)
        for type in [ScheduledTaskType.gameInstall, .gameUpdate, .gamePredownload, .integrityVerification, .versionCheck] {
            let competing = ScheduledTask(type: type, gameId: gameID)
            let competingKeys = await fixture.scheduler.resourceKeys(for: competing)
            XCTAssertFalse(keys.isDisjoint(with: competingKeys), "\(type) must not race a predownload")
        }
        let launch = ScheduledTask(type: .gameLaunch, gameId: gameID)
        let launchKeys = await fixture.scheduler.resourceKeys(for: launch)
        XCTAssertTrue(keys.isDisjoint(with: launchKeys), "启动和预下载应可并行")
        let other = ScheduledTask(type: .gameUpdate, gameId: GameType.honkaiStarRail.rawValue)
        let otherKeys = await fixture.scheduler.resourceKeys(for: other)
        XCTAssertTrue(keys.isDisjoint(with: otherKeys))
        XCTAssertTrue(ScheduledTaskType.gamePredownload.isBackground)
        XCTAssertEqual(task.cancellationPolicy, .cleanupAfterSideEffect)
    }

    func testGameLaunchAndPredownloadCanStartInEitherOrder() async throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let type = GameType.genshinImpact
        let relative = type.definition.mainlandExecutableName
        let executable = directory.appendingPathComponent(relative)
        let executableBytes = Data("while :; do /bin/sleep 0.1; done\n".utf8)
        try executableBytes.write(to: executable)
        let config = directory.appendingPathComponent("config.ini")
        let configBytes = Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
        try configBytes.write(to: config)
        let token = Data([1])
        let location = GameLocation(gameID: type.rawValue, bookmarkData: token, lastKnownPath: directory.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, state: .installed,
                        version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                         refresh: { _, _ in token }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let digest = try await GameFileSystemRepository().calculateSHA256(of: executable.path)
        let fixture = try await makeScheduler(games: [game],
            integrityManifests: [type: .init(gameID: game.id, version: game.version, files: [relative: digest])],
            bookmarkResolver: resolver, sophonSession: session)
        let support = await fixture.registry.fileSystemRepository.appSupportDirectory()
        let pair = try makeFixedWineRuntimePair(appSupport: support)
        try await fixture.persistence.updateAppData { data in
            data.managedWineRuntime = pair.runtime
            data.sharedWinePrefix = pair.prefix
        }
        await fixture.wineManager.initialize()

        do {
            for launchWhileDownloading in [true, false] {
                let gate = DispatchGroup()
                gate.enter()
                defer { gate.leave() }
                let requested = expectation(description: "Predownload requested metadata")
                MockURLProtocol.configure { _ in
                    requested.fulfill()
                    return .init(data: Data(), deliveryGate: gate)
                }
                let download = try await fixture.scheduler.enqueue(type: .gamePredownload, gameId: game.id, context: [
                    "predownloadVersion": "2.0.0", "predownloadLocationBookmark": token.base64EncodedString(),
                    "predownloadLocationPath": directory.path
                ])
                await fulfillment(of: [requested], timeout: 5)

                if launchWhileDownloading {
                    let launch = try await fixture.scheduler.enqueue(type: .gameLaunch, gameId: game.id)
                    let launched = try await waitForTask(launch, scheduler: fixture.scheduler, timeout: 8)
                    guard launched.outcome == "runningConfirmed" else {
                        try await fixture.scheduler.cancel(taskId: download)
                        return XCTFail(launched.error ?? "The game did not launch while downloading")
                    }
                }
                let playing = await fixture.registry.getGame(by: game.id)
                let downloading = try await fixture.scheduler.taskSnapshot(id: download)
                XCTAssertEqual(playing?.state, .running)
                XCTAssertEqual(downloading.state, .running)
                XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: directory, access: .install))
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(SophonInstaller.transactionDirectoryName).path))
                XCTAssertEqual(try Data(contentsOf: executable), executableBytes)
                XCTAssertEqual(try Data(contentsOf: config), configBytes)

                try await fixture.scheduler.cancel(taskId: download)
                let cancelled = try await waitForTask(download, scheduler: fixture.scheduler)
                XCTAssertEqual(cancelled.state, .cancelled)
                let stillPlaying = await fixture.registry.getGame(by: game.id)
                XCTAssertEqual(stillPlaying?.state, .running)
            }
        } catch {
            await fixture.launchOrchestrator.cancelLaunch(gameID: game.id)
            throw error
        }
        await fixture.launchOrchestrator.cancelLaunch(gameID: game.id)
    }

    func testFirstInstallAllowsOtherGamesToEnterLaunchPreflight() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let games = GameType.allCases.map { type in
            Game(id: type.rawValue, type: type, location: nil,
                 state: type == .honkaiStarRail ? .notInstalled : .installed,
                 version: nil, lastLaunchDate: nil, solutionApplications: [])
        }
        let gate = DispatchGroup()
        gate.enter()
        defer { gate.leave() }
        let requestStarted = expectation(description: "The initial install is waiting for its manifest")
        MockURLProtocol.configure { _ in
            requestStarted.fulfill()
            return .init(data: Data(), deliveryGate: gate)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let fixture = try await makeScheduler(games: games, bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) }, refresh: { _, _ in Data([1]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ), sophonSession: URLSession(configuration: configuration))
        let install = try await fixture.scheduler.enqueue(type: .gameInstall, gameId: GameType.honkaiStarRail.rawValue,
                                                           context: ["installBookmark": Data([1]).base64EncodedString()])
        await fulfillment(of: [requestStarted], timeout: 5)
        XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: directory, access: .play))
        let sameGame = ScheduledTask(type: .gameLaunch, gameId: GameType.honkaiStarRail.rawValue)
        let canLaunchPartialInstall = await fixture.scheduler.resourcesAvailable(for: sameGame)
        XCTAssertFalse(canLaunchPartialInstall)
        for type in [GameType.genshinImpact, .zenlessZoneZero] {
            let launch = try await fixture.scheduler.enqueue(type: .gameLaunch, gameId: type.rawValue)
            let result = try await waitForTask(launch, scheduler: fixture.scheduler)
            // Missing fixture game files stop preflight before Wine starts.
            XCTAssertNotNil(result.startedAt)
            XCTAssertEqual(result.state, .failed)
        }
        let stillDownloading = try await fixture.scheduler.taskSnapshot(id: install)
        XCTAssertEqual(stillDownloading.state, .running)
        try await fixture.scheduler.cancel(taskId: install)
        let paused = try await waitForTask(install, scheduler: fixture.scheduler)
        XCTAssertEqual(paused.state, .cancelled)
    }

    func testGlobalInstallPersistsRegionAndRequestsInternationalBranch() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let type = GameType.genshinImpact
        let game = Game(id: type.rawValue, type: type, location: nil, state: .notInstalled,
                        version: nil, lastLaunchDate: nil, solutionApplications: [])
        let bookmark = Data([1])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let requested = expectation(description: "International launcher branch requested")
        MockURLProtocol.configure { request in
            let url = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            XCTAssertEqual(url?.host, "sg-hyp-api.hoyoverse.com")
            XCTAssertEqual(url?.queryItems?.first(where: { $0.name == "launcher_id" })?.value, "VYTpXlbWo8")
            XCTAssertEqual(url?.queryItems?.first(where: { $0.name == "game_ids[]" })?.value, "gopR6Cufr3")
            requested.fulfill()
            return .init(data: Data(), statusCode: 503)
        }
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver, sophonSession: session)
        let key = ScheduledTask.sophonRegionContextKey
        let id = try await fixture.scheduler.enqueue(type: .gameInstall, gameId: game.id,
            context: ["installBookmark": bookmark.base64EncodedString(), key: GameClientRegion.global.rawValue])
        await fulfillment(of: [requested], timeout: 5)
        let task = try await waitForTask(id, scheduler: fixture.scheduler)
        let persisted = try await fixture.persistence.readAppData()
        XCTAssertEqual(task.state, .failed)
        XCTAssertEqual(task.context[key], GameClientRegion.global.rawValue)
        XCTAssertEqual(persisted.taskHistory.first { $0.id == id.id }?.context[key], GameClientRegion.global.rawValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("GenshinImpact.exe").path))
    }

    func testPredownloadStopsWhenAuthorizedDirectoryNoLongerMatchesItsRegion() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let type = GameType.genshinImpact
        try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\ngame_biz=hk4e_cn\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        try Data([1]).write(to: directory.appendingPathComponent("YuanShen.exe"))
        let bookmark = Data([1])
        let location = GameLocation(gameID: type.rawValue, bookmarkData: bookmark, lastKnownPath: directory.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, clientRegion: .global,
                        state: .installed, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        MockURLProtocol.configure { _ in
            XCTFail("A pre-download must not fetch metadata after a region mismatch")
            return .init(data: Data(), statusCode: 503)
        }
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver, sophonSession: session)
        let id = try await fixture.scheduler.enqueue(type: .gamePredownload, gameId: game.id,
            context: ["predownloadVersion": "2.0.0", "predownloadLocationBookmark": bookmark.base64EncodedString(),
                      ScheduledTask.sophonRegionContextKey: GameClientRegion.global.rawValue])
        let task = try await waitForTask(id, scheduler: fixture.scheduler)
        let current = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(task.state, .failed)
        XCTAssertNotNil(task.error)
        XCTAssertEqual(current?.state, .installed)
        XCTAssertEqual(current?.version, "1.0.0")
    }

    func testAlternateClientInstallRejectsANestedTargetBeforeMakingRequests() async throws {
        let activeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: activeDirectory) }
        let target = activeDirectory.appendingPathComponent("Bilibili", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let type = GameType.genshinImpact
        let activeBookmark = Data([1])
        let targetBookmark = Data([2])
        let location = GameLocation(gameID: type.rawValue, bookmarkData: activeBookmark, lastKnownPath: activeDirectory.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, clientRegion: .cn,
                        state: .installed, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { bookmark in
            .init(url: bookmark == activeBookmark ? activeDirectory : target, isStale: false)
        }, refresh: { _, _ in activeBookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        MockURLProtocol.configure { _ in
            XCTFail("The alternate target must be rejected before downloading")
            return .init(data: Data(), statusCode: 503)
        }
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver, sophonSession: session)
        let id = try await fixture.scheduler.enqueue(type: .gameInstall, gameId: game.id,
            context: ["installBookmark": targetBookmark.base64EncodedString(), "installPath": target.path,
                      ScheduledTask.sophonRegionContextKey: GameClientRegion.channel.rawValue])
        let task = try await waitForTask(id, scheduler: fixture.scheduler)
        let current = await fixture.registry.getGame(by: game.id)
        let expected = TaskScheduler.SchedulerError.invalidRequest(L10n.text("请选择与现有客户端分开的空目录"))
        XCTAssertEqual(task.state, .failed)
        XCTAssertEqual(task.error, expected.localizedDescription)
        XCTAssertEqual(current?.clientRegion, .cn)
        XCTAssertEqual(current?.location, location)
        XCTAssertNil(current?.savedClientLocations[.channel])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    func testClientConversionRequiresExplicitLegacyConfirmationForTheSameDirectory() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let type = GameType.honkaiStarRail
        let bookmark = Data([1])
        let config = directory.appendingPathComponent("config.ini")
        try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8).write(to: config)
        try Data([1]).write(to: directory.appendingPathComponent("StarRail.exe"))
        let location = GameLocation(gameID: type.rawValue, bookmarkData: bookmark, lastKnownPath: directory.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, clientRegion: .unknown,
                        state: .installed, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver)
        let registeredGame = await fixture.registry.getGame(by: game.id)
        let selected = try XCTUnwrap(registeredGame)
        XCTAssertEqual(selected.clientRegion, .unknown)
        XCTAssertTrue(GameClientRegion.inspect(type, at: directory).allowsMainlandConfirmation)

        do {
            _ = try await fixture.scheduler.enqueueClientConversion(game: selected, to: .channel)
            XCTFail("The client cannot be assumed to be mainland")
        } catch TaskScheduler.SchedulerError.invalidRequest {}
        do {
            _ = try await fixture.scheduler.enqueueReceipt(type: .gameUpdate, gameId: game.id, context: [
                ScheduledTask.clientConversionSourceKey: GameClientRegion.cn.rawValue,
                ScheduledTask.clientConversionTargetKey: GameClientRegion.channel.rawValue,
                "updateLocationBookmark": bookmark.base64EncodedString(),
                "confirmedMainland": "true", "confirmedLocationBookmark": Data([2]).base64EncodedString()
            ])
            XCTFail("Confirmation must use the exact same bookmark as the transfer")
        } catch TaskScheduler.SchedulerError.invalidRequest {}

        try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=hoyoverse_PC\ngame_biz=hkrpg_global\n".utf8)
            .write(to: config)
        do {
            _ = try await fixture.scheduler.enqueueClientConversion(game: selected, to: .channel, confirmedMainland: true)
            XCTFail("The confirmation cannot override known international identity")
        } catch TaskScheduler.SchedulerError.invalidRequest {}
        let tasks = await fixture.scheduler.allTaskSnapshots()
        XCTAssertFalse(tasks.contains(where: \.isClientConversion))
    }

    func testResumedClientConversionCompletesOfflineAfterStateAndReceiptWereCommitted() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let type = GameType.genshinImpact
        let bookmark = Data([1])
        let version = "1.0.0"
        try Data("[General]\ngame_version=\(version)\nchannel=1\nsub_channel=1\ncps=hoyoverse\ngame_biz=hk4e_global\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        try Data([1]).write(to: directory.appendingPathComponent("GenshinImpact.exe"))
        let location = GameLocation(gameID: type.rawValue, bookmarkData: bookmark, lastKnownPath: directory.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: type.rawValue, type: type, location: location, clientRegion: .global,
                        state: .installed, version: version, lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        MockURLProtocol.configure { _ in
            XCTFail("A completed conversion must finish without another download")
            return .init(data: Data(), statusCode: 503)
        }
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver, sophonSession: session)
        let id = try await fixture.scheduler.enqueue(type: .gameUpdate, gameId: game.id, context: [
            ScheduledTask.clientConversionSourceKey: GameClientRegion.cn.rawValue,
            ScheduledTask.clientConversionTargetKey: GameClientRegion.global.rawValue,
            "updateLocationBookmark": bookmark.base64EncodedString()
        ])
        let task = try await waitForTask(id, scheduler: fixture.scheduler)
        let current = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(task.state, .completed, task.error ?? "")
        XCTAssertEqual(task.outcome, "clientConverted")
        XCTAssertEqual(current?.clientRegion, .global)
        XCTAssertEqual(current?.state, .installed)
        XCTAssertEqual(current?.location, location)
    }

    func testInstallationLeaseUsesThePhysicalDirectoryAcrossGameIDsAndPaths() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let game = base.appendingPathComponent("game", isDirectory: true)
        let other = base.appendingPathComponent("other", isDirectory: true)
        let alias = base.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: game)
        do {
            let playing = try XCTUnwrap(GameInstallationLease.acquireIfAvailable(at: alias, access: .play))
            try withExtendedLifetime(playing) {
                XCTAssertTrue(playing.matches(game))
                XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: game, access: .install))
                XCTAssertNotNil(try GameInstallationLease.acquireIfAvailable(at: game, access: .play))
                XCTAssertNotNil(try GameInstallationLease.acquireIfAvailable(at: other, access: .install))
                // The independent cache lease is compatible with play.
                let download = try SophonDirectoryLock.acquire(at: game)
                download.release()
            }
        }
        let installing = try XCTUnwrap(GameInstallationLease.acquireIfAvailable(at: game, access: .install))
        try withExtendedLifetime(installing) {
            XCTAssertNil(try GameInstallationLease.acquireIfAvailable(at: alias, access: .play))
        }
    }

    func testUpdateCachesAlongsideLaunchAndWaitsForExclusiveInstallation() async throws {
        let id = GameType.genshinImpact.rawValue
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = GameLocation(gameID: id, bookmarkData: Data([1]), lastKnownPath: directory.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: id, type: .genshinImpact, location: location, state: .updateAvailable, version: "1.0.0",
                        lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game])
        await fixture.scheduler.initialize()
        let update = ScheduledTask(type: .gameUpdate, gameId: id)
        let launch = ScheduledTask(type: .gameLaunch, gameId: id)
        let support = await fixture.registry.fileSystemRepository.appSupportDirectory()
        await fixture.scheduler.registerRunningDownloadForTest(update)
        let playable = await fixture.scheduler.resourcesAvailable(for: launch)
        XCTAssertTrue(playable)
        XCTAssertTrue(ScheduledTaskType.gameUpdate.isBackground)

        // The other handle represents a live Wine session in another process.
        var playing: WineGameEnvironmentStorage.GameLease? = try .acquireIfAvailable(gameID: id, support: support)
        XCTAssertNotNil(playing)
        let waiting = Task {
            try await fixture.scheduler.acquireUpdateInstallationAccess(taskID: update.id, gameID: id,
                                                                         location: location, directory: directory, didDownload: true)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while try await fixture.scheduler.taskSnapshot(id: update.id).phaseDescription != ScheduledTask.sophonWaitingForGameExitPhaseDescription {
            guard ContinuousClock.now < deadline else { waiting.cancel(); return XCTFail("Update never waited for the game") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waitingGame = await fixture.registry.getGame(by: id)
        XCTAssertEqual(waitingGame?.state, .updateAvailable)
        let canPause = try await fixture.scheduler.taskSnapshot(id: update.id).cancellationPolicy
        XCTAssertNotEqual(canPause, .notCancellable)
        waiting.cancel()
        do { _ = try await waiting.value; XCTFail("Pausing must interrupt the wait") }
        catch is CancellationError {}
        playing = nil

        let installing = try await fixture.scheduler.acquireUpdateInstallationAccess(taskID: update.id, gameID: id,
                                                                                      location: location, directory: directory, didDownload: true)
        let canLaunchDuringInstall = await fixture.scheduler.resourcesAvailable(for: launch)
        XCTAssertFalse(canLaunchDuringInstall)
        withExtendedLifetime(installing) {
            XCTAssertNil(try? WineGameEnvironmentStorage.GameLease.acquireIfAvailable(gameID: id, support: support))
        }
        await fixture.scheduler.unlockResources(for: update)
        let playableAfterInstall = await fixture.scheduler.resourcesAvailable(for: launch)
        XCTAssertTrue(playableAfterInstall)
    }

    func testQueuedBackgroundTasksRecheckLocksBeforeStarting() async throws {
        let fixture = try await makeScheduler()
        let (started, waiting) = await fixture.scheduler.probeConflictingBackgroundTasks()
        XCTAssertEqual(started, 1)
        XCTAssertEqual(waiting, 1)
    }

    func testWaitingForegroundKeepsPriorityOverConflictingBackground() async throws {
        let fixture = try await makeScheduler()
        let (conflictingStarted, unrelatedStarted, foregroundStillWaiting) = await fixture.scheduler.probeForegroundPriority()
        XCTAssertFalse(conflictingStarted)
        XCTAssertTrue(unrelatedStarted)
        XCTAssertTrue(foregroundStillWaiting)
    }

    func testSlowLaunchAllowsAnotherGameButDoesNotOvertakeMaintenance() async throws {
        let fixture = try await makeScheduler()
        let result = await fixture.scheduler.probeConcurrentLaunches()
        XCTAssertTrue(result.otherGameStarted)
        XCTAssertTrue(result.sameGameWaited)
        XCTAssertTrue(result.maintenanceWaited)
        XCTAssertTrue(result.laterGameWaited)
    }

    func testPredownloadProjectsGroupChangesWithMatchingByteCounts() async throws {
        let fixture = try await makeScheduler()
        await fixture.scheduler.initialize()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        let gameID = GameType.zenlessZoneZero.rawValue
        var task = ScheduledTask(type: .gamePredownload, gameId: gameID)
        task.state = .running
        await fixture.scheduler.prepareProgressProbe(task, id: task.id)
        var events = await fixture.scheduler.makeEventStream().makeAsyncIterator()
        let group1 = L10n.text("正在预下载差分资源（阶段进度，%@/%@ 组）", "1", "2")
        let group2 = L10n.text("正在预下载差分资源（阶段进度，%@/%@ 组）", "2", "2")
        let boundary = TaskDownloadProgress(bytesReceived: 400, totalBytes: 1000, speed: 0)
        let downloading = TaskDownloadProgress(bytesReceived: 600, totalBytes: 1000, speed: 0, isTransferring: true)
        let steps: [(phase: String, bytes: TaskDownloadProgress?)] = [
            ("正在获取预下载清单", nil), (group1, boundary), (group2, boundary), (group2, downloading)
        ]
        // Let the producer advance several revisions before the library sees the first group.
        for step in steps {
            try await fixture.scheduler.phase(task.id, step.phase,
                                              progress: step.bytes.map { Double($0.bytesReceived) / Double($0.totalBytes) },
                                              downloadProgress: step.bytes)
        }
        try await fixture.scheduler.cancel(taskId: task.id)
        for expected in steps + [("正在暂停…", nil)] {
            let next = await events.next()
            let snapshot = try XCTUnwrap(next?.snapshot)
            await model.projectGameDownload(snapshot)
            let projectedTask = try XCTUnwrap(model.gameDownloadTasks[gameID])
            let progress = try XCTUnwrap(model.gameDownloadProgress[gameID])
            XCTAssertEqual(projectedTask.phaseDescription, expected.phase)
            XCTAssertEqual(progress.phase, L10n.text(expected.phase))
            XCTAssertEqual(progress.download, expected.bytes)
            XCTAssertEqual(GameDownloadMeterPresentation(task: projectedTask, tick: progress).fraction,
                           expected.bytes.map { Double($0.bytesReceived) / Double($0.totalBytes) })
        }
    }

    func testPredownloadProgressThrottlesPersistenceButEmitsEveryTick() async throws {
        let fixture = try await makeScheduler()
        await fixture.scheduler.initialize()
        let id = ScheduledTaskID()
        var task = ScheduledTask(id: id, type: .gamePredownload, gameId: "fixture")
        task.state = .running
        await fixture.scheduler.prepareProgressProbe(task, id: id)
        let stream = await fixture.scheduler.makeEventStream()
        var iterator = stream.makeAsyncIterator()

        try await fixture.scheduler.phase(id, "正在预下载", progress: 0)
        try await fixture.scheduler.phase(id, "正在预下载", progress: 0)
        try await fixture.scheduler.phase(id, "正在预下载", progress: 0.4)
        let persistedBeforeInterval = try await fixture.persistence.readAppData().taskHistory.first { $0.id == id.id }
        XCTAssertEqual(persistedBeforeInterval?.progress, 0)
        let snapshot = try await fixture.scheduler.taskSnapshot(id: id)
        XCTAssertEqual(snapshot.progress, 0.4)
        let firstValue = await iterator.next()
        let secondValue = await iterator.next()
        let thirdValue = await iterator.next()
        let first = try XCTUnwrap(firstValue)
        let second = try XCTUnwrap(secondValue)
        let third = try XCTUnwrap(thirdValue)
        XCTAssertEqual(first.persistence, .committed)
        XCTAssertEqual(second.persistence, .memoryOnly)
        XCTAssertEqual(third.persistence, .memoryOnly)
        XCTAssertEqual([first.snapshot.progress, second.snapshot.progress, third.snapshot.progress], [0, 0, 0.4])
        XCTAssertTrue(first.sequence < second.sequence && second.sequence < third.sequence)

        await fixture.scheduler.expireProgressProbe(id)
        try await fixture.scheduler.phase(id, "正在预下载", progress: 0.5)
        let afterInterval = try await fixture.persistence.readAppData().taskHistory.first { $0.id == id.id }
        XCTAssertEqual(afterInterval?.progress, 0.5)
        try await fixture.scheduler.phase(id, "正在预下载", progress: 1)
        var ticks = await fixture.scheduler.makeProgressStream().makeAsyncIterator()
        let transfer = TaskDownloadProgress(bytesReceived: 1000, totalBytes: 1000, speed: 250)
        try await fixture.scheduler.phase(id, "正在预下载", progress: 1, downloadProgress: transfer)
        let downloaded = await ticks.next()
        XCTAssertEqual(downloaded?.download, transfer)
        let boundary = try await fixture.persistence.readAppData().taskHistory.first { $0.id == id.id }
        XCTAssertEqual(boundary?.progress, 1)
        try await fixture.scheduler.phase(id, "正在校验", progress: nil)
        let verifying = await ticks.next()
        XCTAssertNil(verifying?.download)
        let afterPhaseChange = try await fixture.persistence.readAppData().taskHistory.first { $0.id == id.id }
        XCTAssertEqual(afterPhaseChange?.phase, "正在校验")
        XCTAssertNil(afterPhaseChange?.progress)
        try await fixture.scheduler.finish(id, state: .cancelled, outcome: "downloadInterrupted", error: nil,
                                           recovery: "可继续下载", phase: "预下载已取消")
        let cancelled = try await fixture.persistence.readAppData().taskHistory.first { $0.id == id.id }
        XCTAssertEqual(cancelled?.status, ScheduledTaskState.cancelled.rawValue)
        XCTAssertEqual(cancelled?.phase, "预下载已取消")
    }

    func testPredownloadOfUninstalledGameFailsWithoutChangingItsState() async throws {
        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: nil,
                        state: .notInstalled, version: nil, lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game])
        let taskID = try await fixture.scheduler.enqueue(type: .gamePredownload, gameId: game.id,
                                                          context: ["predownloadVersion": "9.9.0"])
        let task = try await waitForTask(taskID, scheduler: fixture.scheduler)
        XCTAssertEqual(task.state, .failed)
        let after = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(after?.state, .notInstalled)
        XCTAssertNil(after?.version)
    }

    func testPredownloadRejectsMissingOrChangedDirectoryAuthorization() async throws {
        let gameID = GameType.genshinImpact.rawValue
        let location = GameLocation(gameID: gameID, bookmarkData: Data([1, 2]), lastKnownPath: "/unused",
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: gameID, type: .genshinImpact, location: location,
                        state: .installed, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        for raw in [nil, "", "not base64", Data([3, 4]).base64EncodedString()] as [String?] {
            let fixture = try await makeScheduler(games: [game])
            var context = ["predownloadVersion": "2.0.0"]
            if let raw { context["predownloadLocationBookmark"] = raw }
            let taskID = try await fixture.scheduler.enqueue(type: .gamePredownload, gameId: gameID, context: context)
            let task = try await waitForTask(taskID, scheduler: fixture.scheduler)
            XCTAssertEqual(task.state, .failed)
            let invalidRequest = TaskScheduler.SchedulerError.invalidRequest(L10n.text("预下载目录授权已变化，请重新选择预下载"))
            XCTAssertEqual(task.error, invalidRequest.localizedDescription)
            let after = await fixture.registry.getGame(by: gameID)
            XCTAssertEqual(after?.state, .installed)
            XCTAssertEqual(after?.version, "1.0.0")
        }
    }

    func testInterruptedPredownloadRestoresRetryableTaskWithoutChangingVersion() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: nil,
                        state: .installed, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let record = PersistedTaskRecord(id: "interrupted-predownload", type: ScheduledTaskType.gamePredownload.rawValue,
                                         gameID: game.id, status: ScheduledTaskState.running.rawValue,
                                         phase: "预下载中", progress: 0.4, outcome: nil, error: nil, recovery: nil,
                                         createdAt: Date(), context: ["predownloadVersion": "2.0.0",
                                                                       "predownloadLocationBookmark": Data([1, 2]).base64EncodedString()])
        let store = PersistenceStore(baseURL: base)
        try await store.writeAppData(AppData(games: [game], taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)
        await fixture.scheduler.initialize()
        let restored = try await fixture.scheduler.taskSnapshot(id: ScheduledTaskID(record.id))
        XCTAssertEqual(restored.state, .failed)
        XCTAssertEqual(restored.context["predownloadVersion"], "2.0.0")
        XCTAssertEqual(restored.context["predownloadLocationBookmark"], Data([1, 2]).base64EncodedString())
        XCTAssertEqual(restored.phaseDescription, "预下载中断，可继续下载")
        let after = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(after?.version, "1.0.0")
    }

    func testTaskSchedulerRunsVersionCheckProjectsProgressAndPersistsOutcome() async throws {
        let gameDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: gameDirectory) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: gameDirectory.appendingPathComponent("config.ini"))
        let fileSystem = GameFileSystemRepository()
        let payload = Data("versioned scheduler evidence".utf8)
        let evidenceURL = gameDirectory.appendingPathComponent("data/file.bin")
        try FileManager.default.createDirectory(at: evidenceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: evidenceURL)
        let md5 = await fileSystem.calculateMD5(of: payload)
        let sha256 = await fileSystem.calculateSHA256(of: payload)
        try Data("{\"remoteName\":\"data/file.bin\",\"fileSize\":\(payload.count),\"md5\":\"\(md5)\"}\n".utf8)
            .write(to: gameDirectory.appendingPathComponent("pkg_version"))
        let location = try fileSystem.makeGameLocation(
            gameID: GameType.genshinImpact.rawValue,
            for: gameDirectory
        )
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: location,
            state: .installed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        let fixture = try await makeScheduler(
            games: [game],
            latestVersions: [.genshinImpact: "1.3.0"],
            integrityManifests: [.genshinImpact: .init(
                gameID: GameType.genshinImpact.rawValue,
                version: "1.2.3",
                channel: "1",
                subChannel: "0",
                files: ["data/file.bin": sha256],
                fileSizes: ["data/file.bin": Int64(payload.count)]
            )]
        )

        let progressStream = await fixture.scheduler.makeProgressStream()
        let progressCollector = Task { () -> [TaskProgress] in
            var values: [TaskProgress] = []
            for await progress in progressStream {
                values.append(progress)
                if values.count >= 3 { return values }
            }
            return values
        }
        let taskID = try await fixture.scheduler.enqueue(
            type: .versionCheck,
            gameId: game.id
        )
        let result = try await waitForTask(taskID, scheduler: fixture.scheduler)
        let progress = await progressCollector.value

        XCTAssertEqual(result.state, .failed)
        XCTAssertEqual(result.outcome, "versionEvidenceConflict")
        XCTAssertNil(result.progress)
        XCTAssertTrue(progress.contains(where: { $0.phase == L10n.text("正在检测版本") }))
        let projectedGame = await fixture.registry.getGame(by: game.id)
        let persistedData = try await fixture.persistence.readAppData()
        XCTAssertNil(projectedGame?.version)
        XCTAssertEqual(projectedGame?.state, .installed)
        XCTAssertTrue(persistedData.taskHistory.contains(where: {
            $0.id == taskID.id && $0.status == ScheduledTaskState.failed.rawValue
        }))
    }

    func testTaskSchedulerRecordsFailureForMissingGameAndRecoveryHint() async throws {
        let fixture = try await makeScheduler()
        let taskID = try await fixture.scheduler.enqueue(
            type: .integrityVerification,
            gameId: "missing-game"
        )
        let result = try await waitForTask(taskID, scheduler: fixture.scheduler)

        XCTAssertEqual(result.state, .failed)
        XCTAssertNil(result.outcome)
        XCTAssertFalse(result.error?.isEmpty ?? true)
        XCTAssertFalse(result.recovery?.isEmpty ?? true)
    }

    func testTaskSchedulerRepairsInterruptedPersistedTask() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let interruptedID = "interrupted-1"
        let record = PersistedTaskRecord(
            id: interruptedID,
            type: ScheduledTaskType.gameLaunch.rawValue,
            gameID: GameType.genshinImpact.rawValue,
            status: ScheduledTaskState.running.rawValue,
            phase: "正在启动",
            progress: 0.5,
            outcome: nil,
            error: nil,
            recovery: nil,
            createdAt: Date()
        )
        try await store.writeAppData(AppData(taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)

        await fixture.scheduler.initialize()
        let repaired = try await fixture.scheduler.taskSnapshot(id: ScheduledTaskID(interruptedID))
        let persisted = try await store.readAppData()

        XCTAssertEqual(repaired.state, .failed)
        XCTAssertEqual(repaired.error, L10n.text("应用退出时任务被中断"))
        XCTAssertEqual(persisted.taskHistory.first?.status, ScheduledTaskState.failed.rawValue)
        XCTAssertNil(persisted.taskHistory.first?.progress)
    }

    func testInterruptedGameRecoveryIsNotPresentedAsDownload() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let record = PersistedTaskRecord(
            id: "interrupted-game-recovery", type: ScheduledTaskType.gameUpdate.rawValue,
            gameID: GameType.zenlessZoneZero.rawValue, status: ScheduledTaskState.running.rawValue,
            phase: "正在恢复", progress: nil, outcome: nil, error: nil, recovery: nil,
            createdAt: Date(), context: ["recoveryOnly": "true"]
        )
        try await store.writeAppData(AppData(taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)
        await fixture.scheduler.initialize()
        let task = try await fixture.scheduler.taskSnapshot(id: ScheduledTaskID(record.id))
        XCTAssertEqual(task.state, .failed)
        XCTAssertEqual(task.phaseDescription, "更新恢复中断，可继续更新")
        XCTAssertEqual(task.recovery, L10n.text("继续更新"))
    }

    func testInterruptedUpdateKeepsGameBlockedAndPreservesResumeContext() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let bookmark = Data("partial-update-bookmark".utf8)
        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact,
                        location: GameLocation(gameID: GameType.genshinImpact.rawValue,
                                               bookmarkData: bookmark, lastKnownPath: base.path,
                                               scope: .readWrite, resolutionState: .resolvable),
                        state: .gameUpdating, version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let context = ["confirmedMainland": "true", "confirmedLocationBookmark": bookmark.base64EncodedString()]
        let record = PersistedTaskRecord(id: "paused-partial-update", type: ScheduledTaskType.gameUpdate.rawValue,
                                         gameID: game.id, status: ScheduledTaskState.running.rawValue,
                                         phase: "正在分批安装游戏文件", progress: 0.4, outcome: nil, error: nil,
                                         recovery: nil, createdAt: Date(), context: context)
        let store = PersistenceStore(baseURL: base)
        try await store.writeAppData(AppData(games: [game], taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)
        await fixture.scheduler.initialize()
        let task = try await fixture.scheduler.taskSnapshot(id: ScheduledTaskID(record.id))
        let restoredGame = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(task.state, .failed)
        XCTAssertEqual(task.phaseDescription, "更新中断，可继续更新")
        XCTAssertEqual(task.recovery, L10n.text("继续更新"))
        XCTAssertEqual(task.context, context)
        XCTAssertEqual(restoredGame?.state, .gameUpdating)
        XCTAssertEqual(restoredGame?.version, "1.0.0")
        XCTAssertNil(task.outcome)
    }

    func testProcessExitPersistenceFailureCreatesRetryableRecoveryFact() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1, 2, 3]),
                lastKnownPath: "/Games/Genshin",
                resolutionState: .resolvable
            ),
            state: .installed,
            version: nil,
            lastLaunchDate: Date(),
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))

        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: logger
        )
        await registry.initialize()

        try await registry.transitionGame(id: game.id, to: .launching)
        try await registry.recordLaunchConfirmed(id: game.id, date: Date())

        await store.injectWriteFailure("退出状态写入失败")
        do {
            try await registry.commitProcessExit(
                gameID: game.id,
                processID: UUID(),
                statusCode: 0,
                terminatedBySignal: false
            )
            XCTFail("Expected exit state persistence failure")
        } catch {
            let stateAfterFailure = await registry.getGame(by: game.id)?.state
            XCTAssertEqual(stateAfterFailure, .running)
        }

        let processID = UUID()
        do {
            _ = try await registry.recordProcessExitRecovery(
                gameID: game.id,
                processID: processID,
                statusCode: 0,
                terminatedBySignal: false,
                detail: "退出后状态尚未提交"
            )
            XCTFail("Expected recovery fact persistence failure")
        } catch let error as GameRegistry.RegistrationError {
            guard case .recoveryRequired = error else {
                return XCTFail("Unexpected recovery error: \(error)")
            }
        }

        let pending = await registry.pendingRecoveryRecords(gameID: game.id)
        guard let record = pending.first(where: { $0.kind == "processExit" && $0.payload["processID"] == processID.uuidString }) else {
            return XCTFail("Expected in-memory process exit recovery fact")
        }
        let stateBeforeRetry = await registry.getGame(by: game.id)?.state
        XCTAssertEqual(stateBeforeRetry, .running)

        await store.clearWriteFailure()
        try await registry.retryProcessExitRecovery(recordID: record.id)

        let stateAfterRetry = await registry.getGame(by: game.id)?.state
        XCTAssertEqual(stateAfterRetry, .installed)
        let remainingRecovery = await registry.pendingRecoveryRecords(gameID: game.id)
        XCTAssertTrue(remainingRecovery.isEmpty)
        let persistedAfterRetry = try await store.readAppData()
        XCTAssertEqual(persistedAfterRetry.games.first?.state, .installed)
    }

    func testPendingProcessExitRecoveryCommitsAutomaticallyThroughViewModel() async throws {
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: nil,
            state: .running,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        let fixture = try await makeScheduler(games: [game])
        let support = await fixture.wineManager.wineVersionsDirectory().deletingLastPathComponent()
        let pair = try makeFixedWineRuntimePair(appSupport: support)
        try await fixture.persistence.updateAppData { data in
            data.managedWineRuntime = pair.runtime
            data.sharedWinePrefix = pair.prefix
        }
        await fixture.wineManager.initialize()
        _ = try await fixture.registry.recordProcessExitRecovery(
            gameID: game.id,
            processID: UUID(),
            statusCode: 9,
            terminatedBySignal: true,
            detail: "退出后状态尚未提交"
        )

        let viewModel = LibraryViewModel(
            gameRegistry: fixture.registry,
            launchOrchestrator: fixture.launchOrchestrator,
            backgroundMediaService: fixture.backgroundMediaService,
            persistenceStore: fixture.persistence,
            taskScheduler: fixture.scheduler,
            logWriter: fixture.logger
        )
        await viewModel.refreshGames()

        let pending = await fixture.registry.pendingRecoveryRecords(gameID: game.id)
        XCTAssertTrue(pending.isEmpty)
        let state = await fixture.registry.getGame(by: game.id)?.state
        XCTAssertEqual(state, .installed)
    }

    func testRestartReconcilesPersistentRunningWithoutInventingNormalExit() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: "/Games/Genshin",
                resolutionState: .resolvable
            ),
            state: .running,
            version: nil,
            lastLaunchDate: Date(),
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))

        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )

        await registry.initialize()

        let reconciledGame = await registry.getGame(by: game.id)
        XCTAssertEqual(reconciledGame?.state, .launchFailed)
        let snapshot = await registry.currentSnapshot()
        guard case .recoveryRequired = snapshot.state else {
            return XCTFail("Expected restart recovery state")
        }
        let persisted = try await store.readAppData()
        XCTAssertEqual(persisted.games.first?.state, .launchFailed)
        XCTAssertTrue(persisted.recoveryRecords.contains {
            $0.kind == "restartReconciliation" &&
                $0.phase == "restartReconciliation" &&
                $0.payload["reason"] == "interruptedAfterRestart" &&
                $0.resolvedAt == nil
        })
    }

    func testRestartRecoveryWithDurableNormalExitCommitsInstalled() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let processID = UUID()
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: "/Games/Genshin",
                resolutionState: .resolvable
            ),
            state: .running,
            version: nil,
            lastLaunchDate: Date(),
            solutionApplications: []
        )
        let record = RecoveryRecord(
            id: "exit-\(processID.uuidString)",
            kind: "processExit",
            gameID: game.id,
            target: GameBusinessState.installed.rawValue,
            phase: "exitStateCommit",
            detail: "进程已确认正常退出，但上次提交未完成",
            payload: [
                "processID": processID.uuidString,
                "statusCode": "0",
                "terminatedBySignal": "false"
            ]
        )
        try await store.writeAppData(AppData(games: [game], recoveryRecords: [record]))

        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        await registry.initialize()
        try await registry.retryProcessExitRecovery(recordID: record.id)

        let recoveredGame = await registry.getGame(by: game.id)
        XCTAssertEqual(recoveredGame?.state, .installed)
        let persisted = try await store.readAppData()
        XCTAssertEqual(persisted.games.first?.state, .installed)
        XCTAssertNotNil(persisted.recoveryRecords.first?.resolvedAt)
    }

    func testRestartRecoveryGuardSurvivesAppDataWriteFailureAndBlocksNewLaunch() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: "/Games/Genshin",
                resolutionState: .resolvable
            ),
            state: .running,
            version: nil,
            lastLaunchDate: Date(),
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))
        await store.injectWriteFailure("AppData 和退出恢复记录同时不可写")

        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let makeRegistry = {
            GameRegistry(
                persistenceStore: store,
                fileSystemRepository: fileSystem,
                stateMachine: GameStateMachine(),
                systemDetector: SystemEnvironmentDetector(),
                logWriter: LogWriter(fileSystemRepository: fileSystem)
            )
        }
        let firstRegistry = makeRegistry()
        await firstRegistry.initialize()

        let guardRecords = try await store.readRecoveryGuards()
        guard let guardRecord = guardRecords.first(where: { $0.gameID == game.id }) else {
            return XCTFail("Expected a cross-restart recovery guard")
        }
        let firstState = await firstRegistry.getGame(by: game.id)?.state
        XCTAssertEqual(firstState, .running)

        let secondRegistry = makeRegistry()
        await secondRegistry.initialize()
        let secondSnapshot = await secondRegistry.currentSnapshot()
        guard case .recoveryRequired = secondSnapshot.state else {
            return XCTFail("Expected recoveryRequired after restart")
        }
        do {
            try await secondRegistry.transitionGame(id: game.id, to: .launching)
            XCTFail("A pending recovery guard must block a new launch")
        } catch let error as GameRegistry.RegistrationError {
            guard case .recoveryRequired = error else {
                return XCTFail("Unexpected launch gate error: \(error)")
            }
        }

        await store.clearWriteFailure()
        try await secondRegistry.retryProcessExitRecovery(recordID: guardRecord.id)
        let recoveredState = await secondRegistry.getGame(by: game.id)?.state
        XCTAssertEqual(recoveredState, .launchFailed)
        let remainingGuards = try await store.readRecoveryGuards()
        XCTAssertTrue(remainingGuards.isEmpty)
        let recoveredData = try await store.readAppData()
        XCTAssertEqual(recoveredData.recoveryRecords.count, 1)
        XCTAssertEqual(recoveredData.recoveryRecords.first?.id, guardRecord.id)
        XCTAssertNotNil(recoveredData.recoveryRecords.first?.resolvedAt)
    }

    /// 回归：AppData 的 ISO8601 时间戳只有秒级精度，同一秒创建的多条恢复记录
    /// 必须按"结论强弱"确定性排序。否则提交顺序随机，最终状态会在保守结论
    /// （restartReconciliation → LaunchFailed）和具体退出事实
    /// （processExit → Installed）之间摇摆（此前的偶发失败用例）。
    func testRecoveryCommitOrderIsDeterministicForEqualTimestamps() {
        let sameInstant = Date(timeIntervalSince1970: 1_700_000_000)
        let conservative = RecoveryRecord(
            kind: "restartReconciliation",
            gameID: GameType.genshinImpact.rawValue,
            target: GameBusinessState.launchFailed.rawValue,
            phase: "restartReconciliation",
            detail: "应用重启后无法验证旧游戏进程",
            createdAt: sameInstant
        )
        let concrete = RecoveryRecord(
            kind: "processExit",
            gameID: GameType.genshinImpact.rawValue,
            target: GameBusinessState.installed.rawValue,
            phase: "exitStateCommit",
            detail: "退出后状态尚未提交",
            createdAt: sameInstant
        )

        // 保守结论先提交，具体退出事实最后提交 → 具体事实最终生效。
        XCTAssertTrue(GameRegistry.precedesInRecoveryCommitOrder(conservative, concrete))
        XCTAssertFalse(GameRegistry.precedesInRecoveryCommitOrder(concrete, conservative))

        // 时间不同仍以时间为准。
        let later = RecoveryRecord(
            kind: "restartReconciliation",
            phase: "restartReconciliation",
            detail: "更晚的保守结论",
            createdAt: sameInstant.addingTimeInterval(1)
        )
        XCTAssertTrue(GameRegistry.precedesInRecoveryCommitOrder(concrete, later))

        // 完全相同的键（same createdAt / kind / rank）也必须确定：按 id 排序。
        let lowerID = RecoveryRecord(
            id: "A-000",
            kind: "processExit",
            phase: "exitStateCommit",
            detail: "first",
            createdAt: sameInstant
        )
        let higherID = RecoveryRecord(
            id: "B-111",
            kind: "processExit",
            phase: "exitStateCommit",
            detail: "second",
            createdAt: sameInstant
        )
        XCTAssertTrue(GameRegistry.precedesInRecoveryCommitOrder(lowerID, higherID))
        XCTAssertFalse(GameRegistry.precedesInRecoveryCommitOrder(higherID, lowerID))
    }

    // MARK: - 启动会话恢复（2026-10-10 修复：wineserver 清理失败后本会话内可恢复）

    /// 恢复入口前置条件矩阵（纯函数）。
    func testLaunchRecoveryPreconditionMatrix() {
        // 无会话在途：允许（应用重启后的自动恢复走这条）。
        XCTAssertTrue(LaunchOrchestrator.canRetryProcessExitRecovery(
            hasActiveSession: false, sessionProcessExited: false
        ))
        // 会话在途、进程退出事实已确认：允许（本次修复的目标场景）。
        XCTAssertTrue(LaunchOrchestrator.canRetryProcessExitRecovery(
            hasActiveSession: true, sessionProcessExited: true
        ))
        // 会话在途、进程状态未知（游戏可能仍在运行）：拒绝，避免误杀。
        XCTAssertFalse(LaunchOrchestrator.canRetryProcessExitRecovery(
            hasActiveSession: true, sessionProcessExited: false
        ))
        // 会话已收尾：允许。
        XCTAssertTrue(LaunchOrchestrator.canRetryProcessExitRecovery(
            hasActiveSession: false, sessionProcessExited: true
        ))
    }

    /// wineserver 清理失败 → 会话内可手动恢复；恢复先释放 prefix 再提交退出事实；
    /// 重复调用不会二次释放；成功后守卫清空、可再次启动。
    func testWineserverShutdownFailureKeepsSessionRecoverableInApp() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("YuanShen.exe")
        try Data("printf '%s' \"$0\" > \"$WINEPREFIX/launch-arg\"\nsleep 0.2\nexit 0\n".utf8)
            .write(to: executable)
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))

        let supportDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        // 游戏目录授权：与既有启动夹具相同，用解析器把测试书签指向临时目录。
        let resolver = BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) },
            refresh: { _, _ in Data([2]) },
            startAccessing: { _ in true },
            stopAccessing: { _ in }
        )
        let fileSystem = GameFileSystemRepository(
            appSupportDirectory: supportDirectory,
            bookmarkResolver: resolver
        )
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let pair = try makeFixedWineRuntimePair(appSupport: supportDirectory)
        let wine = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)

        // 准备阶段的 `-k` 放行；游戏写入 launch-arg 后注入清理失败（42），
        // 恢复 marker 存在时成功。
        // 只使用临时目录中的运行时，绝不触碰真实 Prefix。
        let marker = supportDirectory.appendingPathComponent("wineserver-ok")
        let server = supportDirectory
            .appendingPathComponent("WineVersions")
            .appendingPathComponent(WineVersionManager.fixedRuntimeTag)
            .appendingPathComponent("bin/wineserver")
        let serverScript = """
        #!/bin/sh
        case "$1" in
          -w) exit 0 ;;
          -k) if [ ! -f "$WINEPREFIX/launch-arg" ] || [ -f "\(marker.path)" ]; then exit 0; else exit 42; fi ;;
          *) exit 0 ;;
        esac
        """
        try Data(serverScript.utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)

        let hash = try await fileSystem.calculateSHA256(of: executable.path)
        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: directory.path,
                resolutionState: .resolvable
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

        // 等待"退出已提交 + 清理失败"的现场：状态回到 installed，且存在待恢复记录。
        let deadline = Date().addingTimeInterval(8)
        var pendingRecord: RecoveryRecord?
        while Date() < deadline {
            let state = await registry.getGame(by: game.id)?.state
            let pending = await registry.pendingRecoveryRecords(gameID: game.id)
                .filter { $0.kind == "processExit" }
            if state == .installed, let first = pending.first {
                pendingRecord = first
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let record = try XCTUnwrap(pendingRecord, "wineserver 清理失败后应保留待恢复记录")

        // 场景 6：会话未收尾时不允许新启动（共享 Prefix 不会被并发操作）。
        let concurrent = await launch.launch(game: game)
        guard case .failure(.gameAlreadyRunning) = concurrent else {
            return XCTFail("会话未收尾时不应允许新启动: \(concurrent)")
        }

        // 场景 2：恢复入口必须可达——应表现为 prefix 清理失败，而不是被会话守卫拒绝。
        do {
            try await launch.retryProcessExitRecovery(recordID: record.id)
            XCTFail("wineserver 仍然失败时不应恢复成功")
        } catch {
            let description = error.localizedDescription
            XCTAssertFalse(
                description.contains(L10n.text("启动进行中，暂缓执行状态恢复")),
                "恢复入口被会话守卫拒绝（本次修复的目标场景）: \(description)"
            )
        }
        let stillPending = await registry.pendingRecoveryRecords(gameID: game.id)
            .contains { $0.id == record.id }
        XCTAssertTrue(stillPending, "第一次重试失败后不应丢失待恢复记录")

        // 场景 3：清理恢复可用后，在同一应用会话内完成恢复。
        try Data().write(to: marker)
        try await launch.retryProcessExitRecovery(recordID: record.id)
        let pendingAfter = await registry.pendingRecoveryRecords(gameID: game.id)
        XCTAssertTrue(pendingAfter.isEmpty, "恢复完成后不应残留待恢复记录")
        let stateAfter = await registry.getGame(by: game.id)?.state
        XCTAssertEqual(stateAfter, .installed)

        // 场景 4：同一恢复事实不能被处理两次（也不会二次释放 prefix 租约）。
        do {
            try await launch.retryProcessExitRecovery(recordID: record.id)
            XCTFail("已消费的恢复事实不应再次被处理")
        } catch {
            // 期望：恢复事实不存在或已处理
        }

        // 场景 1：正常收尾后守卫已清空，可以再次启动（原有行为不变）。
        let relaunch = await launch.launch(game: game)
        guard case .success = relaunch else {
            return XCTFail("恢复后应可再次启动: \(relaunch)")
        }
        await launch.cancelLaunch()
    }

    // MARK: - 提交前异常路径验证（2026-10-10）
    //
    // A：Prefix 已释放、退出事实提交失败 → 记录不丢、不重复释放、可最终提交、状态一致。
    // B：上述状态下应用重启 → 新实例识别 Prefix 已释放、不重复清理、可完成恢复、不遗留阻塞状态。

    /// 受控会话夹具：临时目录 + 假 game 脚本 + 假 runtime + 可切换成败并记录调用的假 wineserver。
    /// 全程只写临时目录，不触碰真实 Prefix / 真实 wineserver / 真实 Wine/DXMT 资产。
    struct RecoverableSessionFixture {
        let store: PersistenceStore
        let fileSystem: GameFileSystemRepository
        let process: ProcessManager
        let logger: LogWriter
        let provider: WineRuntimeProvider
        let game: Game
        let marker: URL
        let serverLog: URL
        let directory: URL
        let supportDirectory: URL

        /// 假 wineserver 被调用 `-k` 的次数（用于证明"已释放的 Prefix 不会被重复清理"）。
        func killCount() -> Int {
            guard let content = try? String(contentsOf: serverLog, encoding: .utf8) else { return 0 }
            return content.split(whereSeparator: \.isNewline).filter { $0 == "-k" }.count
        }

        func removeTemporaryDirectories() {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: supportDirectory)
        }

        /// 构建一个会话。可多次调用以模拟应用重启：同一 store 与临时目录，独立的内存状态。
        func makeSession() async throws -> (registry: GameRegistry, orchestrator: LaunchOrchestrator) {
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
                wineRuntimeProvider: provider
            )
            await wineManager.initialize()
            let hash = try await fileSystem.calculateSHA256(
                of: directory.appendingPathComponent("YuanShen.exe").path
            )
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
                wineRuntimeProvider: provider,
                wineVersionManager: wineManager,
                integrityVerifier: verifier,
                gameRegistry: registry
            )
            let orchestrator = LaunchOrchestrator(
                preLaunchValidator: validator,
                wineRuntimeProvider: provider,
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
            return (registry, orchestrator)
        }
    }

    private func makeRecoverableSessionFixture() async throws -> RecoverableSessionFixture {
        let directory = try makeTemporaryDirectory()
        let executable = directory.appendingPathComponent("YuanShen.exe")
        try Data("printf '%s' \"$0\" > \"$WINEPREFIX/launch-arg\"\nsleep 0.2\nexit 0\n".utf8)
            .write(to: executable)
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))

        let supportDirectory = try makeTemporaryDirectory()
        let resolver = BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) },
            refresh: { _, _ in Data([2]) },
            startAccessing: { _ in true },
            stopAccessing: { _ in }
        )
        let fileSystem = GameFileSystemRepository(
            appSupportDirectory: supportDirectory,
            bookmarkResolver: resolver
        )
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let pair = try makeFixedWineRuntimePair(appSupport: supportDirectory)
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)

        // 准备阶段的 `-k` 放行；游戏写入 launch-arg 后注入清理失败（42），
        // 恢复 marker 存在时成功；每次调用都记录到 serverLog。
        let marker = supportDirectory.appendingPathComponent("wineserver-ok")
        let serverLog = supportDirectory.appendingPathComponent("wineserver-calls.log")
        let server = supportDirectory
            .appendingPathComponent("WineVersions")
            .appendingPathComponent(WineVersionManager.fixedRuntimeTag)
            .appendingPathComponent("bin/wineserver")
        let serverScript = """
        #!/bin/sh
        echo "$1" >> "\(serverLog.path)"
        case "$1" in
          -w) exit 0 ;;
          -k) if [ ! -f "$WINEPREFIX/launch-arg" ] || [ -f "\(marker.path)" ]; then exit 0; else exit 42; fi ;;
          *) exit 0 ;;
        esac
        """
        try Data(serverScript.utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)

        let game = Game(
            id: GameType.genshinImpact.rawValue,
            type: .genshinImpact,
            location: GameLocation(
                gameID: GameType.genshinImpact.rawValue,
                bookmarkData: Data([1]),
                lastKnownPath: directory.path,
                resolutionState: .resolvable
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

        return RecoverableSessionFixture(
            store: store,
            fileSystem: fileSystem,
            process: process,
            logger: logger,
            provider: provider,
            game: game,
            marker: marker,
            serverLog: serverLog,
            directory: directory,
            supportDirectory: supportDirectory
        )
    }

    /// 等待"退出已提交 + 清理失败"的现场：状态回到 installed，且存在待恢复记录。
    private func waitForPendingProcessExitRecord(
        registry: GameRegistry,
        gameID: String,
        timeout: TimeInterval = 8
    ) async throws -> RecoveryRecord? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let state = await registry.getGame(by: gameID)?.state
            let pending = await registry.pendingRecoveryRecords(gameID: gameID)
                .filter { $0.kind == "processExit" }
            if state == .installed, let first = pending.first { return first }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// A：Prefix 已释放、退出事实提交失败。
    func testRecoveryAfterPrefixReleasedButExitCommitFails() async throws {
        let fixture = try await makeRecoverableSessionFixture()
        defer { fixture.removeTemporaryDirectories() }
        let session = try await fixture.makeSession()

        let launchResult = await session.orchestrator.launch(game: fixture.game)
        guard case .success = launchResult else {
            return XCTFail("Expected Wine binary launch, got \(launchResult)")
        }
        let pendingRecord = try await waitForPendingProcessExitRecord(
            registry: session.registry, gameID: fixture.game.id
        )
        let record = try XCTUnwrap(pendingRecord, "wineserver 清理失败后应保留待恢复记录")

        // 释放成功、提交失败：注入 AppData 写失败后在会话内重试。
        try Data().write(to: fixture.marker)
        let killsBeforeRetry = fixture.killCount()
        await fixture.store.injectWriteFailure("退出提交失败注入")
        do {
            try await session.orchestrator.retryProcessExitRecovery(recordID: record.id)
            XCTFail("提交失败时不应恢复成功")
        } catch {
            XCTAssertFalse(
                error.localizedDescription.contains(L10n.text("启动进行中，暂缓执行状态恢复")),
                "恢复入口必须可达: \(error)"
            )
        }
        XCTAssertEqual(
            fixture.killCount(), killsBeforeRetry + 1,
            "本次重试应恰好执行一次 wineserver -k（释放成功）"
        )
        let stillPending = await session.registry.pendingRecoveryRecords(gameID: fixture.game.id)
            .contains { $0.id == record.id }
        XCTAssertTrue(stillPending, "提交失败后不得丢失恢复记录")

        // 清除写失败 → 再次恢复：Prefix 已释放，不得重复清理，且应最终完成提交。
        await fixture.store.clearWriteFailure()
        try await session.orchestrator.retryProcessExitRecovery(recordID: record.id)
        XCTAssertEqual(
            fixture.killCount(), killsBeforeRetry + 1,
            "Prefix 已释放时不得重复执行 wineserver -k"
        )
        let pendingAfter = await session.registry.pendingRecoveryRecords(gameID: fixture.game.id)
        XCTAssertTrue(pendingAfter.isEmpty, "恢复完成后不应残留待恢复记录")
        let stateAfter = await session.registry.getGame(by: fixture.game.id)?.state
        XCTAssertEqual(stateAfter, .installed, "恢复后状态必须一致")

        // 不误操作新会话：恢复完成后可以再次启动并正常取消。
        let relaunch = await session.orchestrator.launch(game: fixture.game)
        guard case .success = relaunch else {
            return XCTFail("恢复后应可再次启动: \(relaunch)")
        }
        await session.orchestrator.cancelLaunch()
    }

    /// B：上述状态下应用重启（新实例 + restartReconciliation）。
    func testRestartAfterPrefixReleasedButExitCommitFails() async throws {
        let fixture = try await makeRecoverableSessionFixture()
        defer { fixture.removeTemporaryDirectories() }
        let firstSession = try await fixture.makeSession()

        let launchResult = await firstSession.orchestrator.launch(game: fixture.game)
        guard case .success = launchResult else {
            return XCTFail("Expected Wine binary launch, got \(launchResult)")
        }
        let pendingRecord = try await waitForPendingProcessExitRecord(
            registry: firstSession.registry, gameID: fixture.game.id
        )
        let record = try XCTUnwrap(pendingRecord, "wineserver 清理失败后应保留待恢复记录")
        try Data().write(to: fixture.marker)
        await fixture.store.injectWriteFailure("退出提交失败注入")
        do {
            try await firstSession.orchestrator.retryProcessExitRecovery(recordID: record.id)
            XCTFail("提交失败时不应恢复成功")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(L10n.text("启动进行中，暂缓执行状态恢复")), "恢复入口必须可达: \(error)")
        }
        let killsAfterRelease = fixture.killCount()

        // 模拟应用终止 + 重启：清除写失败，丢弃第一个实例的会话，用同一 store/临时目录建新实例。
        await fixture.store.clearWriteFailure()
        let restarted = try await fixture.makeSession()
        _ = try await restarted.registry.reconcileInterruptedLaunches()

        // 新实例无会话在途 → 恢复入口放行；Prefix 已释放 → 不得重复清理。
        try await restarted.orchestrator.retryProcessExitRecovery(recordID: record.id)
        XCTAssertEqual(
            fixture.killCount(), killsAfterRelease,
            "重启后不得重复清理已释放的 Prefix"
        )
        let pendingAfterRestart = await restarted.registry.pendingRecoveryRecords(gameID: fixture.game.id)
        XCTAssertTrue(pendingAfterRestart.isEmpty, "重启恢复后不应残留待恢复记录")
        let stateAfterRestart = await restarted.registry.getGame(by: fixture.game.id)?.state
        XCTAssertEqual(stateAfterRestart, .installed)

        // 不遗留阻止新启动的状态：新实例可以直接启动并正常取消。
        let relaunch = await restarted.orchestrator.launch(game: fixture.game)
        guard case .success = relaunch else {
            return XCTFail("重启恢复后应可启动: \(relaunch)")
        }
        await restarted.orchestrator.cancelLaunch()
    }

}

private extension TaskScheduler {
    func prepareProgressProbe(_ task: ScheduledTask, id: ScheduledTaskID) { tasks[id] = task }
    func expireProgressProbe(_ id: ScheduledTaskID) { lastProgressPersistAt[id] = .now - .seconds(6) }

    /// Arrange both tasks before the scheduler runs, as when a foreground
    /// task releases a lock that multiple background tasks were waiting for.
    func probeConflictingBackgroundTasks() -> (Int, Int) {
        let firstID = ScheduledTaskID()
        let secondID = ScheduledTaskID()
        let first = ScheduledTask(id: firstID, type: .gamePredownload, gameId: "missing-game")
        let second = ScheduledTask(id: secondID, type: .versionCheck, gameId: "missing-game")
        tasks[firstID] = first
        tasks[secondID] = second
        queue.append(contentsOf: [firstID, secondID])
        schedule()
        return (activeBackground.count, queue.count)
    }

    func registerRunningDownloadForTest(_ task: ScheduledTask) {
        var task = task
        task.state = .running
        tasks[task.id] = task
        lockResources(for: task)
    }

    func probeForegroundPriority() -> (Bool, Bool, Bool) {
        let foregroundID = ScheduledTaskID()
        let conflictingID = ScheduledTaskID()
        let unrelatedID = ScheduledTaskID()
        tasks[foregroundID] = ScheduledTask(id: foregroundID, type: .gameLaunch, gameId: "first-game")
        tasks[conflictingID] = ScheduledTask(id: conflictingID, type: .gameInstall, gameId: "first-game")
        tasks[unrelatedID] = ScheduledTask(id: unrelatedID, type: .gamePredownload, gameId: "other-game")
        queue.append(contentsOf: [foregroundID, conflictingID, unrelatedID])
        // A different foreground task is running, leaving the first game's
        // launch waiting until the foreground slot becomes available.
        let maintenance = ScheduledTask(type: .wineRuntimeSetup, gameId: nil)
        tasks[maintenance.id] = maintenance
        activeForeground.insert(maintenance.id)
        schedule()
        return (activeBackground.contains(conflictingID), activeBackground.contains(unrelatedID), queue.contains(foregroundID))
    }

    func probeConcurrentLaunches() -> (otherGameStarted: Bool, sameGameWaited: Bool, maintenanceWaited: Bool, laterGameWaited: Bool) {
        let verifying = ScheduledTask(type: .gameLaunch, gameId: "hsr")
        tasks[verifying.id] = verifying
        activeForeground.insert(verifying.id)
        lockResources(for: verifying)
        let duplicate = ScheduledTask(type: .gameLaunch, gameId: "hsr")
        let independent = ScheduledTask(type: .gameLaunch, gameId: "zzz")
        let maintenance = ScheduledTask(type: .wineRuntimeSetup, gameId: nil)
        let later = ScheduledTask(type: .gameLaunch, gameId: "genshin")
        for task in [duplicate, independent, maintenance, later] {
            tasks[task.id] = task
            queue.append(task.id)
        }
        schedule()
        return (executionTasks[independent.id] != nil, queue.contains(duplicate.id),
                queue.contains(maintenance.id), queue.contains(later.id))
    }
}
@preconcurrency @MainActor final class SophonDirectoryLockTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiPlayDirectoryLockTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func python(_ script: String, directory: URL) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script, directory.path]
        return process
    }

    func testDirectoryLockExcludesOtherProcessAndCrashReleasesIt() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("game-data")
        try Data("game can still read".utf8).write(to: file)
        let lock = try SophonDirectoryLock.acquire(at: root)
        let probe = try python("""
            import fcntl, os, sys
            fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY)
            try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError: sys.exit(17)
            sys.exit(0)
            """, directory: root)
        try probe.run()
        probe.waitUntilExit()
        XCTAssertEqual(probe.terminationStatus, 17)
        XCTAssertEqual(try Data(contentsOf: file), Data("game can still read".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["game-data"])
        let body = Data("""
            {"retcode":0,"data":{"game_branches":[{"game":{"id":"1Z8W5NHUQb"},
             "main":{"branch":"main","tag":"1.0.0"},
             "pre_download":{"branch":"predownload","tag":"2.0.0"}}]}}
            """.utf8)
        MockURLProtocol.configure { _ in .init(data: body) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let metadata = SophonMetadataClient(session: URLSession(configuration: configuration))
        let available = try await metadata.fetchPreDownloadVersion(for: .genshinImpact)
        XCTAssertEqual(available, "2.0.0", "只读网络检查不应被游戏目录锁阻塞")
        lock.release()

        let process = try python("""
            import fcntl, os, sys, time
            fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            print('locked', flush=True)
            time.sleep(60)
            """, directory: root)
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let ready = output.fileHandleForReading.readData(ofLength: 7)
        XCTAssertEqual(String(data: ready, encoding: .utf8), "locked\n")
        XCTAssertThrowsError(try SophonDirectoryLock.acquire(at: root))
        XCTAssertEqual(Darwin.kill(process.processIdentifier, SIGKILL), 0)
        process.waitUntilExit()
        let afterCrash = try SophonDirectoryLock.acquire(at: root)
        afterCrash.release()
    }

    func testInstallerRejectsConcurrentOperationsAndAliases() async throws {
        let parent = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let alias = parent.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let first = SophonInstaller()
        let held = try await first.acquireExclusiveAccess(destination: root)
        defer { held.release() }
        let second = SophonInstaller()
        do {
            _ = try await second.acquireExclusiveAccess(destination: alias)
            XCTFail("A path alias must resolve to the already locked physical directory")
        } catch {
            XCTAssertEqual(error.localizedDescription, L10n.text("此游戏目录正在被另一个 MiPlay 进程下载、更新或恢复，请等待其完成"))
        }
        do {
            _ = try await second.run(game: .genshinImpact, destination: root, mode: .install) { _ in }
            XCTFail("Installation must be excluded")
        } catch {
            XCTAssertEqual(error.localizedDescription, L10n.text("此游戏目录正在被另一个 MiPlay 进程下载、更新或恢复，请等待其完成"))
        }
        do {
            _ = try await second.run(game: .genshinImpact, destination: root, mode: .update) { _ in }
            XCTFail("Update must be excluded")
        } catch {
            XCTAssertEqual(error.localizedDescription, L10n.text("此游戏目录正在被另一个 MiPlay 进程下载、更新或恢复，请等待其完成"))
        }
        do {
            _ = try await second.preDownload(game: .genshinImpact, destination: root, expectedVersion: "9.9.0") { _ in }
            XCTFail("Predownload must be excluded")
        } catch {
            XCTAssertEqual(error.localizedDescription, L10n.text("此游戏目录正在被另一个 MiPlay 进程下载、更新或恢复，请等待其完成"))
        }
        do {
            _ = try await second.recover(destination: root, game: .genshinImpact)
            XCTFail("Recovery must be excluded")
        } catch {
            XCTAssertEqual(error.localizedDescription, L10n.text("此游戏目录正在被另一个 MiPlay 进程下载、更新或恢复，请等待其完成"))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testRecoveryReusesHeldLockAndRestoresOriginalFile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let transaction = root.appendingPathComponent(SophonInstaller.transactionDirectoryName, isDirectory: true)
        let backup = transaction.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let original = Data("original".utf8), replacement = Data("replacement".utf8)
        try original.write(to: backup.appendingPathComponent("YuanShen.exe"))
        try replacement.write(to: root.appendingPathComponent("YuanShen.exe"))
        let journal: [String: Any] = ["version": 1, "game": GameType.genshinImpact.rawValue,
                                      "destination": root.path, "committed": false, "createdDirectories": [],
                                      "operations": [["path": "YuanShen.exe", "hadExisting": true,
                                                      "installedMD5": SophonMetadataClient.md5(replacement)]]]
        try JSONSerialization.data(withJSONObject: journal).write(to: transaction.appendingPathComponent("journal.json"))
        let installer = SophonInstaller()
        let lock = try await installer.acquireExclusiveAccess(destination: root)
        defer { lock.release() }
        _ = try await installer.recover(destination: root, game: .genshinImpact, holding: lock)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("YuanShen.exe")), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
        XCTAssertThrowsError(try SophonDirectoryLock.acquire(at: root), "The lock must remain held after recovery")
    }
}

@MainActor extension MiPlayCoreTests {
    func testInterruptedSessionForAnotherGameBlocksLaunchBeforePreflightAndGraphicsRecovery() async throws {
        for kind in ["processExit", "restartReconciliation", "persistenceRecovery"] {
            let first = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact,
                             location: nil, state: .launchFailed, version: nil,
                             lastLaunchDate: nil, solutionApplications: [])
            let second = Game(id: GameType.zenlessZoneZero.rawValue, type: .zenlessZoneZero,
                              location: nil, state: .installed, version: nil,
                              lastLaunchDate: nil, solutionApplications: [])
            let fixture = try await makeScheduler(games: [first, second])
            let record = RecoveryRecord(kind: kind, gameID: first.id, phase: "testPreviousSession",
                                        detail: "旧 Wine 会话尚未确认结束")
            try await fixture.persistence.updateAppData { data in
                data.recoveryRecords.append(record)
            }
            let result = await fixture.launchOrchestrator.launch(game: second)
            guard case .failure(.recoveryRequired(let detail)) = result else {
                XCTFail("\(kind) must guard the shared runtime across game IDs before missing-path/Wine validation")
                continue
            }
            XCTAssertEqual(detail, L10n.text("请先恢复现有游戏会话，再启动游戏：%@", record.detail))
            let stored = try await fixture.persistence.readAppData()
            XCTAssertEqual(stored.games.first(where: { $0.id == second.id })?.state, .installed)
            XCTAssertNil(stored.games.first(where: { $0.id == second.id })?.lastLaunchFailure)
            XCTAssertNil(stored.recoveryRecords.first(where: { $0.id == record.id })?.resolvedAt)
            let logs = try await fixture.logger.exportLogs()
            XCTAssertFalse(logs.contains("\"eventName\":\"launch.preflight\""), "Blocked sessions must not reach preflight or graphics staging")
            XCTAssertFalse(logs.contains("\"eventName\":\"launch.compatibility\""))

            try await fixture.persistence.updateAppData { data in
                if let index = data.recoveryRecords.firstIndex(where: { $0.id == record.id }) {
                    data.recoveryRecords[index].resolvedAt = Date()
                }
            }
            // No real Wine or bookmark exists in this fixture. Validation now
            // fails normally, proving both that resolved guards are ignored and
            // that the earlier return released this orchestrator's reservation.
            let retried = await fixture.launchOrchestrator.launch(game: second)
            guard case .failure(.validationFailed) = retried else {
                XCTFail("Cleared recovery must proceed to ordinary validation without retaining gameAlreadyRunning")
                continue
            }
        }
    }
}

@MainActor extension MiPlayCoreTests {
    private func stageGraphicsForRecoveryTest(_ fixture: RecoverableSessionFixture) async throws
        -> (runtime: URL, prefix: URL, journal: URL, target: URL, original: Data, deployed: Data) {
        let data = try await fixture.store.readAppData()
        let runtime = URL(fileURLWithPath: try XCTUnwrap(data.managedWineRuntime?.rootPath))
        let prefix = URL(fileURLWithPath: try XCTUnwrap(data.sharedWinePrefix?.absolutePath))
        let componentRoot = fixture.supportDirectory.appendingPathComponent("recovery-renderer")
        try FileManager.default.createDirectory(at: componentRoot, withIntermediateDirectories: true)
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll", "winemetal.so"] {
            try Data("old-session-selected-\(name)".utf8).write(to: componentRoot.appendingPathComponent(name))
        }
        let target = runtime.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
        let original = try Data(contentsOf: target)
        let component = GraphicsComponentStore.Component(backend: .dxmt, id: String(repeating: "a", count: 64),
            displayName: "Recovery fixture", directoryURL: componentRoot)
        _ = try GraphicsRuntimeDeployment.stage(component: component, runtimeRootURL: runtime,
                                                 prefixURL: prefix, enableVendorExtensions: false)
        let journal = prefix.appendingPathComponent(".miplay-graphics-deployment")
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        return (runtime, prefix, journal, target, original, try Data(contentsOf: target))
    }

    private func installWaitingServerFixture(_ fixture: RecoverableSessionFixture) throws {
        let server = fixture.supportDirectory.appendingPathComponent("WineVersions/\(WineVersionManager.fixedRuntimeTag)/bin/wineserver")
        let script = """
        #!/bin/sh
        echo "$1" >> \(shellQuote(fixture.serverLog.path))
        case "$1" in
          -w) if [ -f \(shellQuote(fixture.marker.path)) ]; then exit 0; else /bin/sleep 8; fi ;;
          -k) exit 0 ;;
          *) exit 0 ;;
        esac
        """
        try Data(script.utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
    }

    func testLaunchNeverKillsUnconfirmedPriorWineOrRecoversItsGraphics() async throws {
        let fixture = try await makeRecoverableSessionFixture()
        defer { fixture.removeTemporaryDirectories() }
        try installWaitingServerFixture(fixture)
        let graphics = try await stageGraphicsForRecoveryTest(fixture)
        let journalBefore = try Data(contentsOf: graphics.journal.appendingPathComponent("journal.json"))
        let session = try await fixture.makeSession()
        let outcome = await session.orchestrator.launch(game: fixture.game)
        guard case .failure(let error) = outcome else { return XCTFail("A still-active prior Wine session must block launch") }
        XCTAssertTrue(error.localizedDescription.contains(L10n.text("旧 Wine 会话尚未确认结束，请先正常退出游戏后重试：%@", "")))
        XCTAssertEqual(fixture.killCount(), 0, "Failure cleanup must release only its lease, never send -k to the old game")
        XCTAssertEqual(try Data(contentsOf: graphics.target), graphics.deployed)
        XCTAssertEqual(try Data(contentsOf: graphics.journal.appendingPathComponent("journal.json")), journalBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: graphics.prefix.appendingPathComponent("launch-arg").path))
        let lease = try await fixture.provider.acquireSharedPrefixLease()
        try await fixture.provider.releaseSharedPrefixLease(lease)
    }

    func testRestartRecoveryWaitsWithoutKillingWineAndRestoresGraphicsAfterExit() async throws {
        let fixture = try await makeRecoverableSessionFixture()
        defer { fixture.removeTemporaryDirectories() }
        try installWaitingServerFixture(fixture)
        let graphics = try await stageGraphicsForRecoveryTest(fixture)
        let journalBefore = try Data(contentsOf: graphics.journal.appendingPathComponent("journal.json"))
        let record = RecoveryRecord(kind: "restartReconciliation", gameID: fixture.game.id,
                                    target: GameBusinessState.launchFailed.rawValue,
                                    phase: "restartReconciliation", detail: "旧游戏退出未知")
        try await fixture.store.updateAppData { data in
            data.games[0].state = .running
            data.recoveryRecords.append(record)
        }
        let restarted = try await fixture.makeSession()
        do {
            try await restarted.orchestrator.retryProcessExitRecovery(recordID: record.id)
            XCTFail("An active old wineserver must keep recovery pending")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("旧 Wine 会话尚未确认结束，请先正常退出游戏后重试：%@", "")))
        }
        XCTAssertEqual(fixture.killCount(), 0)
        XCTAssertEqual(try Data(contentsOf: graphics.target), graphics.deployed)
        XCTAssertEqual(try Data(contentsOf: graphics.journal.appendingPathComponent("journal.json")), journalBefore)
        let stillPending = await restarted.registry.pendingRecoveryRecords()
        XCTAssertTrue(stillPending.contains { $0.id == record.id })
        let lease = try await fixture.provider.acquireSharedPrefixLease()
        try await fixture.provider.releaseSharedPrefixLease(lease)

        // Only the fixture marker simulates the user having closed the old game.
        try Data().write(to: fixture.marker)
        try await restarted.orchestrator.retryProcessExitRecovery(recordID: record.id)
        XCTAssertEqual(fixture.killCount(), 0, "Restart recovery observes -w and never terminates an unowned Wine session")
        XCTAssertEqual(try Data(contentsOf: graphics.target), graphics.original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: graphics.journal.path))
        let pendingAfter = await restarted.registry.pendingRecoveryRecords()
        XCTAssertFalse(pendingAfter.contains { $0.id == record.id })
        let state = await restarted.registry.getGame(by: fixture.game.id)?.state
        XCTAssertEqual(state, .launchFailed, "Unknown exit must not be rewritten as an invented clean exit")
    }

    func testRestartRecoveryWithoutVerifiedRuntimePreservesItsRecord() async throws {
        let fixture = try await makeScheduler()
        let record = RecoveryRecord(kind: "restartReconciliation", gameID: GameType.genshinImpact.rawValue,
                                    target: GameBusinessState.launchFailed.rawValue,
                                    phase: "restartReconciliation", detail: "运行时不可验证")
        try await fixture.persistence.updateAppData { data in data.recoveryRecords.append(record) }
        do {
            try await fixture.launchOrchestrator.retryProcessExitRecovery(recordID: record.id)
            XCTFail("Missing runtime cannot prove the old Wine session stopped")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(L10n.text("无法验证现有 Wine 环境，保留游戏会话恢复记录")))
        }
        let pending = await fixture.registry.pendingRecoveryRecords()
        XCTAssertTrue(pending.contains { $0.id == record.id })
    }
}

@MainActor extension MiPlayCoreTests {
    private struct IsolatedSessionsFixture {
        let root: URL
        let support: URL
        let games: [Game]
        let registry: GameRegistry
        let orchestrator: LaunchOrchestrator
        let provider: WineRuntimeProvider
        let store: PersistenceStore
        let serverLog: URL

        func directory(for game: Game) -> URL { root.appendingPathComponent(game.id, isDirectory: true) }

        func cleanup() async {
            for game in games {
                if let snapshot = try? await provider.gameEnvironmentSnapshot(gameID: game.id) {
                    try? FileManager.default.removeItem(at: snapshot.prefix.url.appendingPathComponent("fail-cleanup"))
                }
                await orchestrator.cancelLaunch(gameID: game.id)
                for record in await registry.pendingRecoveryRecords(gameID: game.id)
                    where record.kind == "processExit" || record.kind == "restartReconciliation" {
                    try? await orchestrator.retryProcessExitRecovery(recordID: record.id)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeIsolatedSessionsFixture() async throws -> IsolatedSessionsFixture {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let types: [GameType] = [.genshinImpact, .zenlessZoneZero]
        let games = try types.map { type in
            let directory = root.appendingPathComponent(type.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let executable = directory.appendingPathComponent(type.executableRelativePaths[0])
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            let script = """
            printf '%s' "$$" > "$WINEPREFIX/fixture-game.pid"
            printf '%s' "$WINEPREFIX" > "\(directory.path)/observed-prefix"
            /bin/sleep 0.2
            while [ ! -f "\(directory.path)/finish-game" ]; do /bin/sleep 0.1; done
            exit 0
            """
            try Data(script.utf8).write(to: executable)
            try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
                .write(to: directory.appendingPathComponent("config.ini"))
            return Game(id: type.rawValue, type: type,
                        location: GameLocation(gameID: type.rawValue, bookmarkData: Data(directory.path.utf8),
                                               lastKnownPath: directory.path, resolutionState: .resolvable),
                        state: .installed, version: "1.2.3", lastLaunchDate: nil, solutionApplications: [])
        }
        let resolver = BookmarkResolver(
            resolve: { data in .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false) },
            refresh: { url, _ in Data(url.path.utf8) }, startAccessing: { _ in true }, stopAccessing: { _ in }
        )
        let fileSystem = GameFileSystemRepository(appSupportDirectory: support, bookmarkResolver: resolver)
        let store = PersistenceStore(baseURL: root.appendingPathComponent("data"))
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let process = ProcessManager()
        let pair = try makeFixedWineRuntimePair(appSupport: support)
        // WineForge has no LSFG trigger, so let a test fail bootstrap/registry
        // deterministically after the isolated lease is acquired. Wrap the
        // fixture Wine script so game execution still works.
        let binDirectory = URL(fileURLWithPath: pair.runtime.rootPath).appendingPathComponent("bin")
        let winePath = binDirectory.appendingPathComponent("wine")
        let realWinePath = binDirectory.appendingPathComponent("wine.real")
        try FileManager.default.moveItem(at: winePath, to: realWinePath)
        try Data("""
        #!/bin/sh
        if [ -f "$WINEPREFIX/fail-preparation" ]; then
          case "$1" in
            reg|wineboot) exit 9 ;;
          esac
        fi
        exec "$(dirname "$0")/wine.real" "$@"
        """.utf8).write(to: winePath)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: winePath.path)
        let serverLog = support.appendingPathComponent("server-calls.log")
        let server = URL(fileURLWithPath: pair.runtime.rootPath).appendingPathComponent("bin/wineserver")
        let script = """
        #!/bin/sh
        printf '%s|%s\\n' "$WINEPREFIX" "$1" >> "\(serverLog.path)"
        case "$1" in
          -k)
            if [ -f "$WINEPREFIX/allow-preparation-drain" ]; then
              /bin/rm "$WINEPREFIX/allow-preparation-drain"
            elif [ -f "$WINEPREFIX/fail-cleanup" ]; then
              exit 42
            fi ;;
        esac
        exit 0
        """
        try Data(script.utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        try await store.writeAppData(AppData(games: games, knownBuiltInGameTypes: GameType.allCases.map(\.rawValue),
                                             managedWineRuntime: pair.runtime, sharedWinePrefix: pair.prefix))
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
        let registry = GameRegistry(persistenceStore: store, fileSystemRepository: fileSystem,
                                    stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(), logWriter: logger)
        await registry.initialize()
        let manager = WineVersionManager(networkProvider: NetworkDownloadProvider(), fileSystemRepository: fileSystem,
            persistenceStore: store,
            wineVersionDownloader: WineVersionDownloader(networkProvider: NetworkDownloadProvider(),
                fileSystemRepository: fileSystem, processManager: process, logWriter: logger),
            logWriter: logger, wineRuntimeProvider: provider)
        await manager.initialize()
        var manifests: [GameType: FileIntegrityVerifier.Manifest] = [:]
        for game in games {
            let relative = game.type.executableRelativePaths[0]
            let executable = root.appendingPathComponent(game.type.rawValue).appendingPathComponent(relative)
            manifests[game.type] = .init(gameID: game.id, version: game.version,
                                         files: [relative: try await fileSystem.calculateSHA256(of: executable.path)])
        }
        let validator = PreLaunchValidator(fileSystemRepository: fileSystem,
            systemDetector: SystemEnvironmentDetector { _ in (free: UInt64.max, total: UInt64.max) },
            wineRuntimeProvider: provider, wineVersionManager: manager,
            integrityVerifier: FileIntegrityVerifier(fileSystemRepository: fileSystem, manifests: manifests), gameRegistry: registry)
        let orchestrator = LaunchOrchestrator(preLaunchValidator: validator, wineRuntimeProvider: provider,
            wineVersionManager: manager, processManager: process,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: store, logWriter: logger),
            gameRegistry: registry, fileSystemRepository: fileSystem, logWriter: logger)
        return IsolatedSessionsFixture(root: root, support: support, games: games, registry: registry,
                                       orchestrator: orchestrator, provider: provider, store: store, serverLog: serverLog)
    }

    private func waitForIsolatedFixturePID(prefix: URL) async throws -> pid_t {
        let path = prefix.appendingPathComponent("fixture-game.pid")
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: path, encoding: .utf8), let pid = pid_t(text), pid > 1 { return pid }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "MiPlayTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Synthetic game did not report its process"])
    }

    func testGameLaunchSessionsCoexistAndCancellationTargetsOnlyOneGame() async throws {
        let fixture = try await makeIsolatedSessionsFixture()
        do {
            let first = fixture.games[0], second = fixture.games[1]
            let launchA = await fixture.orchestrator.launch(game: first)
            guard case .success = launchA else { throw NSError(domain: "MiPlayTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "First launch failed: \(launchA)"]) }
            let launchB = await fixture.orchestrator.launch(game: second)
            guard case .success = launchB else { throw NSError(domain: "MiPlayTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Second launch failed: \(launchB)"]) }
            let aValue = try await fixture.provider.gameEnvironmentSnapshot(gameID: first.id)
            let bValue = try await fixture.provider.gameEnvironmentSnapshot(gameID: second.id)
            let a = try XCTUnwrap(aValue), b = try XCTUnwrap(bValue)
            XCTAssertNotEqual(a.prefix.url, b.prefix.url)
            XCTAssertNotEqual(a.runtime.rootURL, b.runtime.rootURL)
            let pidA = try await waitForIsolatedFixturePID(prefix: a.prefix.url)
            let pidB = try await waitForIsolatedFixturePID(prefix: b.prefix.url)
            XCTAssertEqual(kill(pidA, 0), 0)
            XCTAssertEqual(kill(pidB, 0), 0)
            let beforeCancellation = try String(contentsOf: fixture.serverLog, encoding: .utf8)
                .split(separator: "\n").filter { $0 == b.prefix.url.path + "|-k" }.count
            let duplicate = await fixture.orchestrator.launch(game: first)
            guard case .failure(.gameAlreadyRunning) = duplicate else { XCTFail("Same game must remain exclusive: \(duplicate)"); await fixture.cleanup(); return }
            await fixture.orchestrator.cancelLaunch()
            XCTAssertEqual(kill(pidA, 0), 0, "An ambiguous legacy cancel must not pick an arbitrary game")
            XCTAssertEqual(kill(pidB, 0), 0)

            await fixture.orchestrator.cancelLaunch(gameID: first.id)
            XCTAssertNotEqual(kill(pidA, 0), 0)
            XCTAssertEqual(kill(pidB, 0), 0, "Cancelling A must leave B's process alive")
            let stillRunning = await fixture.registry.getGame(by: second.id)?.state
            XCTAssertEqual(stillRunning, .running)
            let heldB = try String(contentsOf: fixture.serverLog, encoding: .utf8)
            XCTAssertEqual(heldB.split(separator: "\n").filter { $0 == b.prefix.url.path + "|-k" }.count,
                           beforeCancellation, "A's cleanup must never invoke B's wineserver")
            let baseDLL = fixture.support.appendingPathComponent("WineVersions/\(WineVersionManager.fixedRuntimeTag)/lib/wine/x86_64-windows/d3d11.dll")
            XCTAssertEqual(try String(contentsOf: baseDLL, encoding: .utf8), "wine-builtin-fixture-d3d11.dll")
            let recorded = try await fixture.store.readAppData()
            XCTAssertEqual(recorded.wineLaunchScopes[first.id], "perGame")
            XCTAssertEqual(recorded.wineLaunchScopes[second.id], "perGame")
        } catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    func testPerGameExitRecoveryAllowsAnotherGameAndDoesNotStopIt() async throws {
        let fixture = try await makeIsolatedSessionsFixture()
        do {
            let first = fixture.games[0], second = fixture.games[1]
            let launchA = await fixture.orchestrator.launch(game: first)
            guard case .success = launchA else { throw NSError(domain: "MiPlayTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "First launch failed: \(launchA)"]) }
            let aValue = try await fixture.provider.gameEnvironmentSnapshot(gameID: first.id)
            let a = try XCTUnwrap(aValue)
            try Data().write(to: a.prefix.url.appendingPathComponent("fail-cleanup"))
            try Data().write(to: fixture.directory(for: first).appendingPathComponent("finish-game"))
            let pending = try await waitForPendingProcessExitRecord(registry: fixture.registry, gameID: first.id)
            let recovery = try XCTUnwrap(pending)
            XCTAssertEqual(recovery.payload["wineEnvironmentScope"], "perGame")

            let launchB = await fixture.orchestrator.launch(game: second)
            guard case .success = launchB else { throw NSError(domain: "MiPlayTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Another game's recovery blocked B: \(launchB)"]) }
            let bValue = try await fixture.provider.gameEnvironmentSnapshot(gameID: second.id)
            let b = try XCTUnwrap(bValue)
            let pidB = try await waitForIsolatedFixturePID(prefix: b.prefix.url)
            let beforeRecovery = try String(contentsOf: fixture.serverLog, encoding: .utf8)
                .split(separator: "\n").filter { $0 == b.prefix.url.path + "|-k" }.count
            try FileManager.default.removeItem(at: a.prefix.url.appendingPathComponent("fail-cleanup"))
            try await fixture.orchestrator.retryProcessExitRecovery(recordID: recovery.id)
            XCTAssertEqual(kill(pidB, 0), 0)
            let stateB = await fixture.registry.getGame(by: second.id)?.state
            XCTAssertEqual(stateB, .running)
            let pendingAfter = await fixture.registry.pendingRecoveryRecords(gameID: first.id)
            XCTAssertFalse(pendingAfter.contains { $0.id == recovery.id })
            let serverCalls = try String(contentsOf: fixture.serverLog, encoding: .utf8)
            XCTAssertEqual(serverCalls.split(separator: "\n").filter { $0 == b.prefix.url.path + "|-k" }.count,
                           beforeRecovery)
        } catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    func testPreparationCleanupFailureKeepsGameLeaseAndHasScopedRecovery() async throws {
        let fixture = try await makeIsolatedSessionsFixture()
        do {
            let first = fixture.games[0], second = fixture.games[1]
            let source = ManagedWineRuntime(tagName: WineVersionManager.fixedRuntimeTag,
                rootURL: fixture.support.appendingPathComponent("WineVersions/\(WineVersionManager.fixedRuntimeTag)"))
            let seeded = try await fixture.provider.acquireGameEnvironment(gameID: first.id, runtime: source)
            try Data().write(to: seeded.prefix.url.appendingPathComponent("fail-cleanup"))
            // WineForge does not support LSFG, so trigger the preparation
            // failure directly: wineboot/reg fail while the isolated lease is held.
            try Data().write(to: seeded.prefix.url.appendingPathComponent("fail-preparation"))
            try await fixture.provider.releaseGamePrefixLease(seeded.lease)
            let failed = await fixture.orchestrator.launch(game: first)
            guard case .failure(.recoveryRequired) = failed else {
                XCTFail("Preparation cleanup must expose recovery: \(failed)"); await fixture.cleanup(); return
            }
            let records = await fixture.registry.pendingRecoveryRecords(gameID: first.id)
            let record = try XCTUnwrap(records.first { $0.phase == "preparationCleanup" })
            XCTAssertEqual(record.payload["gameProcessStarted"], "false")
            XCTAssertEqual(record.payload["wineEnvironmentScope"], "perGame")
            XCTAssertFalse(FileManager.default.fileExists(atPath: seeded.prefix.url.appendingPathComponent("fixture-game.pid").path))
            let retryLaunch = await fixture.orchestrator.launch(game: first)
            guard case .failure(.recoveryRequired) = retryLaunch else {
                XCTFail("Unreleased preparation lease must not be overwritten: \(retryLaunch)"); await fixture.cleanup(); return
            }
            let launchB = await fixture.orchestrator.launch(game: second)
            guard case .success = launchB else {
                XCTFail("A's preparation recovery must not block B: \(launchB)"); await fixture.cleanup(); return
            }
            let bValue = try await fixture.provider.gameEnvironmentSnapshot(gameID: second.id)
            let b = try XCTUnwrap(bValue)
            let pidB = try await waitForIsolatedFixturePID(prefix: b.prefix.url)
            try FileManager.default.removeItem(at: seeded.prefix.url.appendingPathComponent("fail-cleanup"))
            try await fixture.orchestrator.retryProcessExitRecovery(recordID: record.id)
            let after = await fixture.registry.pendingRecoveryRecords(gameID: first.id)
            XCTAssertFalse(after.contains { $0.id == record.id })
            let stateA = await fixture.registry.getGame(by: first.id)?.state
            XCTAssertEqual(stateA, .installed)
            XCTAssertEqual(kill(pidB, 0), 0)
        } catch {
            await fixture.cleanup()
            throw error
        }
        await fixture.cleanup()
    }

    func testRecoveryScopeDistinguishesLegacySharedFromIsolatedGames() {
        for kind in ["processExit", "restartReconciliation", "persistenceRecovery"] {
            let legacy = RecoveryRecord(kind: kind, gameID: "A", phase: "test", detail: "legacy")
            let isolated = RecoveryRecord(kind: kind, gameID: "A", phase: "test", detail: "isolated",
                                          payload: ["wineEnvironmentScope": "perGame"])
            XCTAssertTrue(LaunchOrchestrator.recoveryBlocksLaunch(legacy, gameID: "B"))
            XCTAssertTrue(LaunchOrchestrator.recoveryBlocksLaunch(isolated, gameID: "A"))
            XCTAssertFalse(LaunchOrchestrator.recoveryBlocksLaunch(isolated, gameID: "B"))
        }
    }
}
