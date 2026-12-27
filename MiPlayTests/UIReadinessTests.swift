// Source: Implementation maintenance split -> UI state and accessibility contracts
import Combine
import SwiftUI
import XCTest
@testable import MiPlay

@MainActor private final class ScreenshotDirectoryOpenProbe {
    var urls: [URL] = []
}

@MainActor extension MiPlayCoreTests {
    func testFirstWineSetupFetchesOnlyCurrentBackgroundAfterConsentAndReportsRealTransfer() async throws {
        let metadata = Self.backgroundResponseJSON(groupIDs: ["first-home"])
        // A valid WebP followed by an ancillary RIFF chunk. A larger, paced file
        // lets URLSession deliver intermediate byte counts before native decode.
        var asset = Self.backgroundWebPFixture
        if !asset.count.isMultiple(of: 2) { asset.append(0) }
        let padding = Data(repeating: 0, count: 256 * 1024)
        asset.append(contentsOf: "JUNK".utf8)
        withUnsafeBytes(of: UInt32(padding.count).littleEndian) { asset.append(contentsOf: $0) }
        asset.append(padding)
        let riffSize = UInt32(asset.count - 8).littleEndian
        withUnsafeBytes(of: riffSize) { asset.replaceSubrange(4..<8, with: $0) }
        let file = asset
        MockURLProtocol.configure { request in
            if request.url?.path.contains("getAllGameBasicInfo") == true { return .init(data: metadata) }
            if request.url?.lastPathComponent == "first-home.webp" { return .init(data: file, chunkDelay: 0.035) }
            return .init(data: Data(), statusCode: 404)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let network = NetworkDownloadProvider(session: URLSession(configuration: configuration))
        let fixture = try await makeScheduler(networkProvider: network)
        let model = firstRunMediaLibrary(fixture)
        XCTAssertEqual(model.firstRunMediaState, .waiting)
        await model.retryFirstRunMedia()
        let beforeConsent = await fixture.scheduler.allTaskSnapshots()
        XCTAssertFalse(beforeConsent.contains { $0.type == .backgroundMediaLoad })
        XCTAssertNil(model.backgroundMedia[.genshinImpact])

        let firstWindow = Task { await model.initialize(forFirstLaunch: true) }
        firstWindow.cancel()
        async let secondWindow: Void = model.initialize(forFirstLaunch: true)
        await firstWindow.value
        await secondWindow
        try await waitForFirstMedia(model) { state in
            guard case .working(let progress) = state, let fraction = progress.fraction else { return false }
            return fraction > 0 && fraction < 1 && progress.transfer?.amount != nil
        }
        try await waitForFirstMedia(model) { $0 == .ready }
        let path = try XCTUnwrap(model.backgroundMedia[.genshinImpact]?.imagePath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), file)
        await model.refreshUpdatesOnActivation(now: .now.advanced(by: .seconds(360)))
        let tasks = await fixture.scheduler.allTaskSnapshots()
        XCTAssertFalse(tasks.contains { $0.type == .versionCheck })
        XCTAssertEqual(tasks.filter { $0.type == .backgroundMediaLoad }.compactMap(\.gameId), [GameType.genshinImpact.rawValue])

        let current = fixture.backgroundMediaService
        let coldMedia = BackgroundMediaService(mediaTranscoder: current.mediaTranscoder, mediaCacheManager: current.mediaCacheManager,
                                              networkProvider: network, persistenceStore: fixture.persistence, logWriter: fixture.logger)
        MockURLProtocol.configure { _ in .init(data: Data(), statusCode: 503) }
        let reopened = firstRunMediaLibrary(fixture, media: coldMedia)
        await reopened.initialize(forFirstLaunch: true)
        try await waitForFirstMedia(reopened) { $0 == .ready }
        XCTAssertEqual(reopened.backgroundMedia[.genshinImpact]?.imagePath, path)
        let afterReopen = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .backgroundMediaLoad }
        XCTAssertEqual(afterReopen.count, 1)
    }

    func testFirstWineSetupRestoresBackgroundFailureAndRetriesWithoutRestartingWine() async throws {
        let network = try makeMockNetwork(response: Data(), statusCode: 503)
        let fixture = try await makeScheduler(networkProvider: network)
        let model = firstRunMediaLibrary(fixture)
        await model.initialize(forFirstLaunch: true)
        let failed: (FirstRunMediaState) -> Bool = { if case .failed(let message) = $0 { return !message.isEmpty }; return false }
        try await waitForFirstMedia(model, until: failed)
        XCTAssertNil(model.backgroundMedia[.genshinImpact])

        let restarted = try await makeScheduler(store: fixture.persistence, networkProvider: network)
        let reopened = firstRunMediaLibrary(restarted)
        await reopened.initialize(forFirstLaunch: true)
        try await waitForFirstMedia(reopened, until: failed)
        let beforeRetry = await restarted.scheduler.allTaskSnapshots().filter { $0.type == .backgroundMediaLoad }
        XCTAssertEqual(beforeRetry.count, 1)
        let metadata = Self.backgroundResponseJSON(groupIDs: ["retry"])
        MockURLProtocol.configure { request in
            if request.url?.path.contains("getAllGameBasicInfo") == true { return .init(data: metadata) }
            return .init(data: Self.backgroundWebPFixture)
        }
        async let secondRetry: Void = reopened.retryFirstRunMedia()
        await reopened.retryFirstRunMedia()
        await secondRetry
        try await waitForFirstMedia(reopened) { $0 == .ready }
        let afterRetry = await restarted.scheduler.allTaskSnapshots().filter { $0.type == .backgroundMediaLoad }
        XCTAssertEqual(afterRetry.map(\.state), [.failed, .completed])
    }

    private func firstRunMediaLibrary(_ fixture: SchedulerFixture, media: BackgroundMediaService? = nil) -> LibraryViewModel {
        LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                         backgroundMediaService: media ?? fixture.backgroundMediaService, persistenceStore: fixture.persistence,
                         taskScheduler: fixture.scheduler, logWriter: fixture.logger)
    }

    private func waitForFirstMedia(_ model: LibraryViewModel, until satisfied: (FirstRunMediaState) -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !satisfied(model.firstRunMediaState) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(satisfied(model.firstRunMediaState), "Actual media state: \(model.firstRunMediaState)")
    }

    func testScreenshotDirectoryUsesResolvedBookmarkAndKeepsScopeUntilFinderOpens() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let screenshots = directory.appendingPathComponent("ScreenShot", isDirectory: true)
        try FileManager.default.createDirectory(at: screenshots, withIntermediateDirectories: false)
        var game = gameForDownloadPresentation()
        game.location?.bookmarkData = Data([1])
        game.location?.lastKnownPath = "/old-display-only-installation"
        let fixture = try await makeScheduler(games: [game])
        let counts = LockedBookmarkCounters()
        let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) },
            refresh: { _, _ in counts.incrementRefresh(); return Data([2]) },
            startAccessing: { _ in counts.incrementStart(); return true },
            stopAccessing: { _ in counts.incrementStop() }
        ))
        let opened = ScreenshotDirectoryOpenProbe()
        let model = screenshotSettingsModel(fixture: fixture, repository: repository) { url in
            XCTAssertEqual(counts.snapshot().0, 1)
            XCTAssertEqual(counts.snapshot().1, 0, "The scope must outlive dispatch to Finder")
            opened.urls.append(url)
            return true
        }
        await model.openGameScreenshotDirectory(for: game.id)
        XCTAssertEqual(opened.urls, [screenshots])
        XCTAssertNil(model.errorMessage)
        let saved = try await fixture.persistence.readAppData().games.first(where: { $0.id == game.id })
        XCTAssertEqual(saved?.location?.lastKnownPath, directory.path)
        XCTAssertEqual(saved?.location?.bookmarkData, Data([2]))
        XCTAssertEqual(counts.snapshot().0, 1)
        XCTAssertEqual(counts.snapshot().1, 1)
        XCTAssertEqual(counts.snapshot().2, 1)
    }

    func testScreenshotDirectoryMissingFileAndFinderFailuresAreReportedWithoutCreatingFolders() async throws {
        for kind in ["missing", "file", "finderFailure"] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let screenshots = directory.appendingPathComponent("ScreenShot", isDirectory: true)
            if kind == "file" { try Data("not a folder".utf8).write(to: screenshots) }
            if kind == "finderFailure" { try FileManager.default.createDirectory(at: screenshots, withIntermediateDirectories: false) }
            var game = gameForDownloadPresentation()
            game.location?.bookmarkData = Data([1])
            game.location?.lastKnownPath = directory.path
            let fixture = try await makeScheduler(games: [game])
            let counts = LockedBookmarkCounters()
            let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
                resolve: { _ in .init(url: directory, isStale: false) }, refresh: { _, _ in Data([2]) },
                startAccessing: { _ in counts.incrementStart(); return true },
                stopAccessing: { _ in counts.incrementStop() }
            ))
            let opened = ScreenshotDirectoryOpenProbe()
            let model = screenshotSettingsModel(fixture: fixture, repository: repository) { url in
                opened.urls.append(url)
                return false
            }
            var toasts: [ToastMessage] = []
            let observation = model.toastCenter.messages.sink { toasts.append($0) }
            await model.openGameScreenshotDirectory(for: game.id)
            observation.cancel()
            switch kind {
            case "missing":
                XCTAssertNil(model.errorMessage)
                XCTAssertEqual(toasts.map(\.title), [L10n.text("截图目录尚未生成，请先在游戏内保存截图。")])
                XCTAssertFalse(FileManager.default.fileExists(atPath: screenshots.path))
                XCTAssertTrue(opened.urls.isEmpty)
            case "file":
                XCTAssertEqual(model.errorMessage, L10n.text("无法打开截图目录：%@ 路径不是文件夹。", "ScreenShot"))
                XCTAssertTrue(toasts.isEmpty)
                XCTAssertTrue(opened.urls.isEmpty)
            default:
                XCTAssertNil(model.errorMessage)
                XCTAssertEqual(toasts.map(\.title), [L10n.text("无法在访达中打开截图目录，请稍后重试。")])
                XCTAssertEqual(opened.urls, [screenshots])
            }
            XCTAssertEqual(counts.snapshot().0, 1)
            XCTAssertEqual(counts.snapshot().1, 1)
        }
    }

    func testScreenshotDirectoryRejectsRevokedAuthorizationAndCancellationWithoutOpeningFinder() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("ScreenShot"), withIntermediateDirectories: false)
        var game = gameForDownloadPresentation()
        game.location?.bookmarkData = Data([1])
        game.location?.lastKnownPath = directory.path
        let fixture = try await makeScheduler(games: [game])
        let counts = LockedBookmarkCounters()
        let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) }, refresh: { _, _ in Data([2]) },
            startAccessing: { _ in counts.incrementStart(); return false },
            stopAccessing: { _ in counts.incrementStop() }
        ))
        let opened = ScreenshotDirectoryOpenProbe()
        let model = screenshotSettingsModel(fixture: fixture, repository: repository) { url in
            opened.urls.append(url)
            return true
        }
        await model.openGameScreenshotDirectory(for: game.id)
        let denied = GameFileSystemRepository.FileError.securityScopeDenied(directory.path)
        XCTAssertEqual(model.errorMessage, L10n.text("无法打开截图目录：%@", denied.localizedDescription))
        XCTAssertEqual(counts.snapshot().0, 1)
        XCTAssertEqual(counts.snapshot().1, 0)
        XCTAssertTrue(opened.urls.isEmpty)
        model.clearError()
        let cancelled = Task { @MainActor in await model.openGameScreenshotDirectory(for: game.id) }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(counts.snapshot().0, 1)
        XCTAssertTrue(opened.urls.isEmpty)
        await model.openGameScreenshotDirectory(for: "not-located")
        XCTAssertEqual(model.errorMessage, L10n.text("游戏尚未定位，请先定位游戏后再打开截图目录。"))
        XCTAssertTrue(opened.urls.isEmpty)
    }

    private func screenshotSettingsModel(
        fixture: SchedulerFixture, repository: GameFileSystemRepository,
        opener: @escaping @MainActor @Sendable (URL) -> Bool
    ) -> SettingsViewModel {
        SettingsViewModel(systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
                          gameRegistry: fixture.registry, fileSystemRepository: repository, taskScheduler: fixture.scheduler,
                          performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger),
                          screenshotDirectoryOpener: opener)
    }

    func testGameRailMarkerUsesDestinationInkBeforeMovingAndKeepsDragAlignment() throws {
        let image = BackgroundContrastImage(width: 2, height: 2, rgba: [
            255, 255, 255, 255, 255, 255, 255, 255,
            0, 0, 0, 255, 0, 0, 0, 255
        ])
        let background = BackgroundContrastContext(snapshot: BackgroundContrastSnapshot(image: image, theme: nil),
                                                   viewport: CGSize(width: 300, height: 300))
        let rail = CGRect(x: 30, y: 0, width: 76, height: 306)
        let before = GameRailMarkerPlacement(railFrame: rail, slotIndex: 0)
        let after = GameRailMarkerPlacement(railFrame: rail, slotIndex: 2)
        XCTAssertEqual(before.samplingFrame, CGRect(x: 31, y: 32, width: 3, height: 20))
        XCTAssertEqual(after.samplingFrame, CGRect(x: 31, y: 184, width: 3, height: 20))
        XCTAssertFalse(GameSelectionMarkerStyle(background: background, frame: before.samplingFrame).palette.usesLightText)
        XCTAssertTrue(GameSelectionMarkerStyle(background: background, frame: after.samplingFrame).palette.usesLightText,
                      "The destination ink is available in the same update, without observing the moved marker")
        var drag = try XCTUnwrap(GameRailDragSession(type: .genshinImpact, order: GameType.allCases))
        drag.update(translation: CGSize(width: 7, height: 150))
        let dragged = GameRailMarkerPlacement(railFrame: rail,
                                              slotIndex: try XCTUnwrap(drag.order.firstIndex(of: .genshinImpact)),
                                              dragOffset: drag.offset)
        XCTAssertEqual(dragged.samplingFrame.minX, before.samplingFrame.minX + 7)
        XCTAssertEqual(dragged.samplingFrame.minY, before.samplingFrame.minY + 150)
        let narrowRail = GameRailMarkerPlacement(railFrame: CGRect(x: 36, y: 0, width: 64, height: 306), slotIndex: 0)
        XCTAssertEqual(narrowRail.samplingFrame, before.samplingFrame)
    }

    func testBackgroundContrastLibrarySwitchesWarmGamesWithoutFallbackAndBoundsHistory() throws {
        let a = BackgroundMedia(imagePath: "/a.webp"), b = BackgroundMedia(imagePath: "/b.webp", themePath: "/theme.webp")
        let c = BackgroundMedia(imagePath: "/c.webp")
        let ka = try XCTUnwrap(BackgroundContrastMediaKey(a)), kb = try XCTUnwrap(BackgroundContrastMediaKey(b))
        let kc = try XCTUnwrap(BackgroundContrastMediaKey(c))
        let dark = BackgroundContrastSnapshot(image: BackgroundContrastImage(width: 1, height: 1, rgba: [0, 0, 0, 255]), theme: nil)
        let light = BackgroundContrastSnapshot(image: BackgroundContrastImage(width: 1, height: 1, rgba: [255, 255, 255, 255]), theme: nil)
        var library = BackgroundContrastLibrary(capacity: 2)
        library.insert(dark, for: ka)
        library.insert(light, for: kb)
        XCTAssertEqual(library.snapshot(for: ka), dark)
        XCTAssertEqual(library.snapshot(for: kb), light)
        XCTAssertEqual(BackgroundContrastMediaKey.preloadOrder(selected: b, available: [c, a, b, a]), [kb, ka, kc])
        XCTAssertEqual(BackgroundContrastMediaKey.preloadOrder(selected: b, available: [a, b, c]), [kb, ka, kc])
        library.insert(light, for: ka)
        XCTAssertEqual(library.snapshot(for: ka), light, "Background refresh replaces the cached colors")
        library.insert(dark, for: kc)
        XCTAssertEqual(library.count, 2)
        XCTAssertNil(library.snapshot(for: kb))
        library.remove(ka)
        XCTAssertNil(library.snapshot(for: ka))
    }

    func testGameRailDragKeepsPointerAlignedWhenCrossingAndReversingSlots() throws {
        let order = GameType.allCases
        var drag = try XCTUnwrap(GameRailDragSession(type: .genshinImpact, order: order))
        drag.update(translation: CGSize(width: 7, height: 37))
        XCTAssertEqual(drag.order, order)
        drag.update(translation: CGSize(width: 7, height: 45))
        XCTAssertEqual(drag.order, [.honkaiStarRail, .genshinImpact, .zenlessZoneZero, .petitPlanet])
        XCTAssertEqual(drag.offset.width, 7)
        XCTAssertEqual(GameRailDragSession.stride + drag.offset.height, 45)
        drag.update(translation: CGSize(width: -4, height: 150))
        XCTAssertEqual(drag.order, [.honkaiStarRail, .zenlessZoneZero, .genshinImpact, .petitPlanet])
        XCTAssertEqual(2 * GameRailDragSession.stride + drag.offset.height, 150)
        drag.update(translation: .zero)
        XCTAssertEqual(drag.order, order, "Returning to the start must undo the local preview")
        XCTAssertEqual(drag.offset, .zero)
        XCTAssertEqual(drag.originalOrder, order, "Previewing a drag must not commit a new order")
    }

    func testGameRailDragClampsLargeMovesAndExcludesSettingsAndOutsideDrops() throws {
        let order = GameType.allCases
        var drag = try XCTUnwrap(GameRailDragSession(type: .petitPlanet, order: order))
        drag.update(translation: CGSize(width: 0, height: -1000))
        XCTAssertEqual(drag.order, [.petitPlanet, .genshinImpact, .honkaiStarRail, .zenlessZoneZero])
        drag.update(translation: CGSize(width: 0, height: 1000))
        XCTAssertEqual(drag.order, order)
        let lastValid = drag
        drag.update(translation: CGSize(width: CGFloat.infinity, height: CGFloat.nan))
        XCTAssertEqual(drag, lastValid)
        XCTAssertTrue(drag.acceptsDrop(at: CGPoint(x: 32, y: 42)))
        XCTAssertTrue(drag.acceptsDrop(at: CGPoint(x: 32, y: 194)))
        XCTAssertTrue(drag.acceptsDrop(at: CGPoint(x: 32, y: 258)))
        XCTAssertFalse(drag.acceptsDrop(at: CGPoint(x: 32, y: 334)), "Settings stays fixed below the game slots")
        XCTAssertFalse(drag.acceptsDrop(at: CGPoint(x: 130, y: 118)))
        XCTAssertFalse(drag.acceptsDrop(at: CGPoint(x: 32, y: -20)))
        XCTAssertFalse(drag.acceptsDrop(at: CGPoint(x: CGFloat.nan, y: 42)))
    }

    func testLaunchProgressAndCancellationTargetFollowSelectedGame() async throws {
        let a = gameForDownloadPresentation()
        let b = gameForDownloadPresentation(type: .zenlessZoneZero)
        let fixture = try await makeScheduler(games: [a, b])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        await model.refreshGames()
        model.selectGame(id: a.id)
        var taskA = ScheduledTask(type: .gameLaunch, gameId: a.id)
        taskA.state = .running
        taskA.phaseDescription = "A 正在准备"
        await model.project(taskA)
        XCTAssertEqual(model.activeTaskId, taskA.id)
        XCTAssertEqual(model.launchProgress?.phase, "A 正在准备")

        model.selectGame(id: b.id)
        XCTAssertNil(model.activeTaskId)
        XCTAssertNil(model.launchProgress)
        var taskB = ScheduledTask(type: .gameLaunch, gameId: b.id)
        taskB.state = .running
        taskB.phaseDescription = "B 正在准备"
        await model.project(taskB)
        taskA.phaseDescription = "A 已确认进程"
        await model.project(taskA)
        XCTAssertEqual(model.activeTaskId, taskB.id)
        XCTAssertEqual(model.launchProgress?.phase, "B 正在准备")

        taskA.state = .completed
        taskA.outcome = "runningConfirmed"
        await model.project(taskA)
        XCTAssertEqual(model.launchProgress?.phase, "B 正在准备")
        model.selectGame(id: a.id)
        XCTAssertNil(model.launchProgress)
        model.selectGame(id: b.id)
        XCTAssertEqual(model.activeTaskId, taskB.id)
    }

    func testLaunchHistoryStaysQuietAndUnexpectedExitShowsOneShortNotice() async throws {
        var game = gameForDownloadPresentation()
        game.lastLaunchFailure = "Previous session"
        let fixture = try await makeScheduler(games: [game])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        var notices: [ToastMessage] = []
        let observation = model.toastCenter.messages.sink { notices.append($0) }
        defer { observation.cancel() }
        await model.initialize()
        for task in await fixture.scheduler.allTaskSnapshots() where task.type == .versionCheck {
            _ = try await waitForTask(task.id, scheduler: fixture.scheduler)
        }
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(model.primaryButtonState.action, .launch)

        func waitForFailure(_ expected: String) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while model.selectedGame?.lastLaunchFailure != expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.selectedGame?.lastLaunchFailure, expected)
        }

        try await fixture.registry.recordLaunchFailure(id: game.id, detail: "Preflight error")
        try await waitForFailure("Preflight error")
        XCTAssertTrue(notices.isEmpty)
        XCTAssertNil(model.errorMessage)

        let exitCode: Int32 = 5
        let failure = GameExitDiagnostic.summary(statusCode: exitCode, terminatedBySignal: false, output: "")
        try await fixture.registry.transitionGame(id: game.id, to: .launching)
        try await fixture.registry.recordLaunchConfirmed(id: game.id, date: Date())
        try await fixture.registry.commitProcessExit(gameID: game.id, processID: UUID(), statusCode: exitCode,
                                                     terminatedBySignal: false)
        try await waitForFailure(failure)
        XCTAssertEqual(notices.map(\.title), [L10n.text("游戏意外退出")])
        XCTAssertEqual(notices.map(\.detail), ["\(game.type.displayName)\n\(failure)"])
        XCTAssertNil(model.errorMessage)

        try await fixture.registry.transitionGame(id: game.id, to: .launching)
        try await fixture.registry.recordLaunchConfirmed(id: game.id, date: Date())
        try await fixture.registry.commitProcessExit(gameID: game.id, processID: UUID(), statusCode: SIGKILL,
                                                     terminatedBySignal: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while (model.selectedGame?.state != .installed || model.selectedGame?.lastLaunchFailure != nil),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(notices.count, 1)
        XCTAssertNil(model.errorMessage)
    }

    func testLaunchNoticesFollowTheirGameAndDoNotReplayOlderTasks() async throws {
        let first = gameForDownloadPresentation()
        let second = gameForDownloadPresentation(type: .zenlessZoneZero)
        let fixture = try await makeScheduler(games: [first, second])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        var notices: [ToastMessage] = []
        let observation = model.toastCenter.messages.sink { notices.append($0) }
        defer { observation.cancel() }
        await model.initialize()
        model.selectGame(id: second.id)
        try await fixture.registry.recordLaunchFailure(id: first.id, detail: "Directory access expired",
                                                      recoveryKind: .directoryAuthorization)
        let start = Date()
        var attempt = ScheduledTask(type: .gameLaunch, gameId: first.id, createdAt: start)
        attempt.state = .failed
        attempt.startedAt = start
        attempt.error = "Directory access expired"
        attempt.outcome = LaunchRecoveryKind.directoryAuthorization.rawValue
        await model.project(attempt)
        XCTAssertEqual(model.primaryButtonState.action, .launch)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(notices.map(\.title), [L10n.text("游戏目录权限未确认")])
        XCTAssertEqual(notices.map(\.detail), ["\(first.type.displayName)\nDirectory access expired"])

        model.selectGame(id: first.id)
        XCTAssertEqual(model.primaryButtonState.action, .reauthorizeDirectory)

        var stale = ScheduledTask(type: .gameLaunch, gameId: first.id, createdAt: start.addingTimeInterval(-1))
        stale.state = .failed
        stale.error = "Older launch failure"
        stale.outcome = LaunchRecoveryKind.process.rawValue
        await model.project(stale)
        await model.project(attempt)
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(model.primaryButtonState.action, .reauthorizeDirectory)
        XCTAssertNil(model.errorMessage)
    }

    func testAutomaticFileRepairShowsProgressOnceAndReturnsToPlay() async throws {
        let game = gameForDownloadPresentation()
        let fixture = try await makeScheduler(games: [game])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        var notices: [ToastMessage] = []
        let observation = model.toastCenter.messages.sink { notices.append($0) }
        defer { observation.cancel() }
        await model.initialize()
        var task = ScheduledTask(type: .gameLaunch, gameId: game.id)
        task.state = .running
        task.phaseDescription = "正在修复游戏文件"
        task.progress = 0.4
        await model.project(task)
        XCTAssertEqual(model.primaryButtonState.label, L10n.text("恢复中"))
        XCTAssertEqual(model.primaryOperationProgress?.title, L10n.text("正在修复游戏文件"))
        let percentage = 0.4.formatted(.percent.precision(.fractionLength(0)).locale(L10n.locale))
        XCTAssertEqual(model.primaryDetail, "\(L10n.text("正在修复游戏文件")) · \(percentage)")
        XCTAssertTrue(notices.isEmpty)

        task.state = .completed
        task.outcome = "filesRepaired"
        task.revision += 1
        await model.project(task)
        await model.project(task)
        XCTAssertEqual(model.primaryButtonState.action, .launch)
        XCTAssertNil(model.launchProgress)
        XCTAssertEqual(notices.map(\.title), [L10n.text("游戏文件已修复")])
        XCTAssertNil(model.errorMessage)
        let launched = await fixture.registry.getGame(by: game.id)
        XCTAssertNil(launched?.lastLaunchDate)
    }

    func testLaunchEnvironmentScopeSurvivesRestartAndLegacyDefaultsStayShared() async throws {
        let a = gameForDownloadPresentation()
        let b = gameForDownloadPresentation(type: .zenlessZoneZero)
        let fixture = try await makeScheduler(games: [a, b])
        try await fixture.registry.transitionGame(id: a.id, to: .launching, environmentScope: "perGame")
        try await fixture.registry.transitionGame(id: b.id, to: .launching)
        let committed = try await fixture.persistence.readAppData()
        XCTAssertEqual(committed.wineLaunchScopes[a.id], "perGame")
        XCTAssertNil(committed.wineLaunchScopes[b.id])
        await fixture.registry.initialize()
        let records = await fixture.registry.pendingRecoveryRecords()
        XCTAssertEqual(records.first(where: { $0.gameID == a.id })?.payload["wineEnvironmentScope"], "perGame")
        XCTAssertNil(records.first(where: { $0.gameID == b.id })?.payload["wineEnvironmentScope"])
        let exit = try await fixture.registry.recordProcessExitRecovery(
            gameID: a.id, processID: UUID(), statusCode: 0, terminatedBySignal: false,
            detail: "prefix cleanup pending", environmentScope: "perGame"
        )
        XCTAssertEqual(exit.payload["wineEnvironmentScope"], "perGame")
        let legacy = try JSONDecoder().decode(AppData.self, from: Data("{\"schemaVersion\":4}".utf8))
        XCTAssertTrue(legacy.wineLaunchScopes.isEmpty)
    }

    func testPredownloadDiscoveryAndSubmissionKeepRunningGameState() async throws {
        let game = gameForDownloadPresentation()
        let fixture = try await makeScheduler(games: [game])
        try await fixture.registry.transitionGame(id: game.id, to: .launching)
        try await fixture.registry.transitionGame(id: game.id, to: .running)
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { type, sourceVersion in
            type == .genshinImpact && sourceVersion == "1.0.0" ? "2.0.0" : nil
        })
        await model.refreshGames()
        await model.refreshPredownloadAvailability(for: .genshinImpact)
        XCTAssertEqual(model.gamePredownloadVersions[game.id], "2.0.0")
        XCTAssertTrue(model.canStartPredownload(for: game.id))
        await model.startPredownload(for: game.id)
        let tasks = await fixture.scheduler.allTaskSnapshots()
        let task = try XCTUnwrap(tasks.first { $0.type == .gamePredownload })
        XCTAssertEqual(task.context["predownloadVersion"], "2.0.0")
        let snapshot = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(snapshot?.state, .running)
        XCTAssertEqual(snapshot?.version, "1.0.0")
        var running = game
        running.state = .running
        XCTAssertTrue(GameDownloadPresentation.canPredownload(running))
        var interrupted = task
        interrupted.state = .failed
        XCTAssertTrue(GameDownloadPresentation.canResume(interrupted, for: running))
    }

    func testPredownloadHistoryIsBoundToTheSelectedDirectory() throws {
        var game = gameForDownloadPresentation()
        let bookmark = try XCTUnwrap(game.location?.bookmarkData)
        let path = try XCTUnwrap(game.location?.lastKnownPath)
        var task = ScheduledTask(type: .gamePredownload, gameId: game.id, context: [
            "predownloadVersion": "2.0.0", "predownloadLocationPath": path,
            "predownloadLocationBookmark": bookmark.base64EncodedString()
        ])
        task.state = .completed
        task.outcome = "gamePredownloaded"
        XCTAssertTrue(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.location?.lastKnownPath = "/other-game-directory"
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        task.state = .failed
        game.location?.bookmarkData = Data("different-bookmark".utf8)
        XCTAssertFalse(GameDownloadPresentation.canResume(task, for: game))
    }

    func testPredownloadResumeKeepsLastKnownOfferOnErrorButRejectsObsoleteTargets() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bookmark = Data([1])
        var game = gameForDownloadPresentation()
        game.location?.bookmarkData = bookmark
        game.location?.lastKnownPath = directory.path
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) },
            refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        let probe = PredownloadOfferProbe()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { type, _ in try await probe.lookup(type) })
        await model.refreshGames()
        var paused = ScheduledTask(type: .gamePredownload, gameId: game.id, context: [
            "predownloadVersion": "2.0.0", "predownloadLocationBookmark": bookmark.base64EncodedString(),
            "predownloadLocationPath": directory.path
        ])
        paused.state = .cancelled
        await model.projectGameDownload(paused)

        await probe.set(.offer("2.0.0"), for: game.type)
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertEqual(model.availablePredownloadVersion(for: game.id), "2.0.0")
        XCTAssertTrue(model.canResumeGameDownload(for: game.id))

        await probe.set(.unavailable, for: game.type)
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertEqual(model.availablePredownloadVersion(for: game.id), "2.0.0")
        XCTAssertTrue(model.canResumeGameDownload(for: game.id))

        await probe.set(.offer("3.0.0"), for: game.type)
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertEqual(model.availablePredownloadVersion(for: game.id), "3.0.0")
        XCTAssertFalse(model.canResumeGameDownload(for: game.id))

        await probe.set(.offer(nil), for: game.type)
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertNil(model.availablePredownloadVersion(for: game.id))
        XCTAssertFalse(model.canResumeGameDownload(for: game.id))

        await probe.set(.unavailable, for: game.type)
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertNil(model.availablePredownloadVersion(for: game.id))
        XCTAssertFalse(model.canResumeGameDownload(for: game.id))
    }

    func testPredownloadDiscoveryAnnouncesOncePerGameAndVersionAndKeepsRailOffers() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let types: [GameType] = [.genshinImpact, .zenlessZoneZero]
        let games = try types.enumerated().map { index, type in
            let location = directory.appendingPathComponent(type.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false)
            var game = gameForDownloadPresentation(type: type)
            game.location?.bookmarkData = Data([UInt8(index + 1)])
            game.location?.lastKnownPath = location.path
            return game
        }
        let fixture = try await makeScheduler(games: games, bookmarkResolver: BookmarkResolver(
            resolve: { data in
                guard let index = data.first.map({ Int($0) - 1 }), types.indices.contains(index) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                return .init(url: directory.appendingPathComponent(types[index].rawValue, isDirectory: true), isStale: false)
            },
            refresh: { url, _ in Data([url.lastPathComponent == types[0].rawValue ? 1 : 2]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        let probe = PredownloadOfferProbe()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { type, _ in try await probe.lookup(type) })
        var messages: [ToastMessage] = []
        let observation = model.toastCenter.messages.sink { messages.append($0) }
        defer { observation.cancel() }
        await model.refreshGames()

        for type in types {
            await probe.set(.offer("2.0.0"), for: type)
            await model.refreshPredownloadAvailability(for: type)
        }
        let expectedOffers = Dictionary(uniqueKeysWithValues: types.map { ($0.rawValue, "2.0.0") })
        XCTAssertEqual(model.unstartedPredownloadVersions, expectedOffers)
        XCTAssertTrue(messages.isEmpty, "Offers wait for the launcher to be ready to announce them")

        model.announcePredownloadOffers()
        model.selectGame(id: games[1].id)
        model.announcePredownloadOffers()
        XCTAssertEqual(messages.map(\.title), Array(repeating: L10n.text("可预下载 %@", "2.0.0"), count: 2))
        XCTAssertEqual(Set(messages.compactMap(\.detail)), Set(types.map(\.displayName)))
        XCTAssertTrue(messages.allSatisfy { $0.kind == .information })
        XCTAssertEqual(model.unstartedPredownloadVersions, expectedOffers)

        let first = games[0]
        let path = try XCTUnwrap(first.location?.lastKnownPath)
        var task = ScheduledTask(type: .gamePredownload, gameId: first.id, context: [
            "predownloadVersion": "2.0.0", "predownloadLocationPath": path
        ])
        task.state = .running
        await model.projectGameDownload(task)
        XCTAssertEqual(model.unstartedPredownloadVersions, [games[1].id: "2.0.0"])
        task.state = .completed
        task.outcome = "gamePredownloaded"
        await model.projectGameDownload(task)
        XCTAssertEqual(model.unstartedPredownloadVersions, [games[1].id: "2.0.0"])
        XCTAssertFalse(model.canStartPredownload(for: first.id))
        await model.startPredownload(for: first.id)
        let submissions = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .gamePredownload }
        XCTAssertTrue(submissions.isEmpty)

        await probe.set(.offer("3.0.0"), for: first.type)
        await model.refreshPredownloadAvailability(for: first.type)
        model.announcePredownloadOffers()
        model.announcePredownloadOffers()
        let discoveries = messages.filter { $0.kind == .information }
        XCTAssertEqual(discoveries.map(\.title), [L10n.text("可预下载 %@", "2.0.0"), L10n.text("可预下载 %@", "2.0.0"),
                                                L10n.text("可预下载 %@", "3.0.0")])
        XCTAssertEqual(discoveries.last?.detail, first.type.displayName)
        XCTAssertEqual(model.unstartedPredownloadVersions, [first.id: "3.0.0", games[1].id: "2.0.0"])
    }

    func testCompletedPredownloadStaysHiddenAfterRelaunchAndOtherDownloads() async throws {
        var game = gameForDownloadPresentation(type: .zenlessZoneZero)
        game.clientRegion = .cn
        let path = try XCTUnwrap(game.location?.lastKnownPath)
        let fixture = try await makeScheduler(games: [game])
        let preload = PersistedTaskRecord(
            id: "completed-preload", type: ScheduledTaskType.gamePredownload.rawValue, gameID: game.id,
            status: "completed", phase: "预下载完成", progress: 1, outcome: "gamePredownloaded", error: nil,
            recovery: nil, createdAt: Date(timeIntervalSince1970: 1),
            context: ["predownloadVersion": "2.0.0", "predownloadLocationPath": path]
        )
        let laterTask = PersistedTaskRecord(
            id: "other-download", type: ScheduledTaskType.gameUpdate.rawValue, gameID: game.id,
            status: "completed", phase: "更新完成", progress: 1, outcome: "gameUpdated", error: nil,
            recovery: nil, createdAt: Date(timeIntervalSince1970: 2)
        )
        try await fixture.persistence.updateAppData { $0.taskHistory.append(contentsOf: [preload, laterTask]) }
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { _, _ in "2.0.0" })
        await model.initialize()
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertEqual(model.gameDownloadTasks[game.id]?.id, ScheduledTaskID(laterTask.id))
        XCTAssertEqual(model.availablePredownloadVersion(for: game.id), "2.0.0")
        XCTAssertNil(model.unstartedPredownloadVersions[game.id])
        XCTAssertFalse(model.canStartPredownload(for: game.id))

        var moved = try XCTUnwrap(game.location)
        moved.lastKnownPath = path + "-other"
        moved.bookmarkData = Data("other-location".utf8)
        try await fixture.registry.updateResolvedLocation(id: game.id, location: moved)
        await model.refreshGames()
        await model.refreshPredownloadAvailability(for: game.type)
        XCTAssertEqual(model.unstartedPredownloadVersions[game.id], "2.0.0")
    }

    func testDownloadToastsAnnounceLiveCompletionAndPauseOnlyOnce() async throws {
        let game = gameForDownloadPresentation()
        let path = try XCTUnwrap(game.location?.lastKnownPath)
        let context = ["predownloadVersion": "2.0.0", "predownloadLocationPath": path]
        let fixture = try await makeScheduler(games: [game])
        let history = PersistedTaskRecord(
            id: "old-predownload", type: ScheduledTaskType.gamePredownload.rawValue,
            gameID: game.id, status: ScheduledTaskState.completed.rawValue,
            phase: "预下载完成（2.0.0）", progress: 1, outcome: "gamePredownloaded", error: nil, recovery: nil,
            createdAt: Date(timeIntervalSince1970: 1), context: context
        )
        try await fixture.persistence.updateAppData { $0.taskHistory.append(history) }
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        var toasts: [ToastMessage] = []
        let observation = model.toastCenter.messages.sink { toasts.append($0) }
        defer { observation.cancel() }

        await model.initialize()
        XCTAssertEqual(model.gameDownloadTasks[game.id]?.id, ScheduledTaskID(history.id))
        XCTAssertTrue(toasts.isEmpty)

        var completed = ScheduledTask(type: .gamePredownload, gameId: game.id, context: context)
        completed.state = .completed
        completed.outcome = "gamePredownloaded"
        await model.projectGameDownload(completed)
        await model.projectGameDownload(completed)
        XCTAssertEqual(toasts.map(\.title), [L10n.text("预下载完成（%@）", "2.0.0")])

        let pending = ScheduledTask(type: .gamePredownload, gameId: game.id, context: context)
        try await fixture.scheduler.commit(pending)
        await model.projectGameDownload(pending)
        await model.cancelGameDownload(for: game.id)
        let paused = try await fixture.scheduler.taskSnapshot(id: pending.id)
        XCTAssertEqual(paused.state, .cancelled)
        await model.projectGameDownload(pending)
        XCTAssertEqual(model.gameDownloadTasks[game.id]?.state, .cancelled)
        await model.projectGameDownload(paused)
        XCTAssertEqual(toasts.map(\.title), [L10n.text("预下载完成（%@）", "2.0.0"), L10n.text("预下载已暂停")])
        XCTAssertEqual(toasts.map(\.detail), [game.type.displayName, game.type.displayName])
    }

    func testUpdateResumeBindsOriginalDirectoryAcrossGrantRefreshAndRelocation() throws {
        let directory = try makeTemporaryDirectory()
        let other = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: other)
        }
        let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
            resolve: { token in
                switch token {
                case Data([1]), Data([2]): return .init(url: directory, isStale: false)
                case Data([3]): return .init(url: other, isStale: false)
                default: throw CocoaError(.fileReadCorruptFile)
                }
            },
            refresh: { _, _ in Data([2]) }, startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        var game = gameForDownloadPresentation()
        game.location?.bookmarkData = Data([1])
        game.location?.lastKnownPath = directory.path
        let initial = try GameDownloadPresentation.updateDownloadContext(for: game, confirmedMainland: false, confirmationBookmark: nil)
        var previous = ScheduledTask(type: .gameUpdate, gameId: game.id, context: initial)
        previous.state = .cancelled
        XCTAssertEqual(previous.context["updateLocationBookmark"], Data([1]).base64EncodedString())

        game.location?.bookmarkData = Data([2])
        XCTAssertTrue(GameDownloadPresentation.canResume(previous, for: game, using: repository))
        let refreshed = try GameDownloadPresentation.resumedUpdateContext(from: previous, game: game, confirmedMainland: false,
                                                                        confirmationBookmark: nil, repository: repository)
        XCTAssertEqual(refreshed["updateLocationBookmark"], Data([2]).base64EncodedString())

        game.location?.bookmarkData = Data([3])
        XCTAssertFalse(GameDownloadPresentation.canResume(previous, for: game, using: repository),
                       "An unchanged display path cannot authorize another directory")
        XCTAssertThrowsError(try GameDownloadPresentation.resumedUpdateContext(from: previous, game: game, confirmedMainland: false,
                                                                              confirmationBookmark: nil, repository: repository))

        var legacy = ScheduledTask(type: .gameUpdate, gameId: game.id, context: ["confirmedLocationBookmark": Data([1]).base64EncodedString()])
        legacy.state = .cancelled
        XCTAssertFalse(GameDownloadPresentation.canResume(legacy, for: game, using: repository))
        var unbound = ScheduledTask(type: .gameUpdate, gameId: game.id)
        unbound.state = .cancelled
        let upgraded = try GameDownloadPresentation.resumedUpdateContext(from: unbound, game: game, confirmedMainland: false,
                                                                        confirmationBookmark: nil, repository: repository)
        XCTAssertEqual(upgraded["updateLocationBookmark"], Data([3]).base64EncodedString())
    }

    func testPetitPlanetRecognizesItsPCDirectoryAndEnablesLaunch() async throws {
        let type = GameType.petitPlanet
        let parent = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("PetitPlanet Game", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertNil(type.resolvedInstallationDirectory(at: parent))
        try Data().write(to: directory.appendingPathComponent("PetitPlanet.exe"))
        for candidate in [directory, parent] {
            XCTAssertEqual(type.resolvedInstallationDirectory(at: candidate)?.path, directory.path)
        }
        XCTAssertEqual(type.definition.screenshotDirectoryName, "PhotoAlbum")
        XCTAssertEqual(type.definition.contentCapabilities,
                       .init(sophonInstall: true, sophonUpdate: false, sophonPredownload: false))
        XCTAssertTrue(LaunchCompatibilityEnvironment.profile(for: type).canLaunch)

        let fixture = try await makeScheduler()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        await model.initialize()
        model.selectGame(id: type.rawValue)
        XCTAssertEqual(model.primaryButtonState.action, .locate)
        XCTAssertTrue(model.canInstallGame(for: type.rawValue))
        _ = try await fixture.registry.transitionGame(id: type.rawValue, to: .installed)
        await model.refreshGames()
        XCTAssertEqual(model.primaryButtonState.action, .launch)
    }

    func testLocateInterruptedTransactionRegistersRecoveryWithoutExecutable() async throws {
        let parent = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let otherDirectory = parent.appendingPathComponent("Another Game", isDirectory: true)
        let otherTransaction = otherDirectory.appendingPathComponent(SophonInstaller.transactionDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: otherTransaction, withIntermediateDirectories: true)
        let otherJournal: [String: Any] = ["version": 1, "game": GameType.genshinImpact.rawValue,
                                           "destination": otherDirectory.resolvingSymlinksInPath().path,
                                           "committed": false, "operations": [], "createdDirectories": []]
        try JSONSerialization.data(withJSONObject: otherJournal).write(to: otherTransaction.appendingPathComponent("journal.json"))
        let gameDirectory = parent.appendingPathComponent("ZenlessZoneZero Game", isDirectory: true)
        let transaction = gameDirectory.appendingPathComponent(SophonInstaller.transactionDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true)
        let journal: [String: Any] = ["version": 1, "game": GameType.zenlessZoneZero.rawValue,
                                      "destination": gameDirectory.resolvingSymlinksInPath().path,
                                      "committed": false, "operations": [], "createdDirectories": []]
        try JSONSerialization.data(withJSONObject: journal).write(to: transaction.appendingPathComponent("journal.json"))
        let selected = try directoryURLWithNativeSecurityScope(parent)
        var game = gameForDownloadPresentation(type: .zenlessZoneZero)
        game.state = .notInstalled
        game.location = nil
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let registry = try await registryForDirectoryAuthorizationTests(game: game, store: store)
        let registered = try await registry.locateGame(type: .zenlessZoneZero, selectedURL: selected)
        XCTAssertEqual(registered.state, .gameUpdating)
        let registeredPath = try XCTUnwrap(registered.location?.lastKnownPath)
        let registeredAttributes = try FileManager.default.attributesOfItem(atPath: registeredPath)
        let expectedAttributes = try FileManager.default.attributesOfItem(atPath: gameDirectory.path)
        let registeredFileID = try XCTUnwrap(registeredAttributes[.systemFileNumber] as? NSNumber)
        let expectedFileID = try XCTUnwrap(expectedAttributes[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(registeredFileID, expectedFileID)
        XCTAssertEqual(registeredAttributes[.systemNumber] as? NSNumber, expectedAttributes[.systemNumber] as? NSNumber)
        XCTAssertNotNil(registered.location?.bookmarkData)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.path), "定位不得绕过调度器恢复事务")
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherTransaction.path), "其他游戏事务必须保留")
        let persisted = try await store.readAppData().games.first { $0.id == game.id }
        XCTAssertEqual(persisted?.state, .gameUpdating)
    }

    func testLocateRejectsUnrecognizedTransactionWithoutChangingGame() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("ZenlessZoneZero.exe"))
        let transaction = directory.appendingPathComponent(SophonInstaller.transactionDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: transaction, withIntermediateDirectories: true)
        let selected = try directoryURLWithNativeSecurityScope(directory)
        var game = gameForDownloadPresentation(type: .zenlessZoneZero)
        game.state = .notInstalled
        game.location = nil
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let registry = try await registryForDirectoryAuthorizationTests(game: game, store: store)
        do {
            _ = try await registry.locateGame(type: .zenlessZoneZero, selectedURL: selected)
            XCTFail("未知事务不能当作游戏已安装或覆盖")
        } catch let error as GameRegistry.RegistrationError {
            guard case .recoveryRequired = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let current = await registry.getGame(by: game.id)
        XCTAssertEqual(current?.state, .notInstalled)
        XCTAssertNil(current?.location)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.path))
    }

    func testLocatedInterruptedGameRecoversThroughScheduler() async throws {
        for scenario in ["restore", "missing", "modified"] {
            let parent = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: parent) }
            let directory = parent.appendingPathComponent("ZenlessZoneZero Game", isDirectory: true)
            let transaction = directory.appendingPathComponent(SophonInstaller.transactionDirectoryName, isDirectory: true)
            let backup = transaction.appendingPathComponent("backup", isDirectory: true)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            var operations: [[String: Any]] = []
            if scenario != "missing" {
                let original = Data("original executable".utf8)
                try original.write(to: backup.appendingPathComponent("ZenlessZoneZero.exe"))
                if scenario == "modified" {
                    try Data("user changed".utf8).write(to: directory.appendingPathComponent("ZenlessZoneZero.exe"))
                }
                operations = [["path": "ZenlessZoneZero.exe", "hadExisting": true,
                               "installedMD5": SophonMetadataClient.md5(Data("updated executable".utf8))]]
            }
            let journal: [String: Any] = ["version": 1, "game": GameType.zenlessZoneZero.rawValue,
                                          "destination": directory.resolvingSymlinksInPath().path,
                                          "committed": false, "operations": operations, "createdDirectories": []]
            try JSONSerialization.data(withJSONObject: journal).write(to: transaction.appendingPathComponent("journal.json"))
            var game = gameForDownloadPresentation(type: .zenlessZoneZero)
            game.state = .notInstalled
            game.location = nil
            let fixture = try await makeScheduler(games: [game])
            let selected = try directoryURLWithNativeSecurityScope(parent)
            let registered = try await fixture.registry.locateGame(type: .zenlessZoneZero, selectedURL: selected)
            XCTAssertEqual(registered.state, .gameUpdating)
            let taskID = try await fixture.scheduler.enqueue(type: .gameUpdate, gameId: game.id,
                                                             context: ["recoveryOnly": "true"])
            let result = try await waitForTask(taskID, scheduler: fixture.scheduler)
            let after = await fixture.registry.getGame(by: game.id)
            if scenario == "modified" {
                XCTAssertEqual(result.state, .failed)
                XCTAssertEqual(after?.state, .gameUpdating)
                XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.path))
                XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("ZenlessZoneZero.exe"), encoding: .utf8), "user changed")
            } else {
                XCTAssertEqual(result.state, .completed)
                XCTAssertEqual(result.outcome, "gameRecovered")
                XCTAssertEqual(after?.state, scenario == "restore" ? .installed : .notInstalled)
                XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
                if scenario == "restore" {
                    XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("ZenlessZoneZero.exe"), encoding: .utf8), "original executable")
                }
            }
        }
    }

    func testUnitTestHostIsolationIsEnabledOnlyByTestEnvironment() {
        XCTAssertTrue(UnitTestHost.isEnabled(), "Test scheme must mark its application host as a test process")
        XCTAssertTrue(UnitTestHost.isEnabled(environment: ["MIPLAY_UNIT_TEST_HOST": "1"]))
        XCTAssertFalse(UnitTestHost.isEnabled(environment: [:]))
        XCTAssertFalse(UnitTestHost.isEnabled(environment: ["MIPLAY_UNIT_TEST_HOST": "0"]))
    }

    func testIntegrityToastIgnoresHistoryAndWaitsForRepairAuthorization() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("game.bin")
        try Data("hello".utf8).write(to: file)
        var game = gameForDownloadPresentation(type: .honkaiStarRail)
        game.location?.lastKnownPath = directory.path
        game.location?.scope = .readOnly
        let bookmark = try XCTUnwrap(game.location?.bookmarkData)
        let fixture = try await makeScheduler(games: [game], integrityManifests: [.honkaiStarRail: .init(
            gameID: game.id, version: game.version,
            files: ["game.bin": "2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824"]
        )], bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) },
            refresh: { _, _ in bookmark },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        let historicTask = try await fixture.scheduler.enqueue(type: .integrityVerification, gameId: game.id)
        let historicOutcome = try await waitForTask(historicTask, scheduler: fixture.scheduler).outcome
        XCTAssertEqual(historicOutcome, FileIntegrityVerifier.VerificationStatus.passed.rawValue)

        let repository = await fixture.registry.fileSystemRepository
        let model = makeDownloadSettingsModel(fixture: fixture, repository: repository)
        var messages: [ToastMessage] = []
        let subscription = model.toastCenter.messages.sink { messages.append($0) }
        defer { subscription.cancel() }
        await model.loadSettings()
        XCTAssertTrue(messages.isEmpty)

        await model.verifyGameFiles(for: game.id)
        let verifiedTask = try XCTUnwrap(model.integrityCheckTasks[game.id])
        XCTAssertNotEqual(verifiedTask.id, historicTask)
        _ = try await waitForTask(verifiedTask.id, scheduler: fixture.scheduler)
        let verificationDeadline = ContinuousClock.now + .seconds(2)
        while messages.isEmpty, ContinuousClock.now < verificationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.loadSettings()
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages.first?.kind == .success)

        try Data("changed".utf8).write(to: file, options: [.atomic])
        await model.verifyGameFiles(for: game.id)
        let authorizationDeadline = ContinuousClock.now + .seconds(2)
        while model.integrityRepairAuthorization == nil, ContinuousClock.now < authorizationDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = try XCTUnwrap(model.integrityRepairAuthorization)
        XCTAssertEqual(request.gameID, game.id)
        XCTAssertEqual(request.directory?.resolvingSymlinksInPath(), directory.resolvingSymlinksInPath())
        XCTAssertTrue(model.isVerifyingFiles(for: game.id))
        XCTAssertEqual(messages.count, 1)
        await model.verifyGameFiles(for: game.id)
        await model.completeIntegrityRepairAuthorization(request, directory: nil)
        await model.completeIntegrityRepairAuthorization(request, directory: nil)
        await model.loadSettings()
        XCTAssertNil(model.integrityRepairAuthorization)
        XCTAssertFalse(model.isVerifyingFiles(for: game.id))
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.last?.title, L10n.text("修复已取消"))
        let tasks = await fixture.scheduler.allTaskSnapshots()
        XCTAssertEqual(tasks.filter { $0.type == .integrityVerification }.count, 3)
        XCTAssertFalse(tasks.contains { $0.type == .gameRepair })
        XCTAssertEqual(try Data(contentsOf: file), Data("changed".utf8))
        XCTAssertNil(model.errorMessage)
    }

    func testRefreshPreservesInterruptedUpdateWithRevokedScopeOrMissingExecutable() async throws {
        for revoked in [true, false] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let executable = directory.appendingPathComponent("YuanShen.exe")
            if revoked { try Data("fixture, never launched".utf8).write(to: executable) }
            XCTAssertEqual(FileManager.default.fileExists(atPath: executable.path), revoked)
            let counts = LockedBookmarkCounters()
            let repository = GameFileSystemRepository(
                appSupportDirectory: try makeTemporaryDirectory(),
                bookmarkResolver: BookmarkResolver(
                    resolve: { _ in .init(url: directory, isStale: false) },
                    refresh: { _, _ in Data([2]) },
                    startAccessing: { _ in counts.incrementStart(); return !revoked },
                    stopAccessing: { _ in counts.incrementStop() }
                )
            )
            var game = gameForDownloadPresentation()
            game.state = .gameUpdating
            game.location?.lastKnownPath = directory.path
            game.location?.bookmarkData = Data([1])
            let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
            try await store.writeAppData(AppData(games: [game]))
            let registry = GameRegistry(persistenceStore: store, fileSystemRepository: repository,
                                        stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(),
                                        logWriter: LogWriter(fileSystemRepository: repository))
            await registry.initialize()
            let originalSnapshot = await registry.getGame(by: game.id)
            let before = try XCTUnwrap(originalSnapshot)
            await registry.refreshGameState(id: game.id)
            let refreshedSnapshot = await registry.getGame(by: game.id)
            let after = try XCTUnwrap(refreshedSnapshot)
            let persisted = try await store.readAppData().games.first(where: { $0.id == game.id })
            XCTAssertEqual(after, before, revoked ? "撤销授权不能抹去更新恢复状态" : "提交中的可执行文件暂缺不能变成未安装")
            XCTAssertEqual(after.state, .gameUpdating)
            XCTAssertEqual(after.location?.lastKnownPath, directory.path)
            XCTAssertEqual(after.location?.bookmarkData, Data([1]))
            XCTAssertEqual(persisted, before)
            XCTAssertTrue(GameDownloadPresentation.canReauthorizeDirectory(for: after))
            XCTAssertEqual(counts.snapshot().0, 0, "中断更新不能进入常规游戏就绪扫描")
        }
    }

    func testPendingGameReauthorizationRejectsInstalledOrMissingOriginalPathWithoutMutation() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for missingPath in [false, true] {
            var game = gameForDownloadPresentation()
            if missingPath {
                game.state = .gameUpdating
                game.location?.lastKnownPath = nil
            }
            let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
            let registry = try await registryForDirectoryAuthorizationTests(game: game, store: store)
            let before = await registry.getGame(by: game.id)
            let persistedBefore = try await store.readAppData().games
            do {
                try await registry.reauthorizePendingGame(id: game.id, selectedURL: directory)
                XCTFail("Expected reauthorization rejection")
            } catch let error as GameRegistry.RegistrationError {
                guard case .recoveryRequired = error else { return XCTFail("Unexpected error: \(error)") }
            }
            let after = await registry.getGame(by: game.id)
            let persistedAfter = try await store.readAppData().games
            XCTAssertEqual(after, before)
            XCTAssertEqual(persistedAfter, persistedBefore)
        }
    }

    func testContinueUpdateRequestsDirectoryOnlyWhenAccessIsMissingAndAutomaticallyResumes() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("fixture executable".utf8).write(to: directory.appendingPathComponent("YuanShen.exe"))
        let selected = try directoryURLWithNativeSecurityScope(directory)
        for hasAccess in [true, false] {
            var game = gameForDownloadPresentation()
            game.state = .gameUpdating
            game.location = try GameFileSystemRepository().makeGameLocation(gameID: game.id, for: selected, scope: .readWrite)
            if !hasAccess { game.location?.bookmarkData = Data([1]) }
            let fixture = try await makeScheduler(games: [game])
            let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                         persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                         logWriter: fixture.logger)
            await model.initialize()
            model.selectGame(id: game.id)

            var prompts = 0
            if !hasAccess {
                await model.performPrimaryAction { target in
                    prompts += 1
                    XCTAssertEqual(target.installPath, game.installPath)
                    return nil
                }
                XCTAssertEqual(prompts, 1)
                XCTAssertNil(model.gameDownloadTasks[game.id])
                XCTAssertNil(model.errorMessage)
            }

            await model.performPrimaryAction { target in
                prompts += 1
                XCTAssertEqual(target.id, game.id)
                return selected
            }
            XCTAssertEqual(prompts, hasAccess ? 0 : 2)
            XCTAssertNil(model.errorMessage)
            let task = try XCTUnwrap(model.gameDownloadTasks[game.id])
            XCTAssertEqual(task.context["recoveryOnly"], "true")
            let completed = try await waitForTask(task.id, scheduler: fixture.scheduler)
            XCTAssertEqual(completed.outcome, "gameRecovered")
            let registered = await fixture.registry.getGame(by: game.id)
            XCTAssertEqual(registered?.state, .installed)
            XCTAssertNotEqual(registered?.location?.bookmarkData, Data([1]))
        }
    }

    func testPendingGameReauthorizationRejectsDifferentDirectoryWithoutMutation() async throws {
        let original = try makeTemporaryDirectory()
        let other = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: other) }
        let selected = try directoryURLWithNativeSecurityScope(other)
        var game = gameForDownloadPresentation()
        game.state = .gameUpdating
        game.location?.lastKnownPath = original.path
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let registry = try await registryForDirectoryAuthorizationTests(game: game, store: store)
        let recovery = RecoveryRecord(kind: "bookmarkRefresh", gameID: game.id, phase: "bookmarkWrite", detail: "Test")
        try await store.appendRecoveryRecord(recovery)
        let before = await registry.getGame(by: game.id)
        let persistedBefore = try await store.readAppData().games
        do {
            try await registry.reauthorizePendingGame(id: game.id, selectedURL: selected)
            XCTFail("Expected a different directory to be rejected")
        } catch let error as GameRegistry.RegistrationError {
            guard case .invalidPath = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let after = await registry.getGame(by: game.id)
        let persistedAfter = try await store.readAppData().games
        XCTAssertEqual(after, before)
        XCTAssertEqual(persistedAfter, persistedBefore)
        let pendingBefore = await registry.pendingRecoveryRecords(gameID: game.id)
        XCTAssertTrue(pendingBefore.contains { $0.id == recovery.id })

        let authorizedOriginal = try directoryURLWithNativeSecurityScope(original)
        try await registry.reauthorizePendingGame(id: game.id, selectedURL: authorizedOriginal)
        let recovered = await registry.getGame(by: game.id)
        let pendingAfter = await registry.pendingRecoveryRecords(gameID: game.id)
        XCTAssertEqual(recovered?.state, .gameUpdating, "Renewing authorization does not complete the update")
        XCTAssertEqual(recovered?.location?.scope, .readWrite)
        XCTAssertFalse(pendingAfter.contains { $0.id == recovery.id })
    }

    func testLocateGameCommitsInstalledVersionWithLocationAtomicallyAndRollsBackOnFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("fixture executable, never launched".utf8).write(to: directory.appendingPathComponent("YuanShen.exe"))
        let selected = try directoryURLWithNativeSecurityScope(directory)
        for failWrite in [false, true] {
            var game = gameForDownloadPresentation()
            game.state = .notInstalled
            game.location = nil
            game.version = nil
            game.lastMetadata = nil
            let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
            let registry = try await registryForDirectoryAuthorizationTests(game: game, store: store)
            let targetGameID = game.id
            let unrelatedGameID = GameType.zenlessZoneZero.rawValue
            let bookmarkRecovery = RecoveryRecord(kind: "bookmarkRefresh", gameID: targetGameID, phase: "bookmarkWrite", detail: "Test")
            let otherGameRecovery = RecoveryRecord(kind: "bookmarkRefresh", gameID: unrelatedGameID, phase: "bookmarkWrite", detail: "Test")
            let otherKindRecovery = RecoveryRecord(kind: "processExit", gameID: targetGameID, phase: "exit", detail: "Test")
            try await store.updateAppData { $0.recoveryRecords = [bookmarkRecovery, otherGameRecovery, otherKindRecovery] }
            let before = await registry.getGame(by: game.id)
            let persistedBefore = try await store.readAppData().games
            let stream = await registry.makeEventStream()
            if failWrite { await store.injectWriteFailure("atomic registration fixture") }
            do {
                let installed = try await registry.locateGame(type: game.type, selectedURL: selected, installedVersion: "9.9.9")
                XCTAssertFalse(failWrite)
                XCTAssertEqual(installed.state, .installed)
                XCTAssertEqual(installed.version, "9.9.9")
                XCTAssertNotNil(installed.location?.bookmarkData)
                let data = try await store.readAppData()
                let persisted = data.games.first(where: { $0.id == game.id })
                XCTAssertEqual(persisted?.state, .installed)
                XCTAssertEqual(persisted?.version, "9.9.9")
                XCTAssertEqual(persisted?.location?.bookmarkData, installed.location?.bookmarkData)
                XCTAssertNotNil(data.recoveryRecords.first(where: { $0.id == bookmarkRecovery.id })?.resolvedAt)
                XCTAssertTrue(data.recoveryRecords.contains { $0.id == otherGameRecovery.id && $0.resolvedAt == nil })
                XCTAssertTrue(data.recoveryRecords.contains { $0.id == otherKindRecovery.id && $0.resolvedAt == nil })
                var events = stream.makeAsyncIterator()
                let event = await events.next()
                XCTAssertEqual(event?.game.state, .installed)
                XCTAssertEqual(event?.game.version, "9.9.9", "不得先发布已安装但版本仍为空的中间状态")
            } catch {
                guard failWrite else { throw error }
                let after = await registry.getGame(by: game.id)
                let data = try await store.readAppData()
                XCTAssertEqual(after, before)
                XCTAssertEqual(after?.state, before?.state)
                XCTAssertEqual(after?.location, before?.location)
                XCTAssertEqual(after?.version, before?.version)
                XCTAssertEqual(data.games, persistedBefore)
                XCTAssertTrue(data.recoveryRecords.contains { $0.id == bookmarkRecovery.id && $0.resolvedAt == nil })
            }
        }
    }

    private func registryForDirectoryAuthorizationTests(game: Game, store: PersistenceStore) async throws -> GameRegistry {
        try await store.writeAppData(AppData(games: [game]))
        let repository = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let registry = GameRegistry(persistenceStore: store, fileSystemRepository: repository,
                                    stateMachine: GameStateMachine(), systemDetector: SystemEnvironmentDetector(),
                                    logWriter: LogWriter(fileSystemRepository: repository))
        await registry.initialize()
        return registry
    }

    /// These commands require a real user-selected URL before the injectable
    /// bookmark resolver is reached. Never manufacture a successful scope.
    private func directoryURLWithNativeSecurityScope(_ directory: URL) throws -> URL {
        do {
            let bookmark = try directory.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            var stale = false
            let selected = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard selected.startAccessingSecurityScopedResource() else {
                throw XCTSkip("测试宿主无法为临时目录取得原生security scope；需要可授权的macOS测试宿主。")
            }
            selected.stopAccessingSecurityScopedResource()
            return selected
        } catch let skipped as XCTSkip { throw skipped }
        catch { throw XCTSkip("测试宿主无法创建原生目录授权：\(error.localizedDescription)") }
    }

    func testGameDirectoryReauthorizationOnlyAvailableForInactiveInterruptedUpdate() {
        var game = gameForDownloadPresentation()
        for state in GameBusinessState.allCases {
            game.state = state
            XCTAssertEqual(GameDownloadPresentation.canReauthorizeDirectory(for: game), state == .gameUpdating)
        }
        game.state = .gameUpdating
        for state in [ScheduledTaskState.pending, .running, .completed, .failed, .cancelled] {
            var task = ScheduledTask(type: .gameUpdate, gameId: game.id)
            task.state = state
            XCTAssertEqual(GameDownloadPresentation.canReauthorizeDirectory(for: game, task: task), state != .pending && state != .running)
        }
        game.location?.bookmarkData = nil
        XCTAssertTrue(GameDownloadPresentation.canReauthorizeDirectory(for: game), "旧授权丢失时仍可通过原目录重新授权")
        game.location?.lastKnownPath = nil
        XCTAssertFalse(GameDownloadPresentation.canReauthorizeDirectory(for: game), "没有原目录事实时不能把新目录当作原目录")
    }

    func testMainlandConfirmationRejectsRelocatedGameBeforeEnqueue() async throws {
        let game = gameForDownloadPresentation(type: .honkaiStarRail)
        let capturedBookmark = game.location?.bookmarkData
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let oldID = "old-confirmation-update"
        let record = PersistedTaskRecord(
            id: oldID, type: ScheduledTaskType.gameUpdate.rawValue, gameID: game.id,
            status: ScheduledTaskState.cancelled.rawValue, phase: "已取消", progress: nil,
            outcome: "downloadInterrupted", error: nil, recovery: nil, createdAt: Date(timeIntervalSince1970: 1)
        )
        try await store.writeAppData(AppData(games: [game], taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)
        let model = makeDownloadSettingsModel(fixture: fixture, repository: GameFileSystemRepository())
        await model.loadSettings()
        var relocated = try XCTUnwrap(game.location)
        relocated.bookmarkData = Data("different-directory-bookmark".utf8)
        relocated.lastKnownPath = "/tmp/different-directory"
        try await fixture.registry.updateResolvedLocation(id: game.id, location: relocated)

        let relocatedError = GameRegistry.RegistrationError.permissionRequired(L10n.text("游戏目录已变化，请重新确认当前目录的国服身份。"))
        await model.updateGame(for: game.id, confirmedMainland: true, confirmedLocationBookmark: capturedBookmark)
        XCTAssertEqual(model.errorMessage, relocatedError.localizedDescription)
        await model.resumeGameDownload(for: game.id, confirmedMainland: true, confirmedLocationBookmark: capturedBookmark)
        XCTAssertEqual(model.errorMessage, relocatedError.localizedDescription)
        let tasks = await fixture.scheduler.allTaskSnapshots()
        XCTAssertEqual(tasks.filter { $0.type == .gameUpdate }.count, 1, "旧弹窗确认不能授权新目录")
        XCTAssertEqual(tasks.first(where: { $0.type == .gameUpdate })?.id.id, oldID)
    }

    func testGameDownloadResumeRequiresInterruptedMatchingTaskAndStoredAuthorization() {
        var game = gameForDownloadPresentation()
        game.state = .notInstalled
        let context = ["installBookmark": Data([1]).base64EncodedString(), "installPath": "/display-only"]
        for state in [ScheduledTaskState.pending, .running, .completed, .failed, .cancelled] {
            var task = ScheduledTask(type: .gameInstall, gameId: game.id, context: context)
            task.state = state
            XCTAssertEqual(GameDownloadPresentation.canResume(task, for: game), state == .failed || state == .cancelled)
        }
        var missingBookmark = ScheduledTask(type: .gameInstall, gameId: game.id, context: ["installPath": "/display-only"])
        missingBookmark.state = .failed
        XCTAssertFalse(GameDownloadPresentation.canResume(missingBookmark, for: game))
        var wrongGame = ScheduledTask(type: .gameInstall, gameId: "another-game", context: context)
        wrongGame.state = .cancelled
        XCTAssertFalse(GameDownloadPresentation.canResume(wrongGame, for: game))
    }

    func testGameInstallResumeRefreshesBookmarkWithoutTrustingHistoricalPath() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let counters = LockedBookmarkCounters()
        let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
            resolve: { data in
                XCTAssertEqual(data, Data([1]))
                return .init(url: directory, isStale: true)
            },
            refresh: { _, scope in
                XCTAssertEqual(scope, .readWrite)
                counters.incrementRefresh()
                return Data([2])
            },
            startAccessing: { _ in counters.incrementStart(); return true },
            stopAccessing: { _ in counters.incrementStop() }
        ))
        var game = gameForDownloadPresentation()
        game.state = .notInstalled
        var task = ScheduledTask(type: .gameInstall, gameId: game.id, context: [
            "installBookmark": Data([1]).base64EncodedString(), "installPath": "/untrusted-display-path", "preserved": "yes"
        ])
        task.state = .cancelled
        let context = try GameDownloadPresentation.refreshedInstallContext(from: task, game: game, repository: repository)
        XCTAssertEqual(context["installBookmark"], Data([2]).base64EncodedString())
        XCTAssertEqual(context["installPath"], directory.path)
        XCTAssertEqual(context["preserved"], "yes")
        let counts = counters.snapshot()
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 1)
        XCTAssertEqual(counts.2, 1)
    }

    func testGameInstallResumeRejectsRevokedAuthorizationWithoutPathFallback() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) },
            refresh: { _, _ in Data([2]) }, startAccessing: { _ in false }, stopAccessing: { _ in }
        ))
        var game = gameForDownloadPresentation()
        game.state = .notInstalled
        var task = ScheduledTask(type: .gameInstall, gameId: game.id, context: [
            "installBookmark": Data([1]).base64EncodedString(), "installPath": directory.path
        ])
        task.state = .failed
        XCTAssertThrowsError(try GameDownloadPresentation.refreshedInstallContext(from: task, game: game, repository: repository))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testInterruptedUpdateWithoutMetadataRequiresConfirmationAndRejectsKnownConflicts() {
        for type in GameType.allCases {
            var game = gameForDownloadPresentation(type: type)
            game.state = .gameUpdating
            game.lastMetadata = nil
            game.metadataFailure = "更新中断后无法读取版本证据"
            XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: game), .requiresConfirmation)
            XCTAssertEqual(GameDownloadPresentation.canSubmitUpdate(for: game), type.definition.contentCapabilities.sophonUpdate)
            game.state = .installed
            XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: game), .unsupported)
        }
        var global = gameForDownloadPresentation(type: .honkaiStarRail, uapc: "{\"hkrpg_global\":{}}")
        global.state = .gameUpdating
        global.metadataFailure = "当前证据读取失败"
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: global), .unsupported)
        var conflict = gameForDownloadPresentation()
        conflict.state = .gameUpdating
        conflict.lastMetadata = GameMetadata(gameID: conflict.id, latestVersion: nil, outcome: .versionEvidenceConflict,
                                             localEvidence: .empty, conflictDetails: ["国服与国际服证据冲突"])
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: conflict), .unsupported)
    }

    func testInterruptedInstallResumesFromHistoryWithRefreshedBookmarkAndNewIntent() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        var game = gameForDownloadPresentation()
        game.state = .notInstalled
        game.location = nil
        let oldIntent = UUID()
        let oldID = "interrupted-ui-install"
        let record = PersistedTaskRecord(
            id: oldID, type: ScheduledTaskType.gameInstall.rawValue, gameID: game.id,
            status: ScheduledTaskState.running.rawValue, phase: "下载中", progress: 0.4,
            outcome: nil, error: nil, recovery: nil, createdAt: Date(timeIntervalSince1970: 1), intentID: oldIntent,
            context: ["installBookmark": Data([1]).base64EncodedString(), "installPath": "/old-display-path", "preserved": "yes"]
        )
        try await store.writeAppData(AppData(games: [game], taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)
        let home = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                    persistenceStore: store, taskScheduler: fixture.scheduler, logWriter: fixture.logger)
        await home.initialize()
        home.selectGame(id: game.id)
        XCTAssertEqual(home.primaryButtonState.action, .resumeDownload)
        let repository = GameFileSystemRepository(bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: true) }, refresh: { _, _ in Data([2]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        let model = makeDownloadSettingsModel(fixture: fixture, repository: repository)
        await model.loadSettings()
        XCTAssertTrue(model.canResumeGameDownload(for: game.id))
        await model.resumeGameDownload(for: game.id)
        let tasks = await fixture.scheduler.allTaskSnapshots()
        let resumed = try XCTUnwrap(tasks.first(where: { $0.type == .gameInstall && $0.id.id != oldID }))
        XCTAssertNotEqual(resumed.intentID, oldIntent)
        XCTAssertEqual(resumed.context["installBookmark"], Data([2]).base64EncodedString())
        XCTAssertEqual(resumed.context["installPath"], directory.path)
        XCTAssertEqual(resumed.context["preserved"], "yes")
        XCTAssertEqual(tasks.first(where: { $0.id.id == oldID })?.state, .failed)
        XCTAssertNotEqual(resumed.state, .completed, "无效测试书签在调度器实际访问前失败，不会启动网络下载")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testUpdateResumeRequiresFreshConfirmationDespiteHistoricalApproval() async throws {
        var game = gameForDownloadPresentation(type: .honkaiStarRail)
        game.state = .gameUpdating
        game.lastMetadata = nil
        let store = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let oldID = "cancelled-ui-update"
        let record = PersistedTaskRecord(
            id: oldID, type: ScheduledTaskType.gameUpdate.rawValue, gameID: game.id,
            status: ScheduledTaskState.cancelled.rawValue, phase: "已取消", progress: nil,
            outcome: "downloadInterrupted", error: nil, recovery: "可继续下载", createdAt: Date(timeIntervalSince1970: 1),
            context: ["confirmedMainland": "true", "preserved": "yes"]
        )
        try await store.writeAppData(AppData(games: [game], taskHistory: [record]))
        let fixture = try await makeScheduler(store: store)
        let model = makeDownloadSettingsModel(fixture: fixture, repository: GameFileSystemRepository())
        await model.loadSettings()
        XCTAssertTrue(model.canResumeGameDownload(for: game.id))
        await model.resumeGameDownload(for: game.id)
        let before = await fixture.scheduler.allTaskSnapshots()
        XCTAssertEqual(before.filter { $0.type == .gameUpdate }.count, 1)
        XCTAssertEqual(model.errorMessage, L10n.text("此游戏目录的区服尚未确认，继续更新前请再次确认国服身份。"))
        await model.resumeGameDownload(for: game.id, confirmedMainland: true, confirmedLocationBookmark: game.location?.bookmarkData)
        let after = await fixture.scheduler.allTaskSnapshots()
        let resumed = try XCTUnwrap(after.first(where: { $0.type == .gameUpdate && $0.id.id != oldID }))
        XCTAssertEqual(resumed.context["confirmedMainland"], "true")
        XCTAssertEqual(resumed.context["confirmedLocationBookmark"], game.location?.bookmarkData?.base64EncodedString())
        XCTAssertEqual(resumed.context["preserved"], "yes")
        XCTAssertNotEqual(resumed.state, .completed)
    }

    private func makeDownloadSettingsModel(fixture: SchedulerFixture, repository: GameFileSystemRepository) -> SettingsViewModel {
        SettingsViewModel(systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
                          gameRegistry: fixture.registry, fileSystemRepository: repository, taskScheduler: fixture.scheduler,
                          performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger))
    }

    func testGameDownloadUIRejectsExplicitGlobalAndConflictingIdentity() {
        for (gameType, cnBiz, globalBiz) in [
            (GameType.genshinImpact, "hk4e_cn", "hk4e_global"),
            (.honkaiStarRail, "hkrpg_cn", "hkrpg_global"),
            (.zenlessZoneZero, "nap_cn", "nap_global")
        ] {
            let mainland = gameForDownloadPresentation(type: gameType, uapc: "{\"\(cnBiz)\":{}}")
            XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: mainland), .confirmed)
            let global = gameForDownloadPresentation(type: gameType, uapc: "{\"\(globalBiz)\":{}}")
            XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: global), .unsupported)
            let mixed = gameForDownloadPresentation(type: gameType, uapc: "{\"\(cnBiz)\":{},\"\(globalBiz)\":{}}")
            XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: mixed), .unsupported)
        }
        var conflicting = gameForDownloadPresentation()
        conflicting.metadataFailure = "区服证据冲突"
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: conflicting), .unsupported)
        let channelGame = gameForDownloadPresentation(channel: "14", cps: "bilibili")
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: channelGame), .unsupported)
    }

    func testGameDownloadUIRequiresConfirmationForAmbiguousStarRail() {
        let ambiguous = gameForDownloadPresentation(type: .honkaiStarRail)
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: ambiguous), .requiresConfirmation)
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: ambiguous))
        let malformed = gameForDownloadPresentation(type: .honkaiStarRail, uapc: "not-json")
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: malformed), .unsupported)
        let unknown = gameForDownloadPresentation(type: .honkaiStarRail, channel: "")
        XCTAssertEqual(GameDownloadPresentation.mainlandEligibility(for: unknown), .unsupported)
    }

    func testGlobalDownloadPresentationBindsUpdatesAndRetriesToTheClientRegion() throws {
        var game = gameForDownloadPresentation(type: .honkaiStarRail, uapc: #"{"hkrpg_global":{}}"#)
        XCTAssertNil(GameDownloadPresentation.contentRegion(for: game))
        game.clientRegion = .global
        XCTAssertEqual(GameDownloadPresentation.contentRegion(for: game), .global)
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: game))
        XCTAssertTrue(GameDownloadPresentation.canPredownload(game))

        let context = try GameDownloadPresentation.updateDownloadContext(
            for: game, confirmedMainland: false, confirmationBookmark: nil
        )
        let regionKey = ScheduledTask.sophonRegionContextKey
        XCTAssertEqual(context[regionKey], GameClientRegion.global.rawValue)
        func paused(in region: GameClientRegion?) -> ScheduledTask {
            var taskContext = context
            taskContext[regionKey] = region?.rawValue
            var task = ScheduledTask(type: .gameUpdate, gameId: game.id, context: taskContext)
            task.state = .cancelled
            return task
        }
        XCTAssertTrue(GameDownloadPresentation.canResume(paused(in: .global), for: game))
        XCTAssertFalse(GameDownloadPresentation.canResume(paused(in: .cn), for: game))
        XCTAssertFalse(GameDownloadPresentation.canResume(paused(in: nil), for: game))

        game.clientRegion = .channel
        XCTAssertFalse(GameDownloadPresentation.canSubmitUpdate(for: game))
        XCTAssertFalse(GameDownloadPresentation.canPredownload(game))
    }

    func testRegionSegmentsKeepInstalledRegionUntilConversionCompletes() {
        var requests: [GameClientRegion] = []
        let picker = ClientRegionSegments(region: .cn, gameType: .genshinImpact) { requests.append($0) }
        let coordinator = picker.makeCoordinator()
        let control = NSSegmentedControl(labels: ["国服", "B服", "国际服"], trackingMode: .selectOne,
                                         target: nil, action: nil)
        XCTAssertEqual(ClientRegionSegments.regions, [.cn, .channel, .global])
        control.selectedSegment = 2
        coordinator.selectRegion(control)
        XCTAssertEqual(requests, [.global])
        XCTAssertEqual(control.selectedSegment, 0)
        control.setEnabled(false, forSegment: 1)
        control.selectedSegment = 1
        coordinator.selectRegion(control)
        XCTAssertEqual(requests, [.global])
        XCTAssertEqual(control.selectedSegment, 0)
    }

    func testClientConversionPresentationUsesTheOriginalDirectoryAndTheTargetRegion() throws {
        var game = gameForDownloadPresentation(type: .genshinImpact)
        game.clientRegion = .cn
        let bookmark = try XCTUnwrap(game.location?.bookmarkData)
        var task = ScheduledTask(type: .gameUpdate, gameId: game.id, context: [
            ScheduledTask.clientConversionSourceKey: GameClientRegion.cn.rawValue,
            ScheduledTask.clientConversionTargetKey: GameClientRegion.channel.rawValue,
            "updateLocationBookmark": bookmark.base64EncodedString()
        ])
        task.state = .cancelled
        XCTAssertTrue(GameDownloadPresentation.hasUnfinishedClientConversion(task))
        XCTAssertFalse(GameDownloadPresentation.canResume(task, for: game))
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        game.state = .gameUpdating
        XCTAssertFalse(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        game.state = .installed

        task.state = .completed
        task.outcome = "clientConverted"
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.clientRegion = .channel
        XCTAssertTrue(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.location?.bookmarkData = Data("different-location".utf8)
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
    }

    func testSettingsAllowsAnotherTargetAfterConversionPausesBeforeWriting() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var game = gameForDownloadPresentation()
        game.clientRegion = .cn
        game.location?.lastKnownPath = directory.path
        let bookmark = try XCTUnwrap(game.location?.bookmarkData)
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) },
            refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        var paused = ScheduledTask(type: .gameUpdate, gameId: game.id, context: [
            ScheduledTask.clientConversionSourceKey: GameClientRegion.cn.rawValue,
            ScheduledTask.clientConversionTargetKey: GameClientRegion.global.rawValue,
            "updateLocationBookmark": bookmark.base64EncodedString()
        ])
        paused.state = .cancelled
        try await fixture.scheduler.commit(paused)
        let repository = await fixture.registry.fileSystemRepository
        let model = makeDownloadSettingsModel(fixture: fixture, repository: repository)
        await model.loadSettings()

        XCTAssertEqual(model.clientConversionTasks[game.id]?.id, paused.id)
        XCTAssertTrue(model.canResumeClientConversion(for: game.id))
        XCTAssertTrue(model.canStartClientConversion(for: game))
        XCTAssertTrue(model.canUpdateGame(for: game.id))
        game.state = .gameUpdating
        XCTAssertFalse(model.canStartClientConversion(for: game))
    }

    func testGameDownloadUICanRecoverInterruptedUpdateAndDownloadWhilePlaying() {
        var game = gameForDownloadPresentation()
        game.state = .gameUpdating
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: game), "中断后的更新必须允许手动恢复")
        var task = ScheduledTask(type: .gameUpdate, gameId: game.id)
        XCTAssertFalse(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        task.state = .running
        XCTAssertFalse(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        task.state = .failed
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        task.state = .cancelled
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        game.state = .running
        XCTAssertTrue(GameDownloadPresentation.canSubmitUpdate(for: game, task: task))
        XCTAssertTrue(GameDownloadPresentation.hasAvailableUpdate(game))
        game.version = "2.0.0"
        XCTAssertFalse(GameDownloadPresentation.hasAvailableUpdate(game), "Old evidence cannot offer the installed version again")
    }

    func testGameDownloadProjectionRejectsLateEventsFromPreviousTask() {
        var old = ScheduledTask(type: .gameUpdate, gameId: "game", createdAt: Date(timeIntervalSince1970: 1))
        old.state = .completed
        old.revision = 99
        var current = ScheduledTask(type: .gameUpdate, gameId: "game", createdAt: Date(timeIntervalSince1970: 2))
        current.revision = 3
        XCTAssertFalse(GameDownloadPresentation.shouldProject(old, replacing: current), "旧任务的终态不能覆盖新任务")
        XCTAssertTrue(GameDownloadPresentation.shouldProject(current, replacing: old))
        var staleRevision = current
        staleRevision.revision = 2
        XCTAssertFalse(GameDownloadPresentation.shouldProject(staleRevision, replacing: current))
        current.revision = 4
        XCTAssertTrue(GameDownloadPresentation.shouldProject(current, replacing: staleRevision))
    }

    func testGameDownloadUIRequiresBusinessResultBeforeShowingCompletion() {
        var game = gameForDownloadPresentation()
        var task = ScheduledTask(type: .gameInstall, gameId: game.id)
        task.state = .completed
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        task.outcome = "gameInstalled"
        XCTAssertTrue(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.state = .gameUpdating
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.state = .installed
        game.version = nil
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        game.version = "1.0.0"
        game.location?.bookmarkData = nil
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
        let otherGame = gameForDownloadPresentation(type: .zenlessZoneZero)
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: otherGame))
    }

    func testStarRailUpdateDoesNotEnqueueWithoutExplicitConfirmation() async throws {
        let game = gameForDownloadPresentation(type: .honkaiStarRail)
        let fixture = try await makeScheduler(games: [game])
        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry, fileSystemRepository: fileSystem,
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        await model.loadSettings()
        XCTAssertTrue(model.canUpdateGame(for: game.id))
        await model.updateGame(for: game.id)
        let beforeConfirmation = await fixture.scheduler.allTaskSnapshots()
        XCTAssertFalse(beforeConfirmation.contains(where: { $0.type == .gameUpdate }))
        XCTAssertEqual(model.errorMessage, L10n.text("此游戏目录的区服尚未确认，请先确认它属于国服官方客户端。"))

        // The intentionally invalid fixture bookmark fails before file access or
        // network activity, while preserving the user's explicit choice in the receipt.
        await model.updateGame(for: game.id, confirmedMainland: true, confirmedLocationBookmark: game.location?.bookmarkData)
        let afterConfirmation = await fixture.scheduler.allTaskSnapshots()
        let submitted = afterConfirmation.first(where: { $0.type == .gameUpdate })
        XCTAssertEqual(submitted?.context["confirmedMainland"], "true")
        XCTAssertNotEqual(submitted?.state, .completed)
    }

    func testMissingGameVolumeVersionCheckStaysInGameSettings() async throws {
        var starRail = gameForDownloadPresentation(type: .honkaiStarRail)
        starRail.location?.lastKnownPath = "/Volumes/MiPlayTests-Unmounted/Star Rail"
        let genshin = gameForDownloadPresentation()
        let fixture = try await makeScheduler(games: [starRail, genshin], bookmarkResolver: BookmarkResolver(
            resolve: { _ in throw CocoaError(.fileNoSuchFile) },
            refresh: { _, _ in throw CocoaError(.fileNoSuchFile) },
            startAccessing: { _ in false }, stopAccessing: { _ in }
        ))
        let repository = await fixture.registry.fileSystemRepository
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry, fileSystemRepository: repository,
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        await model.loadSettings()

        let id = try await fixture.scheduler.enqueue(type: .versionCheck, gameId: starRail.id)
        let failure = try await waitForTask(id, scheduler: fixture.scheduler)
        XCTAssertEqual(failure.state, .failed)
        XCTAssertNotNil(failure.error)
        let deadline = ContinuousClock.now + .seconds(2)
        while model.versionCheckFailure(for: starRail.id) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let gameFailure = try XCTUnwrap(model.versionCheckFailure(for: starRail.id))
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.versionCheckFailure(for: genshin.id))
        XCTAssertEqual(model.managedGames.first(where: { $0.id == genshin.id })?.state, .installed)

        await model.loadSettings()
        XCTAssertEqual(model.versionCheckFailure(for: starRail.id), gameFailure)
        XCTAssertNil(model.errorMessage)
        let persisted = try await fixture.persistence.readAppData()
        XCTAssertEqual(persisted.games.first(where: { $0.id == starRail.id })?.location, starRail.location)
    }

    func testPausedContentTasksOfferPauseAndContinueWithoutClaimingCompletion() {
        var update = ScheduledTask(type: .gameUpdate, gameId: GameType.genshinImpact.rawValue)
        update.state = .cancelled
        XCTAssertEqual(GameDownloadPresentation.pauseButtonLabel(for: update), L10n.text("暂停"))
        XCTAssertEqual(GameDownloadPresentation.resumeButtonLabel(for: update), L10n.text("继续更新"))
        XCTAssertEqual(GameDownloadPresentation.pausedMessage(for: update), L10n.text("更新下载已暂停"))
        var mixed = gameForDownloadPresentation()
        mixed.state = .gameUpdating
        XCTAssertEqual(GameDownloadPresentation.pausedMessage(for: update, game: mixed),
                       L10n.text("更新已暂停，已完成的安装进度会在继续时重新校验。更新完成前无法启动游戏。"))
        XCTAssertFalse(GameDownloadPresentation.canPause(update))
        update.state = .running
        update.phaseDescription = "正在分批安装游戏文件"
        XCTAssertNotEqual(update.cancellationPolicy, .notCancellable)
        XCTAssertTrue(GameDownloadPresentation.canPause(update))
        update.phaseDescription = "正在暂停…"
        XCTAssertFalse(GameDownloadPresentation.canPause(update))
        update.phaseDescription = ScheduledTask.sophonCommitPhaseDescription
        XCTAssertEqual(update.cancellationPolicy, .notCancellable)
        XCTAssertFalse(GameDownloadPresentation.canPause(update))

        let install = ScheduledTask(type: .gameInstall, gameId: update.gameId)
        XCTAssertEqual(GameDownloadPresentation.pauseButtonLabel(for: install), L10n.text("暂停"))
        XCTAssertEqual(GameDownloadPresentation.resumeButtonLabel(for: install), L10n.text("继续安装"))
        XCTAssertEqual(GameDownloadPresentation.pausedMessage(for: install), L10n.text("安装已暂停，已下载的资源会在继续时重新校验。"))
        var predownload = ScheduledTask(type: .gamePredownload, gameId: update.gameId)
        XCTAssertEqual(GameDownloadPresentation.pauseButtonLabel(for: predownload), L10n.text("暂停"))
        XCTAssertEqual(GameDownloadPresentation.pausedMessage(for: predownload), L10n.text("预下载已暂停"))
        XCTAssertEqual(GameDownloadPresentation.resumeButtonLabel(for: predownload), L10n.text("继续预下载"))
        XCTAssertTrue(GameDownloadPresentation.canPause(predownload))
        predownload.state = .running
        predownload.phaseDescription = "正在清理"
        XCTAssertFalse(GameDownloadPresentation.canPause(predownload))
    }

    func testOperationProgressOnlyShowsMeasurementsForTheDisplayedTaskAndPhase() {
        var task = ScheduledTask(type: .gameUpdate, gameId: GameType.genshinImpact.rawValue)
        task.state = .running
        task.phaseDescription = "正在下载游戏资源"
        task.progress = 0.4
        let tick = TaskProgress(taskId: task.id, phase: L10n.text(task.phaseDescription), progress: 0.4,
                                statusText: "", download: .init(bytesReceived: 400, totalBytes: 1000, speed: 50))
        let transfer = OperationProgressPresentation(task: task, tick: tick)
        XCTAssertEqual(transfer.state, .working)
        XCTAssertNotNil(transfer.transfer?.amount)
        XCTAssertNotNil(transfer.transfer?.speed)
        var other = ScheduledTask(type: .gameUpdate, gameId: task.gameId)
        other.state = .running
        other.phaseDescription = task.phaseDescription
        XCTAssertNil(OperationProgressPresentation(task: other, tick: tick).detail)
        task.phaseDescription = "正在检查已有游戏文件"
        let check = OperationProgressPresentation(task: task, tick: tick)
        XCTAssertEqual(check.fraction, 0.4)
        XCTAssertNil(check.transfer)
        task.phaseDescription = "正在暂停…"
        let stopping = OperationProgressPresentation(task: task, tick: tick)
        XCTAssertEqual(stopping.state, .stopping)
        XCTAssertNil(stopping.fraction)
        XCTAssertNil(stopping.detail)
    }

    func testOperationProgressSeparatesQueueWaitAndCommitFromMeasuredProgress() {
        var update = ScheduledTask(type: .gameUpdate, gameId: GameType.genshinImpact.rawValue)
        update.progress = 0.4
        let queued = OperationProgressPresentation(task: update)
        XCTAssertEqual(queued.state, .queued)
        XCTAssertEqual(queued.context, L10n.text("游戏更新任务"))
        XCTAssertNil(queued.fraction)

        update.state = .running
        update.phaseDescription = ScheduledTask.sophonWaitingForGameExitPhaseDescription
        update.progress = 1
        let waiting = OperationProgressPresentation(task: update)
        XCTAssertEqual(waiting.state, .waiting)
        XCTAssertNil(waiting.fraction)

        update.phaseDescription = ScheduledTask.sophonCommitPhaseDescription
        update.progress = 0.99
        XCTAssertNil(OperationProgressPresentation(task: update).fraction)

        var install = ScheduledTask(type: .gameInstall, gameId: update.gameId)
        install.state = .running
        install.phaseDescription = ScheduledTask.sophonCommitPhaseDescription
        install.progress = 0.7
        let finalTick = TaskProgress(taskId: install.id, phase: L10n.text(install.phaseDescription), progress: 0.7,
                                     statusText: "", download: .init(bytesReceived: 1000, totalBytes: 1000, speed: 0))
        let installing = OperationProgressPresentation(task: install, tick: finalTick)
        XCTAssertEqual(installing.fraction, 0.7)
        XCTAssertNil(installing.transfer)
    }

    func testPredownloadProgressKeepsTargetVersionAcrossPhases() {
        let gameID = GameType.genshinImpact.rawValue
        let version = "2.0.0"
        var task = ScheduledTask(type: .gamePredownload, gameId: gameID, context: ["predownloadVersion": version])
        let expectedContext = L10n.text("后台预下载 · %@", version)
        XCTAssertEqual(OperationProgressPresentation(task: task).context, expectedContext)

        task.state = .running
        task.phaseDescription = "正在下载游戏资源"
        XCTAssertEqual(OperationProgressPresentation(task: task).context, expectedContext)

        task.phaseDescription = "正在暂停…"
        XCTAssertEqual(OperationProgressPresentation(task: task).context, expectedContext)

        let legacy = ScheduledTask(type: .gamePredownload, gameId: gameID)
        XCTAssertEqual(OperationProgressPresentation(task: legacy).context, L10n.text("后台预下载"))
    }

    func testLauncherShowsPredownloadFromQueueThroughManifestFailureAndAllowsRetry() async throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        var game = gameForDownloadPresentation(type: .zenlessZoneZero)
        game.location?.lastKnownPath = directory.path
        let bookmark = try XCTUnwrap(game.location?.bookmarkData)
        let type = game.type
        let exe = directory.appendingPathComponent(type.definition.mainlandExecutableName)
        try Data("installed".utf8).write(to: exe)
        let config = "[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n"
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.ini"))
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let fixture = try await makeScheduler(games: [game], latestVersions: [type: "1.0.0"],
                                              bookmarkResolver: resolver, sophonSession: session)
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { _, _ in "9.9.0" })
        let failed = expectation(description: "Launcher shows the preparation error")
        var failureDetail: String?
        let observation = model.toastCenter.messages.sink { notice in
            if notice.kind == .warning {
                failureDetail = notice.detail
                failed.fulfill()
            }
        }
        defer { observation.cancel() }
        await model.initialize(forFirstLaunch: true)
        await model.refreshPredownloadAvailability(for: type)
        let queued = ScheduledTask(type: .gamePredownload, gameId: game.id)
        XCTAssertEqual(GameDownloadMeterPresentation(launcherTask: queued, tick: nil)?.status, L10n.text("等待执行"))

        let request = expectation(description: "Metadata request in flight")
        let gate = DispatchGroup()
        gate.enter()
        MockURLProtocol.configure { _ in
            request.fulfill()
            return .init(data: Data("unreadable manifest".utf8), deliveryGate: gate)
        }
        do {
            defer { gate.leave() }
            await model.startPredownload(for: game.id)
            await fulfillment(of: [request], timeout: 5)
            let task = try XCTUnwrap(model.gameDownloadTasks[game.id])
            let meter = try XCTUnwrap(GameDownloadMeterPresentation(launcherTask: task, tick: model.gameDownloadProgress[game.id]))
            XCTAssertEqual(meter.status, L10n.text("正在获取预下载清单"))
            XCTAssertNil(meter.percentage)
        }
        await fulfillment(of: [failed], timeout: 5)
        let interrupted = try XCTUnwrap(model.gameDownloadTasks[game.id])
        XCTAssertEqual(interrupted.state, .failed)
        let cause = try XCTUnwrap(interrupted.error)
        XCTAssertEqual(failureDetail, type.displayName + "\n" + L10n.text(cause))
        XCTAssertTrue(model.canResumeGameDownload(for: game.id))

        // Replace the MockURLProtocol response used by the scheduler's existing session.
        let restoredService = try makeSophonInstallerSession(files: [:], deletions: ["removed.bin": Data("old".utf8)],
            branchGameID: type.definition.mainlandGameID, branchBiz: type.definition.mainlandBiz,
            branchVersion: "1.0.0", preDownloadVersion: "9.9.0")
        defer { restoredService.invalidateAndCancel() }
        await model.resumeGameDownload(for: game.id)
        let retry = try XCTUnwrap(model.gameDownloadTasks[game.id])
        XCTAssertNotEqual(retry.id, interrupted.id)
        let completed = try await waitForTask(retry.id, scheduler: fixture.scheduler)
        XCTAssertEqual(completed.outcome, "gamePredownloaded", completed.error ?? "")
        XCTAssertNil(GameDownloadMeterPresentation(launcherTask: completed, tick: nil))
        XCTAssertEqual(try String(contentsOf: exe, encoding: .utf8), "installed")
    }

    func testGameDownloadMeterUsesAggregateBytesInsteadOfPhasePercentages() {
        let gameID = GameType.genshinImpact.rawValue
        var task = ScheduledTask(type: .gamePredownload, gameId: gameID)
        task.state = .running
        task.phaseDescription = L10n.text("正在预下载差分资源（阶段进度，%@/%@ 组）", "2", "4")
        task.progress = 0.8
        let tick = TaskProgress(taskId: task.id, phase: task.phaseDescription, progress: 0.8, statusText: "",
                                download: .init(bytesReceived: 427, totalBytes: 1000, speed: 50))
        let active = GameDownloadMeterPresentation(task: task, tick: tick)
        XCTAssertEqual(active.title, L10n.text("预下载"))
        XCTAssertEqual(active.fraction, 0.427)
        XCTAssertEqual(active.percentage, 0.42.formatted(.percent.precision(.fractionLength(0)).locale(L10n.locale)))
        XCTAssertNotNil(active.amount)
        XCTAssertNil(active.status)
        XCTAssertFalse(GameDownloadMeterPresentation.isTransferring(task, tick: tick), "Cached bytes are not a network transfer")
        let networkTick = TaskProgress(taskId: task.id, phase: task.phaseDescription, progress: 0.8, statusText: "",
                                       download: .init(bytesReceived: 427, totalBytes: 1000, speed: 0, isTransferring: true))
        XCTAssertTrue(GameDownloadMeterPresentation.isTransferring(task, tick: networkTick))

        task.phaseDescription = "正在获取预下载清单"
        XCTAssertNil(GameDownloadMeterPresentation(task: task, tick: tick).fraction)
        XCTAssertFalse(GameDownloadMeterPresentation.isTransferring(task, tick: networkTick), "An earlier phase must not supply stale transfer data")
        task.phaseDescription = "正在暂停…"
        let stoppingTick = TaskProgress(taskId: task.id, phase: L10n.text(task.phaseDescription), progress: 0.8,
                                        statusText: "", download: networkTick.download)
        XCTAssertFalse(GameDownloadMeterPresentation.isTransferring(task, tick: stoppingTick))
        task.state = .cancelled
        let paused = GameDownloadMeterPresentation(task: task, tick: tick)
        XCTAssertEqual(paused.status, L10n.text("已暂停"))
        XCTAssertEqual(paused.fraction, active.fraction)
        XCTAssertEqual(paused.amount, active.amount)
        XCTAssertFalse(GameDownloadMeterPresentation.isTransferring(task, tick: networkTick))

        task.state = .completed
        let completed = GameDownloadMeterPresentation(task: task)
        XCTAssertEqual(completed.status, L10n.text("已完成"))
        XCTAssertNil(completed.amount)
        XCTAssertNil(completed.fraction)

        var update = ScheduledTask(type: .gameUpdate, gameId: gameID)
        update.state = .running
        update.phaseDescription = "正在下载本批完整资源"
        update.progress = 0.99
        let fallback = TaskProgress(taskId: update.id, phase: L10n.text(update.phaseDescription), progress: 0.99,
                                    statusText: "", download: .init(bytesReceived: 99, totalBytes: 100, speed: 0))
        let installing = GameDownloadMeterPresentation(task: update, tick: fallback)
        XCTAssertEqual(installing.title, L10n.text("游戏资源"))
        XCTAssertEqual(installing.status, L10n.text("安装中"))
        XCTAssertNil(installing.fraction)
        XCTAssertNil(installing.amount)
        let fallbackTransfer = TaskProgress(taskId: update.id, phase: L10n.text(update.phaseDescription), progress: 0.99,
                                            statusText: "", download: .init(bytesReceived: 99, totalBytes: 100, speed: 0, isTransferring: true))
        XCTAssertTrue(GameDownloadMeterPresentation.isTransferring(update, tick: fallbackTransfer))
        XCTAssertEqual(GameDownloadMeterPresentation(task: update, tick: fallbackTransfer).fraction, 0.99)
    }

    func testLauncherFailureCardOccupiesSpaceOnlyWhenPresent() {
        let size = LauncherControlMetrics.actionSize
        let toasts = ToastCenter()
        func height(error: String?) -> CGFloat {
            let content = Color.clear.frame(width: size.width, height: size.height)
                .launcherFailurePresenter(toasts, error: error, dismissError: {})
            return NSHostingView(rootView: content).fittingSize.height
        }

        XCTAssertEqual(height(error: nil), size.height, accuracy: 0.5)
        XCTAssertGreaterThan(height(error: "Failed to launch the game"), size.height)
    }

    func testPartialUpdatePrimaryActionContinuesUpdateInsteadOfLaunchingGame() async throws {
        var game = gameForDownloadPresentation()
        game.state = .gameUpdating
        let fixture = try await makeScheduler(games: [game])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        await model.initialize()
        model.selectGame(id: game.id)
        XCTAssertEqual(model.primaryButtonState.label, L10n.text("继续更新"))
        XCTAssertEqual(model.primaryButtonState.action, .recoverGame)
        XCTAssertTrue(model.primaryButtonState.isEnabled)
        var task = ScheduledTask(type: .gameUpdate, gameId: game.id)
        task.state = .running
        task.phaseDescription = "正在分批安装游戏文件"
        task.progress = 0.4
        await model.projectGameDownload(task)
        XCTAssertNil(model.primaryButtonState.action)
        XCTAssertNil(model.primaryOperationProgress)
        XCTAssertTrue(GameDownloadPresentation.canPause(task))
        XCTAssertEqual(model.operationProgress(for: task).fraction, 0.4)
        task.phaseDescription = ScheduledTask.sophonCommitPhaseDescription
        task.revision += 1
        await model.projectGameDownload(task)
        XCTAssertNil(model.primaryButtonState.action)
        XCTAssertFalse(GameDownloadPresentation.canPause(task))

        task.state = .cancelled
        XCTAssertTrue(GameDownloadPresentation.canResume(task, for: game))
        XCTAssertFalse(GameDownloadPresentation.resultConfirmed(for: task, game: game))
    }

    func testDownloadControlsLeaveVerifiedInstallAvailableForLaunch() async throws {
        var game = gameForDownloadPresentation()
        game.state = .updateAvailable
        let fixture = try await makeScheduler(games: [game])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        await model.initialize()
        model.selectGame(id: game.id)
        XCTAssertTrue(model.canStartGameUpdate(for: game.id))
        for type in [ScheduledTaskType.gamePredownload, .gameUpdate] {
            var task = ScheduledTask(type: type, gameId: game.id)
            task.state = .running
            task.phaseDescription = "正在下载游戏资源"
            task.progress = 0.35
            await model.projectGameDownload(task)
            XCTAssertEqual(model.primaryButtonState.action, .launch)
            XCTAssertNil(model.primaryOperationProgress)
            XCTAssertNil(model.primaryDetail)
            XCTAssertEqual(model.operationProgress(for: task).fraction, 0.35)
            XCTAssertTrue(GameDownloadPresentation.canPause(task))
            XCTAssertFalse(model.canStartGameUpdate(for: game.id))
        }
    }

    func testFreshDownloadHasIndependentPauseAndNoLaunchAction() async throws {
        var game = gameForDownloadPresentation()
        game.state = .notInstalled
        game.location = nil
        game.version = nil
        let fixture = try await makeScheduler(games: [game])
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger)
        await model.initialize()
        model.selectGame(id: game.id)
        XCTAssertEqual(model.primaryButtonState.action, .locate)
        var task = ScheduledTask(type: .gameInstall, gameId: game.id,
                                 context: ["installBookmark": Data([1]).base64EncodedString()])
        task.state = .running
        task.phaseDescription = "正在获取官方游戏清单"
        task.progress = 0.5
        await model.projectGameDownload(task)
        XCTAssertEqual(model.primaryButtonState.label, L10n.text(task.phaseDescription))
        XCTAssertNil(model.primaryButtonState.action)
        XCTAssertNil(model.primaryOperationProgress)
        XCTAssertTrue(GameDownloadPresentation.canPause(task))
        XCTAssertEqual(model.operationProgress(for: task).fraction, 0.5)

        for state in [ScheduledTaskState.cancelled, .failed] {
            task.state = state
            task.revision += 1
            await model.projectGameDownload(task)
            XCTAssertEqual(model.primaryButtonState.action, .resumeDownload)
            XCTAssertEqual(model.primaryButtonState.label, L10n.text("继续安装"))
        }
        var missingBookmark = ScheduledTask(type: .gameInstall, gameId: game.id)
        missingBookmark.state = .failed
        await model.projectGameDownload(missingBookmark)
        XCTAssertEqual(model.primaryButtonState.action, .chooseInstallationDirectory)
    }

    private func gameForDownloadPresentation(
        type: GameType = .genshinImpact,
        uapc: String? = nil,
        channel: String = "1",
        cps: String = "mihoyo"
    ) -> Game {
        let evidence = VersionChecker.LocalEvidence(
            gameVersion: "1.0.0", channel: channel, subChannel: "1", cps: cps, sdkVersion: nil,
            configFields: uapc.map { [.init(section: "General", key: "uapc", value: $0)] } ?? []
        )
        return Game(
            id: type.rawValue, type: type,
            location: GameLocation(gameID: type.rawValue, bookmarkData: Data("invalid-ui-fixture".utf8),
                                   lastKnownPath: "/tmp/miplay-ui-download-fixture/\(type.rawValue)",
                                   scope: .readWrite, resolutionState: .resolvable),
            state: .installed, version: "1.0.0",
            lastMetadata: GameMetadata(gameID: type.rawValue, latestVersion: "2.0.0", outcome: .updateAvailable, localEvidence: evidence),
            lastLaunchDate: nil, solutionApplications: []
        )
    }

    func testBackgroundTransitionKeepsOldPixelsUntilReplacementImageIsMounted() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstURL = directory.appendingPathComponent("first.webp")
        let secondURL = directory.appendingPathComponent("second.webp")
        try Self.backgroundWebPFixture.write(to: firstURL)
        try Self.backgroundWebPFixture.write(to: secondURL)
        let transition = BackgroundTransition()
        transition.update(media: .init(imagePath: firstURL.path), animated: false, shouldPlay: false)
        try await waitForBackgroundSurface { transition.current != nil }
        let first = try XCTUnwrap(transition.current)
        try FileManager.default.removeItem(at: firstURL)

        transition.update(media: .init(imagePath: secondURL.path), animated: false, shouldPlay: false)
        try await waitForBackgroundSurface { transition.incoming != nil }
        let second = try XCTUnwrap(transition.incoming)
        XCTAssertTrue(transition.isVisible(first.id))
        XCTAssertNotNil(transition.current?.artwork.image)
        XCTAssertFalse(transition.isVisible(second.id))
        XCTAssertNotNil(second.artwork.image)
        transition.stillMounted(for: second.id)
        XCTAssertEqual(transition.current?.id, second.id)
        XCTAssertNil(transition.incoming)
    }

    func testBackgroundTransitionRejectsStaleVideoAfterReplacementRequest() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("poster.webp")
        try Self.backgroundWebPFixture.write(to: image)
        let transition = BackgroundTransition()
        transition.update(media: .init(imagePath: image.path, videoPath: directory.appendingPathComponent("a.mp4").path),
                          animated: false, shouldPlay: false)
        try await waitForBackgroundSurface { transition.incoming != nil }
        let first = try XCTUnwrap(transition.incoming)
        let poster = try XCTUnwrap(transition.current)
        XCTAssertNil(poster.video)

        transition.update(media: .init(imagePath: image.path, videoPath: directory.appendingPathComponent("b.mp4").path),
                          animated: false, shouldPlay: false)
        try await waitForBackgroundSurface { transition.incoming != nil }
        let second = try XCTUnwrap(transition.incoming)
        XCTAssertFalse(transition.isVisible(second.id))
        transition.stillMounted(for: second.id)
        transition.firstFrameReady(for: first.id)
        XCTAssertEqual(transition.current?.id, poster.id)
        transition.firstFrameReady(for: second.id)
        XCTAssertEqual(transition.current?.id, second.id)
    }

    private func waitForBackgroundSurface(_ isReady: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !isReady(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    func testPrimaryButtonAndSettingsAccessibilityContractsAreStable() {
        let enabled = LibraryViewModel.PrimaryButtonState.enabled(label: "启动游戏", action: .launch)
        XCTAssertTrue(enabled.isEnabled)
        XCTAssertEqual(enabled.label, "启动游戏")
        if case .launch = enabled.action {
            // Expected action mapping.
        } else {
            XCTFail("Expected launch action")
        }

        let failed = LibraryViewModel.PrimaryButtonState.enabled(label: "启动游戏", action: .launch)
        XCTAssertTrue(failed.isEnabled)
        XCTAssertEqual(failed.label, "启动游戏")
        XCTAssertEqual(GameStateMachine().suggestedAction(for: .launchFailed), L10n.text("启动游戏"))

        let disabled = LibraryViewModel.PrimaryButtonState.disabled("启动中…")
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(disabled.label, "启动中…")
        XCTAssertNil(disabled.action)

        let items: [SettingsSidebarItem] = [.general, .graphicsComponents, .wineEnvironment] + SettingsSidebarItem.gameItems + [.about]
        XCTAssertEqual(SettingsSidebarItem.gameItems.map(\.gameType), GameType.allCases.map(Optional.some))
        XCTAssertEqual(Set(items).count, GameType.allCases.count + 4)
        for item in items {
            XCTAssertFalse(item.sidebarTitle.isEmpty)
            XCTAssertFalse(item.title.isEmpty)
            let glyph = NSImage(named: item.iconAsset)
            XCTAssertEqual(glyph?.size, NSSize(width: 18, height: 18), item.iconAsset)
        }
        XCTAssertEqual(SettingsSidebarItem.game(.genshinImpact).sidebarTitle, L10n.text("原神"))
        XCTAssertEqual(SettingsSidebarItem.game(.honkaiStarRail).sidebarTitle, L10n.text("星穹铁道"))
        XCTAssertEqual(SettingsSidebarItem.game(.zenlessZoneZero).sidebarTitle, L10n.text("绝区零"))
        XCTAssertEqual(SettingsSidebarItem.game(.honkaiStarRail).title, L10n.text("崩坏：星穹铁道"))
        XCTAssertNil(SettingsSidebarItem.general.gameType)
        XCTAssertNil(SettingsSidebarItem.graphicsComponents.gameType)
        XCTAssertNil(SettingsSidebarItem.wineEnvironment.gameType)
        XCTAssertNil(SettingsSidebarItem.about.gameType)
    }

    func testWineReadinessRequiresSharedPrefixBeforeWineReady() async throws {
        let appSupport = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: appSupport) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: appSupport)
        let persistence = PersistenceStore(baseURL: try makeTemporaryDirectory())
        let process = ProcessManager()
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let pair = try makeFixedWineRuntimePair(appSupport: appSupport, createPrefix: false)
        try await persistence.writeAppData(AppData(
            managedWineRuntime: pair.runtime,
            sharedWinePrefix: pair.prefix
        ))

        let downloader = WineVersionDownloader(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            processManager: process,
            logWriter: logger
        )
        let provider = WineRuntimeProvider(processManager: process, fileSystemRepository: fileSystem)
        let manager = WineVersionManager(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            persistenceStore: persistence,
            wineVersionDownloader: downloader,
            logWriter: logger,
            wineRuntimeProvider: provider
        )
        await manager.initialize()

        guard case .prefixNotReady(gameID: nil) = await manager.checkReadiness() else {
            return XCTFail("Settings readiness must not report ready without the shared prefix")
        }

        let prefix = appSupport.appendingPathComponent("WinePrefixes/shared", isDirectory: true)
        try FileManager.default.createDirectory(
            at: prefix.appendingPathComponent("drive_c", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: prefix.appendingPathComponent("dosdevices", isDirectory: true),
            withIntermediateDirectories: true
        )
        guard case .ready = await manager.checkReadiness() else {
            return XCTFail("A verified shared prefix should complete Wine readiness")
        }
    }

    func testManagedWineStagingRejectsOutsideAndSymlinkDestinations() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stagingRoot = root.appendingPathComponent("WineVersions/.staging", isDirectory: true)
        let inside = stagingRoot.appendingPathComponent("task", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let staging = try WineVersionDownloader.ManagedStaging(rootURL: stagingRoot, directoryURL: inside)
        XCTAssertEqual(staging.directoryURL.lastPathComponent, "task")

        XCTAssertThrowsError(
            try WineVersionDownloader.ManagedStaging(rootURL: stagingRoot, directoryURL: outside)
        )

        let symlink = stagingRoot.appendingPathComponent("symlink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)
        XCTAssertThrowsError(
            try WineVersionDownloader.ManagedStaging(rootURL: stagingRoot, directoryURL: symlink)
        )
    }

    func testWineArchiveWrapperDirectoryIsDetected() {
        let fileSystem = GameFileSystemRepository()
        let downloader = WineVersionDownloader(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            processManager: ProcessManager(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        let wrapped = "wine/\nwine/bin/\nwine/bin/wine\n"
        let rooted = "bin/\nbin/wine\n"

        XCTAssertEqual(downloader.archiveWrapperDirectory(from: wrapped), "wine")
        XCTAssertNil(downloader.archiveWrapperDirectory(from: rooted))
    }

    func testWineExtractionRejectsArchiveOutsideManagedStagingWithoutDeletingIt() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: root)
        let logger = LogWriter(fileSystemRepository: fileSystem)
        let downloader = WineVersionDownloader(
            networkProvider: NetworkDownloadProvider(),
            fileSystemRepository: fileSystem,
            processManager: ProcessManager(),
            logWriter: logger
        )
        let stagingRoot = root.appendingPathComponent("WineVersions/.staging", isDirectory: true)
        let destination = stagingRoot.appendingPathComponent("task", isDirectory: true)
        let archive = root.appendingPathComponent("outside.tar.xz")
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try Data("not an archive".utf8).write(to: archive)

        do {
            _ = try await downloader.extractArchive(archivePath: archive.path, to: destination.path)
            XCTFail("Expected archive boundary rejection")
        } catch let error as WineVersionDownloader.DownloaderError {
            guard case .extractionFailed(let detail) = error else {
                return XCTFail("Unexpected extraction error: \(error)")
            }
            XCTAssertEqual(detail, L10n.text("归档文件不在托管 staging 内: %@", archive.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testSettingsWineStatusPreservesReadinessSemantics() {
        XCTAssertEqual(SettingsViewModel.WineStatusText.notSelected.label, L10n.text("未选择托管 Wine"))
        XCTAssertEqual(SettingsViewModel.WineStatusText.notDownloaded.label, L10n.text("未下载托管 Wine"))
        XCTAssertEqual(SettingsViewModel.WineStatusText.prefixNotReady(gameID: nil).label, L10n.text("游戏前缀未就绪"))
        XCTAssertEqual(SettingsViewModel.WineStatusText.error("binary").label, L10n.text("运行环境错误: %@", "binary"))
    }

    func testVolumeCapacityFallsBackOnExFATWithoutTreatingUnknownAsFull() {
        // Values observed on a mounted exFAT game library.
        let free = 1_701_104_844_800, total = 2_000_125_296_640
        for important: Int64? in [0, nil] {
            let measured = SystemEnvironmentDetector.volumeCapacity(important: important, available: free, total: total)
            XCTAssertEqual(measured?.free, UInt64(free))
            XCTAssertEqual(measured?.total, UInt64(total))
        }
        XCTAssertEqual(SystemEnvironmentDetector.volumeCapacity(important: 0, available: 0, total: total)?.free, 0)
        XCTAssertNil(SystemEnvironmentDetector.volumeCapacity(important: 0, available: nil, total: total))
        XCTAssertEqual(SystemEnvironmentDetector.volumeCapacity(important: 200, available: 100, total: 1000)?.free, 200)
    }

    func testSystemEnvironmentDetectorExposesAboutThisMacFields() {
        let detector = SystemEnvironmentDetector()
        XCTAssertFalse(detector.getMachineName().isEmpty, "Expected system-provided machine name")
        XCTAssertFalse(detector.getChipName().isEmpty, "Expected system-provided chip name")
        XCTAssertFalse(detector.getModelIdentifier().isEmpty, "Expected hardware model identifier")
        XCTAssertFalse(detector.getPhysicalMemoryText().isEmpty, "Expected readable physical memory")
        XCTAssertFalse(detector.getOSVersion().isEmpty, "Expected macOS product version")

        let info = detector.getSystemInfo()
        XCTAssertEqual(info.machineName, detector.getMachineName())
        XCTAssertEqual(info.chipName, detector.getChipName())
        XCTAssertEqual(info.modelIdentifier, detector.getModelIdentifier())
        XCTAssertEqual(info.physicalMemoryText, detector.getPhysicalMemoryText())
        XCTAssertGreaterThan(info.physicalMemory, 0)
    }

    /// 用户指令：设置窗口打开时点击主窗口，不仅要切换焦点，还要关闭设置窗口。
    /// 其它窗口获得焦点时设置窗口保持打开；主窗口获得焦点时关闭。
    func testSettingsWindowClosesWhenMainWindowTakesFocus() {
        final class RecordingWindow: NSWindow {
            var closeCount = 0
            override func close() {
                closeCount += 1
                super.close()
            }
        }

        let delegate = AppDelegate()
        let mainWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 688),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let settingsWindow = RecordingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 448),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        delegate.registerMainWindow(mainWindow)
        delegate.registerSettingsWindow(settingsWindow)
        // 程序化创建的窗口默认 `isReleasedWhenClosed = true`，在测试里 `close()`
        // 会与 ARC 的强引用冲突（over-release 崩溃）。
        for window in [mainWindow, settingsWindow, otherWindow] {
            window.isReleasedWhenClosed = false
        }

        // 其它窗口获得焦点：设置窗口保持打开。
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: otherWindow)
        XCTAssertEqual(settingsWindow.closeCount, 0)

        // 主窗口获得焦点：设置窗口关闭。
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: mainWindow)
        XCTAssertEqual(settingsWindow.closeCount, 1, "点击主窗口必须关闭设置窗口")
    }

    func testSettingsActivationDoesNotRetakeMainOrKeyboardFocusAndMovesToCurrentSpace() async {
        // Settings keeps keyboard input without taking the main-window role.
        // Drain already queued notification work so the former asynchronous
        // makeMain workaround would also be detected by this regression test.
        final class RecordingWindow: NSWindow {
            var simulatedVisibility = true
            var simulatedKey = false
            var simulatedActiveSpace = true
            var makeMainCount = 0
            var makeKeyCount = 0
            override var isVisible: Bool { simulatedVisibility }
            override var isKeyWindow: Bool { simulatedKey }
            override var isOnActiveSpace: Bool { simulatedActiveSpace }
            override func makeMain() { makeMainCount += 1 }
            override func makeKey() { makeKeyCount += 1 }
            override func close() { simulatedVisibility = false }
        }
        let delegate = AppDelegate()
        let mainWindow = RecordingWindow()
        let settingsWindow = RecordingWindow()
        settingsWindow.simulatedKey = true
        settingsWindow.collectionBehavior.insert(.canJoinAllSpaces)
        delegate.registerMainWindow(mainWindow)
        delegate.registerSettingsWindow(settingsWindow)
        // 重复注册不应导致通知被处理多次。
        delegate.registerSettingsWindow(settingsWindow)
        XCTAssertTrue(settingsWindow.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(settingsWindow.collectionBehavior.contains(.canJoinAllSpaces))

        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: settingsWindow)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(mainWindow.makeMainCount, 0, "玻璃外观不能通过重新切换 main 来恢复")
        XCTAssertEqual(mainWindow.makeKeyCount, 0, "保留活动外观不能抢走设置窗口的键盘焦点")
        XCTAssertTrue(settingsWindow.isKeyWindow)
        XCTAssertTrue(settingsWindow.isVisible)

        delegate.toggleSettings { XCTFail("设置已打开时应关闭") }
        XCTAssertFalse(settingsWindow.isVisible)
        var requestedOpen = false
        delegate.toggleSettings { requestedOpen = true }
        XCTAssertTrue(requestedOpen, "关闭后仍可再次打开设置")

        settingsWindow.simulatedVisibility = true
        settingsWindow.simulatedActiveSpace = false
        requestedOpen = false
        delegate.toggleSettings { requestedOpen = true }
        XCTAssertTrue(requestedOpen, "设置在其它桌面时应请求激活，带到当前桌面")
        XCTAssertTrue(settingsWindow.isVisible, "其它桌面中的可见设置不能被当作关闭操作")

        settingsWindow.simulatedActiveSpace = true
        NotificationCenter.default.post(name: NSWindow.didBecomeMainNotification, object: settingsWindow)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(mainWindow.makeMainCount, 0)
        XCTAssertEqual(mainWindow.makeKeyCount, 0)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: mainWindow)
        XCTAssertFalse(settingsWindow.isVisible, "点击主窗口仍应关闭设置")
    }

    func testSettingsPanelAcceptsKeyboardWithoutTakingMainWindowAndKeepsRegularWindowBehavior() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 448),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.collectionBehavior.insert(.canJoinAllSpaces)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.canBecomeKey)

        let delegate = AppDelegate()
        delegate.registerSettingsWindow(panel)
        delegate.registerSettingsWindow(panel)

        XCTAssertFalse(panel.canBecomeMain, "设置面板不能夺走主窗口的 main 状态后再恢复")
        XCTAssertTrue(panel.canBecomeKey, "设置内的文本框和快捷键必须正常接收输入")
        XCTAssertFalse(panel.isFloatingPanel)
        XCTAssertEqual(panel.level, .normal)
        XCTAssertFalse(panel.hidesOnDeactivate, "切换到其它应用时设置仍应保留")
        XCTAssertTrue(panel.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
    }

    func testSettingsTooltipsCollapseLineBreaks() {
        XCTAssertEqual(SettingsFormStyle.singleLineHelp("  第一行\r\n  \n第二行\u{2028}第三行 "), "第一行 第二行 第三行")
        XCTAssertEqual(SettingsFormStyle.singleLineHelp("Metal HUD"), "Metal HUD")
    }

    func testSettingsChromeHidesToolbarAndKeepsNativeButtonsAndPanelRole() throws {
        let panel = NSPanel(
            contentRect: NSRect(x: 100, y: 200, width: 800, height: 448),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .utilityWindow, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.isReleasedWhenClosed = false
        let delegate = AppDelegate()
        delegate.registerSettingsWindow(panel)
        let originalFrame = panel.frame
        let controls: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let actions = controls.map { panel.standardWindowButton($0)?.action }

        // A reused panel may still carry toolbar chrome from its previous presentation.
        panel.toolbar = NSToolbar(identifier: "PreviousSettingsToolbar")
        panel.setFrame(originalFrame, display: false)
        for _ in 0..<3 {
            SettingsWindowChrome.configure(panel)
            panel.layoutIfNeeded()
        }

        XCTAssertEqual(panel.frame, originalFrame)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(panel.styleMask.contains(.utilityWindow))
        XCTAssertTrue(panel.styleMask.contains(.fullSizeContentView))
        XCTAssertNil(panel.toolbar)
        XCTAssertEqual(panel.titleVisibility, .hidden)
        XCTAssertTrue(panel.titlebarAppearsTransparent)
        XCTAssertEqual(NSWindow.frameRect(forContentRect: NSRect(origin: .zero, size: SettingsWindowChrome.contentSize),
                                          styleMask: .titled).size, NSSize(width: 800, height: 500))
        XCTAssertEqual(panel.titlebarSeparatorStyle, .none)

        for (index, type) in controls.enumerated() {
            let button = try XCTUnwrap(panel.standardWindowButton(type))
            let rect = button.convert(button.bounds, to: nil)
            XCTAssertEqual(rect.size, NSSize(width: 14, height: 14))
            XCTAssertFalse(button.isHidden)
            XCTAssertEqual(rect.minX, 23 + CGFloat(index) * 23, accuracy: 0.5)
            XCTAssertEqual(panel.frame.height - rect.maxY, 23, accuracy: 0.5)
            let frameView = try XCTUnwrap(panel.contentView?.superview)
            let lowerEdge = frameView.convert(NSPoint(x: rect.midX, y: rect.minY + 2), from: nil)
            XCTAssertTrue(frameView.hitTest(lowerEdge) === button)
            XCTAssertTrue(button.target as? NSWindow === panel)
            XCTAssertEqual(button.action, actions[index], "Use the system window-control actions")
        }
    }

}

private actor PredownloadOfferProbe {
    enum Result {
        case offer(String?)
        case unavailable
    }

    private var results: [GameType: Result] = [:]

    func set(_ result: Result, for game: GameType) {
        results[game] = result
    }

    func lookup(_ game: GameType) throws -> String? {
        switch results[game] ?? .offer(nil) {
        case .offer(let version): return version
        case .unavailable: throw URLError(.notConnectedToInternet)
        }
    }
}

private actor PredownloadRefreshProbe {
    private(set) var calls = 0
    func lookup(_ type: GameType) -> String? {
        calls += 1
        return type == .genshinImpact ? "1.4.0" : nil
    }
}

@MainActor extension MiPlayCoreTests {
    func testForegroundRefreshIsThrottledAndDoesNotDuplicatePendingChecks() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        let bookmark = Data([1])
        let location = GameLocation(gameID: GameType.genshinImpact.rawValue, bookmarkData: bookmark,
                                    lastKnownPath: directory.path, scope: .readOnly, resolutionState: .resolvable)
        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: location,
                        state: .installed, version: "1.2.3", lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game], latestVersions: [.genshinImpact: "1.3.0"],
                                              bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) }, refresh: { _, _ in bookmark },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        let probe = PredownloadRefreshProbe()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { type, _ in await probe.lookup(type) })

        // Returning to the app before initialization must not start work.
        await model.refreshUpdatesOnActivation()
        let beforeInitialization = await fixture.scheduler.allTaskSnapshots()
        XCTAssertTrue(beforeInitialization.isEmpty)
        await model.initialize()
        let initialChecks = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
        let first = try XCTUnwrap(initialChecks.first)
        _ = try await waitForTask(first.id, scheduler: fixture.scheduler)
        for _ in 0..<300 {
            if model.gamePredownloadVersions[game.id] == "1.4.0",
               model.startupLogLines.contains(where: { $0.step == "version" && $0.status == .succeeded }),
               model.startupLogLines.contains(where: { $0.step == "predownload" && $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let versionLog = model.startupLogLines.filter { $0.step == "version" }
        XCTAssertEqual(versionLog.map(\.status), [.background, .succeeded])
        XCTAssertEqual(versionLog.last?.message, "Game update available")
        let predownloadLog = model.startupLogLines.filter { $0.step == "predownload" }
        XCTAssertEqual(predownloadLog.map(\.status), [.background, .succeeded])
        XCTAssertEqual(predownloadLog.last?.message, "Pre-download 1.4.0 available")
        let initialLookupCount = await probe.calls
        XCTAssertEqual(initialLookupCount, 1)
        let start = try XCTUnwrap(model.lastAutomaticVersionRefresh)

        await model.refreshUpdatesOnActivation(now: start.advanced(by: .seconds(299)))
        let beforeIntervalCalls = await probe.calls
        let beforeIntervalChecks = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
        XCTAssertEqual(beforeIntervalCalls, initialLookupCount)
        XCTAssertEqual(beforeIntervalChecks.count, 1)

        await model.refreshUpdatesOnActivation(now: start.advanced(by: .seconds(301)))
        let afterRefresh = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
        XCTAssertEqual(afterRefresh.count, 2)
        _ = try await waitForTask(try XCTUnwrap(afterRefresh.first { $0.id != first.id }).id, scheduler: fixture.scheduler)
        let afterRefreshCalls = await probe.calls
        XCTAssertEqual(afterRefreshCalls, initialLookupCount + 1)
        await model.refreshUpdatesOnActivation(now: start.advanced(by: .seconds(302)))
        let repeatedCalls = await probe.calls
        XCTAssertEqual(repeatedCalls, initialLookupCount + 1)

        // A pending check blocked behind an active predownload remains the
        // single queued check across further activation events.
        let blocker = ScheduledTask(type: .gamePredownload, gameId: game.id)
        await fixture.scheduler.lockResources(for: blocker)
        let pending = try await fixture.scheduler.enqueueReceipt(type: .versionCheck, gameId: game.id)
        let pendingSnapshot = try await fixture.scheduler.taskSnapshot(id: pending.taskID)
        XCTAssertEqual(pendingSnapshot.state, .pending)
        async let firstRegistrationCheck: Void = model.scheduleAutomaticVersionCheck(for: game.id)
        async let secondRegistrationCheck: Void = model.scheduleAutomaticVersionCheck(for: game.id)
        _ = await (firstRegistrationCheck, secondRegistrationCheck)
        await model.refreshUpdatesOnActivation(now: start.advanced(by: .seconds(602)))
        let pendingChecks = await fixture.scheduler.allTaskSnapshots().filter {
            $0.type == .versionCheck && ($0.state == .pending || $0.state == .running)
        }
        XCTAssertEqual(pendingChecks.count, 1)
        XCTAssertEqual(pendingChecks.first?.id, pending.taskID)
        let finalCalls = await probe.calls
        XCTAssertEqual(finalCalls, initialLookupCount + 2)
        await fixture.scheduler.unlockResources(for: blocker)
        await fixture.scheduler.schedule()
        _ = try await waitForTask(pending.taskID, scheduler: fixture.scheduler)

        let checksBeforePoll = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
        await model.refreshAutomaticPredownloads(now: start.advanced(by: .seconds(901)))
        let callsBeforeDue = await probe.calls
        XCTAssertEqual(callsBeforeDue, finalCalls)

        await model.refreshAutomaticPredownloads(now: start.advanced(by: .seconds(902)))
        let callsAfterPoll = await probe.calls
        XCTAssertEqual(callsAfterPoll, finalCalls + 1)
        let checksAfterPoll = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
        XCTAssertEqual(checksAfterPoll.count, checksBeforePoll.count)

        await model.refreshUpdatesOnActivation(now: start.advanced(by: .seconds(903)))
        let callsAfterActivation = await probe.calls
        XCTAssertEqual(callsAfterActivation, callsAfterPoll)
    }

    func testLocatingGameChecksVersionWithoutWaitingForForegroundRefresh() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        let selected: URL
        do {
            let bookmark = try directory.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            var stale = false
            selected = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard selected.startAccessingSecurityScopedResource() else {
                throw XCTSkip("测试宿主无法为临时目录取得原生授权")
            }
            selected.stopAccessingSecurityScopedResource()
        } catch let skipped as XCTSkip { throw skipped }
        catch { throw XCTSkip("测试宿主无法创建原生目录授权：\(error.localizedDescription)") }

        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: nil,
                        state: .notInstalled, version: nil, lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game], latestVersions: [.genshinImpact: "1.3.0"])
        let probe = PredownloadRefreshProbe()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { type, _ in await probe.lookup(type) })
        await model.initialize()
        await model.locateGame(type: .genshinImpact, selectedURL: selected)
        var checks: [ScheduledTask] = []
        for _ in 0..<300 {
            checks = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
            if !checks.isEmpty, model.gamePredownloadVersions[game.id] == "1.4.0" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(checks.count, 1)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        _ = try await waitForTask(try XCTUnwrap(checks.first).id, scheduler: fixture.scheduler)
        let registered = await fixture.registry.getGame(by: game.id)
        XCTAssertEqual(registered?.state, .updateAvailable)
    }

    func testCompletedInstallationTriggersDiscoveryOnlyOnce() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        let location = try GameFileSystemRepository().makeGameLocation(gameID: GameType.genshinImpact.rawValue, for: directory)
        let game = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: location,
                        state: .installed, version: "1.2.3", lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game], latestVersions: [.genshinImpact: "1.3.0"])
        let probe = PredownloadRefreshProbe()
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { type, _ in await probe.lookup(type) })
        await model.initialize()
        let initialTasks = await fixture.scheduler.allTaskSnapshots()
        let first = try XCTUnwrap(initialTasks.first { $0.type == .versionCheck })
        _ = try await waitForTask(first.id, scheduler: fixture.scheduler)
        for _ in 0..<300 {
            if model.gamePredownloadVersions[game.id] == "1.4.0" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let initialCalls = await probe.calls
        XCTAssertEqual(initialCalls, 1)

        var installed = ScheduledTask(type: .gameInstall, gameId: game.id)
        installed.state = .completed
        installed.outcome = "gameInstalled"
        await model.projectGameDownload(installed)
        await model.projectGameDownload(installed)
        var checks: [ScheduledTask] = []
        for _ in 0..<300 {
            checks = await fixture.scheduler.allTaskSnapshots().filter { $0.type == .versionCheck }
            if checks.count >= 2, await probe.calls >= initialCalls + 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(checks.count, 2)
        let calls = await probe.calls
        XCTAssertEqual(calls, initialCalls + 1)
        _ = try await waitForTask(try XCTUnwrap(checks.first { $0.id != first.id }).id, scheduler: fixture.scheduler)
    }
}

private actor DelayedPredownloadSourceLookup {
    let started: XCTestExpectation
    private var oldResponse: CheckedContinuation<String?, Never>?
    private var released = false

    init(started: XCTestExpectation) {
        self.started = started
    }

    func lookup(_ source: String?) async -> String? {
        switch source {
        case "1.0.0":
            guard !released else { return "4.0.0" }
            return await withCheckedContinuation { continuation in
                oldResponse = continuation
                started.fulfill()
            }
        case "2.0.0": return "3.0.0"
        default: return nil
        }
    }

    func releaseOldResponse() {
        released = true
        oldResponse?.resume(returning: "4.0.0")
        oldResponse = nil
    }
}

@MainActor extension MiPlayCoreTests {
    func testPredownloadLookupDiscardsResponseForSupersededSourceVersion() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var game = gameForDownloadPresentation()
        let bookmark = Data([1])
        game.location = GameLocation(gameID: game.id, bookmarkData: bookmark, lastKnownPath: directory.path,
                                     scope: .readWrite, resolutionState: .resolvable)
        let resolver = BookmarkResolver(resolve: { _ in .init(url: directory, isStale: false) },
                                        refresh: { _, _ in bookmark }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver)
        let started = expectation(description: "The source 1.0.0 lookup is waiting for its response")
        let lookup = DelayedPredownloadSourceLookup(started: started)
        let model = LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                                     persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                                     logWriter: fixture.logger, predownloadLookup: { _, source in await lookup.lookup(source) })
        await model.refreshGames()
        let type = game.type
        let oldLookup = Task { await model.refreshPredownloadAvailability(for: type) }
        defer { Task { await lookup.releaseOldResponse() } }
        await fulfillment(of: [started], timeout: 2)

        try await fixture.registry.updateGameVersion(id: game.id, version: "2.0.0")
        await model.refreshGames()
        await model.refreshPredownloadAvailability(for: type)
        XCTAssertEqual(model.availablePredownloadVersion(for: game.id), "3.0.0")

        await lookup.releaseOldResponse()
        await oldLookup.value
        XCTAssertEqual(model.availablePredownloadVersion(for: game.id), "3.0.0")
    }
}
