import XCTest
import CryptoKit
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    func testDXMTDownloadDelegateMarksSizeLimitFailureSeparatelyFromUserCancellation() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: DXMTReleaseCatalog.releasesURL)
        let delegate = DXMTHTTPDelegate(expectedSize: 100)
        delegate.urlSession(session, downloadTask: task, didWriteData: 50, totalBytesWritten: 50, totalBytesExpectedToWrite: 100)
        XCTAssertFalse(delegate.limitExceeded)
        delegate.urlSession(session, downloadTask: task, didWriteData: 51, totalBytesWritten: 101, totalBytesExpectedToWrite: 100)
        XCTAssertTrue(delegate.limitExceeded)
        XCTAssertTrue(task.state == .canceling || task.state == .completed)

        let cancelled = session.downloadTask(with: DXMTReleaseCatalog.releasesURL)
        let ordinary = DXMTHTTPDelegate(expectedSize: 100)
        cancelled.cancel()
        XCTAssertFalse(ordinary.limitExceeded, "An actual user cancellation is not an integrity error")
    }

    func testDXMTReleaseCatalogSelectsBuiltinAssetsAndRejectsUntrustedMetadata() throws {
        let good = dxmtReleaseJSON(tag: "v0.80", digest: "sha256:" + String(repeating: "a", count: 64))
        var draft = dxmtReleaseJSON(tag: "v0.81"); draft["draft"] = true
        var beta = dxmtReleaseJSON(tag: "v0.81-rc.1"); beta["prerelease"] = true
        let badHost = dxmtReleaseJSON(tag: "v0.79", assetURL: "https://example.com/dxmt-v0.79-builtin.tar.gz")
        let wrongRepo = dxmtReleaseJSON(tag: "v0.78", assetURL: "https://github.com/other/dxmt/releases/download/v0.78/dxmt-v0.78-builtin.tar.gz")
        let badDigest = dxmtReleaseJSON(tag: "v0.77", digest: "sha256:broken")
        let data = try JSONSerialization.data(withJSONObject: [draft, beta, good, badHost, wrongRepo, badDigest, good])
        let result = try DXMTReleaseCatalog.parseAPI(data)
        XCTAssertEqual(result.map(\.tag), ["v0.81-rc.1", "v0.80"])
        XCTAssertTrue(result[0].isPrerelease)
        XCTAssertEqual(result[1].sha256, String(repeating: "a", count: 64))
        for text in [
            "http://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz",
            "https://user@github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz",
            "https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz?source=other",
            "https://github.com/3Shain/dxmt/releases/download/v0.80/../v0.80/dxmt-v0.80-builtin.tar.gz"
        ] {
            XCTAssertThrowsError(try DXMTReleaseCatalog.validate(.init(tag: "v0.80", isPrerelease: false,
                assetName: "dxmt-v0.80-builtin.tar.gz", assetURL: URL(string: text)!, assetSize: 123, sha256: nil)))
        }
        XCTAssertFalse(DXMTReleaseCatalog.allowedResponseURL(URL(string: "https://release-assets.githubusercontent.com.evil.test/asset")!))
        XCTAssertTrue(DXMTReleaseCatalog.allowedResponseURL(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/asset?sig=test")!))
    }

    func testDXMTReleaseRateLimitUsesOfficialPublicCatalogAndCachesIt() async throws {
        let counter = DXMTRequestCounter()
        let hash = String(repeating: "b", count: 64)
        let service = DXMTReleaseService(requestLoader: { request in
            let url = try XCTUnwrap(request.url)
            await counter.append(url)
            if url == DXMTReleaseCatalog.apiURL { return (Data(), dxmtHTTP(url, status: 403)) }
            if url == DXMTReleaseCatalog.feedURL {
                let feed = """
                <feed><entry><link rel="alternate" href="https://github.com/3Shain/dxmt/releases/tag/v0.80"/></entry>
                <entry><link rel="alternate" href="https://github.com/evil/dxmt/releases/tag/v99.0"/></entry></feed>
                """
                return (Data(feed.utf8), dxmtHTTP(url))
            }
            if url.path.contains("expanded_assets") {
                let html = """
                <li><a href="/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz">binary</a><span>sha256:\(hash)</span></li>
                <li><a href="/3Shain/dxmt/archive/refs/tags/v0.80.zip">source</a><span>sha256:\(String(repeating: "c", count: 64))</span></li>
                """
                return (Data(html.utf8), dxmtHTTP(url))
            }
            XCTAssertEqual(request.httpMethod, "HEAD")
            return (Data(), dxmtHTTP(url, headers: ["Content-Length": "12345"]))
        })
        let releases = try await service.fetchReleases()
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(releases.first?.assetSize, 12345)
        XCTAssertEqual(releases.first?.sha256, hash)
        let cached = try await service.fetchReleases()
        XCTAssertEqual(cached, releases)
        let count = await counter.urls.count
        XCTAssertEqual(count, 4, "Opening/retrying immediately must not hammer the limited API")
    }

    func testDXMTReleasePublicParsingDoesNotBorrowAnotherAssetsDigestOrFollowForeignFeed() throws {
        let hash = String(repeating: "a", count: 64)
        let html = """
        <li><a href="/3Shain/dxmt/releases/download/v0.80/unrelated.tar.gz">other</a>sha256:\(hash)</li>
        <li><a href="/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz">binary</a></li>
        """
        let result = try XCTUnwrap(DXMTReleaseCatalog.assetFromHTML(html, tag: "v0.80"))
        XCTAssertNil(result.sha256)
        XCTAssertEqual(result.assetSize, 0, "Rounded HTML sizes must not become exact integrity evidence")
        let feed = Data("<feed><entry><link rel=\"alternate\" href=\"https://evil.test/3Shain/dxmt/releases/tag/v0.80\"/></entry></feed>".utf8)
        XCTAssertTrue(try DXMTReleaseCatalog.tagsFromFeed(feed).isEmpty)
        XCTAssertNil(DXMTReleaseCatalog.assetFromHTML(html, tag: "../../escape"))
    }

    func testDXMTReleaseArchiveRejectsTraversalLinksDuplicatesAndIncompletePackages() throws {
        for path in ["../escape", "/tmp/escape", "v0.80/../escape", "v0.80/file name", "v0.80/file\\nname"] {
            XCTAssertThrowsError(try DXMTReleaseArchive.entries(from: "-rw-r--r-- 0 501 20 10 Apr 23 2026 \(path)"))
        }
        for type in ["l", "h", "b", "c", "p"] {
            XCTAssertThrowsError(try DXMTReleaseArchive.entries(from: "\(type)rwxr-xr-x 0 501 20 10 Apr 23 2026 v0.80/link"))
        }
        XCTAssertThrowsError(try DXMTReleaseArchive.entries(from: "-rw-r--r-- 0 501 20 10 Apr 23 2026 a\n-rw-r--r-- 0 501 20 10 Apr 23 2026 a"))
        let required = ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"]
        var entries = required.map { DXMTReleaseArchive.Entry(path: "v0.80/x86_64-windows/" + $0, regular: true, size: 96) }
        XCTAssertThrowsError(try DXMTReleaseArchive.componentMembers(in: entries))
        entries.append(.init(path: "v0.80/x86_64-unix/winemetal.so", regular: true, size: 32))
        XCTAssertEqual(try DXMTReleaseArchive.componentMembers(in: entries).count, 5)
        entries.append(.init(path: "v0.80/x86_64-windows/nvapi64.dll", regular: true, size: 96))
        XCTAssertThrowsError(try DXMTReleaseArchive.componentMembers(in: entries))
    }

    func testDXMTReleaseDownloadInstallsValidatedVersionAndKeepsSeedForRollback() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let seedDirectory = root.appendingPathComponent("seed")
        try writeReleaseDXMTFixture(at: seedDirectory, marker: 1)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.prepareDXMT(bundledDirectory: seedDirectory)
        let packageRoot = root.appendingPathComponent("package")
        let windows = packageRoot.appendingPathComponent("v0.80/x86_64-windows")
        let unix = packageRoot.appendingPathComponent("v0.80/x86_64-unix")
        try writeReleaseDXMTFixture(at: windows, marker: 2)
        try FileManager.default.createDirectory(at: unix, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: windows.appendingPathComponent("winemetal.so"), to: unix.appendingPathComponent("winemetal.so"))
        let archive = root.appendingPathComponent("fixture.tar.gz")
        _ = try await ProcessManager().launchAndWait(executablePath: "/usr/bin/tar", arguments: ["-czf", archive.path, "-C", packageRoot.path, "v0.80"], timeout: 30)
        let bytes = try Data(contentsOf: archive)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let service = DXMTReleaseService(temporaryDirectory: root, downloadLoader: { request, _ in
            let downloaded = root.appendingPathComponent("download-\(UUID().uuidString)")
            try bytes.write(to: downloaded)
            return (downloaded, dxmtHTTP(request.url!))
        })
        let release = releaseFixture(size: Int64(bytes.count), hash: hash)
        let component = try await service.downloadAndInstall(release, store: store, progress: { _ in })
        XCTAssertTrue(component.displayName.contains("v0.80"))
        XCTAssertNotEqual(component.id, seed.id)
        let selected = try await store.selected(backend: .dxmt)
        XCTAssertEqual(selected, component)
        let versions = try await store.installedVersions(backend: .dxmt)
        XCTAssertEqual(Set(versions.map(\.id)), [seed.id, component.id])
        _ = try await store.select(id: seed.id, backend: .dxmt)
        do {
            _ = try await service.downloadAndInstall(releaseFixture(size: Int64(bytes.count), hash: String(repeating: "0", count: 64)), store: store, progress: { _ in })
            XCTFail("Digest mismatch must fail before import")
        } catch DXMTReleaseFailure.integrity { }
        let preserved = try await store.selected(backend: .dxmt)
        XCTAssertEqual(preserved, seed)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("MiPlay-DXMT-") || $0.hasPrefix("download-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testDXMTReleaseCancelledDownloadPreservesSelectionAndCleansStaging() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let seedDirectory = root.appendingPathComponent("seed")
        try writeReleaseDXMTFixture(at: seedDirectory, marker: 1)
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seed = try await store.prepareDXMT(bundledDirectory: seedDirectory)
        let started = DXMTRequestCounter()
        let service = DXMTReleaseService(temporaryDirectory: root, downloadLoader: { request, _ in
            await started.append(request.url!)
            try await Task.sleep(for: .seconds(30))
            throw DXMTReleaseFailure.invalid("Should be cancelled")
        })
        let task = Task { try await service.downloadAndInstall(releaseFixture(size: 123), store: store, progress: { _ in }) }
        for _ in 0..<100 {
            if await !started.urls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must propagate") }
        catch is CancellationError { }
        let selected = try await store.selected(backend: .dxmt)
        XCTAssertEqual(selected, seed)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("MiPlay-DXMT-") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    /// Explicitly enabled integration probe. All files are contained in this
    /// test's temporary directory; the user's selected components are untouched.
    func testLiveDXMTReleaseDownloadIntoTemporaryStore() async throws {
        guard ProcessInfo.processInfo.environment["MIPLAY_RUN_DXMT_RELEASE_SMOKE"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_RUN_DXMT_RELEASE_SMOKE=1 for the official-release network probe")
        }
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = DXMTReleaseService(temporaryDirectory: root)
        let releases = try await service.fetchReleases()
        let release = try XCTUnwrap(releases.first(where: { !$0.isPrerelease }))
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let seedRoot = try XCTUnwrap(LaunchCompatibilityEnvironment.bundledAssetRootURL()).appendingPathComponent("dxmt")
        let seed = try await store.prepareDXMT(bundledDirectory: seedRoot)
        let component = try await service.downloadAndInstall(release, store: store, progress: { _ in })
        let current = try await store.selected(backend: .dxmt)
        XCTAssertEqual(current, component)
        let versions = try await store.installedVersions(backend: .dxmt)
        XCTAssertTrue(versions.contains(seed))
        XCTAssertTrue(component.displayName.contains(release.tag))
        _ = try await store.select(id: seed.id, backend: .dxmt)
        let restored = try await store.selected(backend: .dxmt)
        XCTAssertEqual(restored, seed)
        print("DXMT live release probe: \(release.tag), bytes=\(release.assetSize), publisherSHA256=\(release.sha256 ?? "unavailable"), retained seed=\(seed.displayName), imported=\(component.displayName)")
    }

    func testExperimentalVKD3DRejectsWrongArchivesAndCleansStaging() async throws {
        let root = try makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = ExperimentalD3D12ComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let wrong = root.appendingPathComponent("wrong.tar.zst")
        try Data(count: 5_512_171).write(to: wrong)
        do {
            _ = try await store.prepareVKD3D(vkd3dArchiveURL: wrong, moltenVKArchiveURL: wrong)
            XCTFail("A right-sized archive with different bytes must not be installed")
        } catch ExperimentalD3D12ComponentStore.Failure.invalid { }
        let installed = try await store.installedComponent()
        XCTAssertNil(installed)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.rootURL.path).isEmpty)

        let cancelled = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await store.prepareVKD3D(vkd3dArchiveURL: wrong, moltenVKArchiveURL: wrong)
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled preparation must propagate cancellation")
        } catch is CancellationError { }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.rootURL.path).isEmpty)
    }

    func testExperimentalVKD3DPinnedReleaseIntoTemporaryStore() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let vkd3d = environment["MIPLAY_VKD3D_ARCHIVE"],
              let moltenVK = environment["MIPLAY_MOLTENVK_ARCHIVE"] else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_VKD3D_ARCHIVE and TEST_RUNNER_MIPLAY_MOLTENVK_ARCHIVE to the pinned release archives")
        }
        let root = try makeTemporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let store = ExperimentalD3D12ComponentStore(supportDirectory: root)
        let installed = try await store.prepareVKD3D(
            vkd3dArchiveURL: URL(fileURLWithPath: vkd3d), moltenVKArchiveURL: URL(fileURLWithPath: moltenVK))
        try ExperimentalD3D12ComponentStore.validate(installed)
        let reused = try await store.prepareVKD3D()
        XCTAssertEqual(reused, installed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: store.rootURL.path), [installed.id])

        let bridge = installed.directoryURL.appendingPathComponent("moltenvk")
        for saving in [false, true] {
            let env = ExperimentalD3D12LaunchEnvironment.applying(
                component: installed,
                to: ["VKD3D_METALFX_SPATIAL": "1", "MallocSpaceEfficient": "invalid", "CX_ACTIVE_GRAPHICS_BACKEND": "d3dmetal"],
                memorySaving: saving
            )
            let launch = try ApplicationLauncher.launchServicesEnvironment(env)
            XCTAssertEqual(launch["VKD3D_METALFX_SPATIAL"], "0")
            XCTAssertEqual(launch["MallocSpaceEfficient"], saving ? "1" : "0")
            XCTAssertEqual(launch["MIPLAY_VKD3D_LIBRARY_PATH"], bridge.path)
            XCTAssertNil(launch["CX_ACTIVE_GRAPHICS_BACKEND"])
        }

        let alias = bridge.appendingPathComponent("libvulkan.1.dylib")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: alias.path), "libMoltenVK.dylib")
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "/usr/lib/libSystem.B.dylib")
        XCTAssertThrowsError(try ExperimentalD3D12ComponentStore.validate(installed))
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: "libMoltenVK.dylib")

        let foreign = bridge.appendingPathComponent("unexpected.dylib")
        try Data().write(to: foreign)
        XCTAssertThrowsError(try ExperimentalD3D12ComponentStore.validate(installed))
        try fm.removeItem(at: foreign)
        let configuration = installed.directoryURL.appendingPathComponent("config/vkd3d.conf")
        var tampered = try Data(contentsOf: configuration)
        tampered[0] ^= 1
        try tampered.write(to: configuration)
        XCTAssertThrowsError(try ExperimentalD3D12ComponentStore.validate(installed))
        do {
            _ = try await store.installedComponent()
            XCTFail("A changed file must not be reused")
        } catch ExperimentalD3D12ComponentStore.Failure.invalid { }
        XCTAssertEqual(try Data(contentsOf: configuration), tampered)
    }

    private func dxmtReleaseJSON(tag: String, assetURL: String? = nil, digest: String? = nil) -> [String: Any] {
        var asset: [String: Any] = ["name": "dxmt-\(tag)-builtin.tar.gz", "size": 123,
            "browser_download_url": assetURL ?? "https://github.com/3Shain/dxmt/releases/download/\(tag)/dxmt-\(tag)-builtin.tar.gz", "state": "uploaded"]
        if let digest { asset["digest"] = digest }
        return ["tag_name": tag, "draft": false, "prerelease": false, "assets": [asset]]
    }

    private func releaseFixture(size: Int64, hash: String? = nil) -> DXMTRelease {
        .init(tag: "v0.80", isPrerelease: false, assetName: "dxmt-v0.80-builtin.tar.gz",
              assetURL: URL(string: "https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz")!, assetSize: size, sha256: hash)
    }

    private func writeReleaseDXMTFixture(at root: URL, marker: UInt8) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var pe = [UInt8](repeating: 0, count: 256)
        pe[0] = 0x4d; pe[1] = 0x5a; pe[60] = 64
        pe[64] = 0x50; pe[65] = 0x45; pe[68] = 0x64; pe[69] = 0x86
        pe[84] = 2; pe[88] = 0x0b; pe[89] = 2; pe[255] = marker
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll", "nvapi64.dll", "nvngx.dll"] {
            try Data(pe).write(to: root.appendingPathComponent(name))
        }
        var macho = [UInt8](repeating: 0, count: 32)
        macho[0] = 0xcf; macho[1] = 0xfa; macho[2] = 0xed; macho[3] = 0xfe
        macho[4] = 7; macho[7] = 1; macho[12] = 6
        try Data(macho).write(to: root.appendingPathComponent("winemetal.so"))
        try Data("fixture-\(marker)".utf8).write(to: root.appendingPathComponent("VERSION"))
    }
}

private actor DXMTRequestCounter {
    var urls: [URL] = []
    func append(_ url: URL) { urls.append(url) }
}

nonisolated private func dxmtHTTP(_ url: URL, status: Int = 200, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
}
