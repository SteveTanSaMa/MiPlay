// Source: Implementation maintenance split -> persistence, integrity, metadata, and version evidence
import XCTest
import Darwin
import CryptoKit
import Observation
@testable import MiPlay

private enum SophonUpdateFixture {
    nonisolated static func number(_ n: UInt64) -> Data {
        var n = n, result = Data()
        while n >= 128 { result.append(UInt8(n & 127) | 128); n >>= 7 }
        result.append(UInt8(n)); return result
    }
    nonisolated static func field(_ n: UInt64, _ value: Data) -> Data { number(n * 8 + 2) + number(UInt64(value.count)) + value }
    nonisolated static func integer(_ n: UInt64, _ value: UInt64) -> Data { number(n * 8) + number(value) }
    nonisolated static func string(_ n: UInt64, _ value: String) -> Data { field(n, Data(value.utf8)) }
    nonisolated static func zstd(_ data: Data) -> Data {
        var frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
        for shift in stride(from: 0, to: 32, by: 8) { frame.append(UInt8((UInt32(data.count) >> shift) & 255)) }
        let header = UInt32(data.count) * 8 + 1
        for shift in stride(from: 0, to: 24, by: 8) { frame.append(UInt8((header >> shift) & 255)) }
        return frame + data
    }
    nonisolated static func make(old: Data, new: Data, corruptPatch: Bool, rawNewFile: Bool = false,
                                 zstdPatch: Bool = false) throws -> (responses: [String: Data], patch: Data) {
        // The Zstd fixture wraps the same HDIFF13 literal stream in a Zstd frame.
        let encodedPatch = zstdPatch
            ? "SERJRkYxMyZ6c3RkAJAAkAACCAACAAAABRIAAIU8BQWKPy9/KLUv/QRYKQAAQUJDREUJ9s7H"
            : "SERJRkYxMyYAkACQAAIIAAIAAAAFAAAAhTwFBYo/L39BQkNERQ=="
        let patch = rawNewFile ? new : Data(base64Encoded: encodedPatch)!
        var servedPatch = patch
        if corruptPatch { servedPatch[servedPatch.count - 1] ^= 1 }
        let oldHash = SophonMetadataClient.md5(old), newHash = SophonMetadataClient.md5(new)
        let targetPath = rawNewFile ? "new-resource.bin" : "YuanShen.exe"
        let compressedChunk = zstd(new)
        let chunk = string(1, "chunk") + string(2, newHash) + integer(3, 0)
            + integer(4, UInt64(compressedChunk.count)) + integer(5, UInt64(new.count))
        let full = field(1, string(1, targetPath) + field(2, chunk) + integer(4, UInt64(new.count)) + string(5, newHash))
        let patchInfo = string(1, "patch-object") + string(2, "1.0.0") + integer(4, UInt64(patch.count))
            + integer(6, 0) + integer(7, UInt64(patch.count))
            + (rawNewFile ? Data() : string(8, "YuanShen.exe") + integer(9, UInt64(old.count)) + string(10, oldHash))
        let patchFile = string(1, targetPath) + integer(2, UInt64(new.count)) + string(3, newHash)
            + field(4, string(1, "1.0.0") + field(2, patchInfo))
        let diff = field(1, patchFile), empty = Data()
        let prefix = "https://fixture.test/resources"
        func descriptor(_ id: String, _ field: String, _ type: String) -> [String: Any] {
            ["category_id": id, "matching_field": field, "type": type, "scenarios": ["CATEGORY_SCENARIO_FULL"]]
        }
        let descriptors = [descriptor("game-id", "game", "CATEGORY_TYPE_RESOURCE"), descriptor("audio-id", "zh-cn", "CATEGORY_TYPE_AUDIO")]
        func branch(_ name: String, _ version: String) -> [String: Any] {
            ["branch": name, "tag": version, "package_id": "fixture", "password": "fixture", "diff_tags": ["1.0.0"], "categories": descriptors]
        }
        func branches(_ promoted: Bool) throws -> Data {
            let record: [String: Any] = ["game": ["id": "1Z8W5NHUQb", "biz": "hk4e_cn"],
                "main": branch("main", promoted ? "2.0.0" : "1.0.0"),
                "pre_download": branch("predownload", "2.0.0")]
            return try JSONSerialization.data(withJSONObject: ["retcode": 0, "data": ["game_branches": [record]]])
        }
        func info(_ id: String, _ field: String, _ name: String, _ data: Data, patch: Bool) -> [String: Any] {
            var result: [String: Any] = ["category_id": id, "matching_field": field,
                "manifest": ["id": name, "checksum": SophonMetadataClient.md5(data), "uncompressed_size": String(data.count), "compressed_size": String(zstd(data).count)],
                "manifest_download": ["encryption": 0, "compression": 1, "url_prefix": prefix, "url_suffix": ""]]
            result[patch ? "diff_download" : "chunk_download"] = ["encryption": 0, "compression": patch && !zstdPatch ? 0 : 1, "url_prefix": prefix, "url_suffix": ""]
            if patch, zstdPatch, field == "game" {
                result["stats"] = ["1.0.0": ["compressed_size": String(servedPatch.count), "uncompressed_size": String(servedPatch.count)]]
            }
            return result
        }
        let fullInfo = [info("game-id", "game", "full", full, patch: false), info("audio-id", "zh-cn", "audio-full", empty, patch: false)]
        let diffInfo = [info("game-id", "game", "diff", diff, patch: true), info("audio-id", "zh-cn", "audio-diff", empty, patch: true)]
        let build = try JSONSerialization.data(withJSONObject: ["retcode": 0, "data": ["tag": "2.0.0", "manifests": fullInfo]])
        let patchBuild = try JSONSerialization.data(withJSONObject: ["retcode": 0, "data": ["tag": "2.0.0", "manifests": diffInfo]])
        return (["branches-pre": try branches(false), "branches-main": try branches(true), "getBuild": build,
                 "getPatchBuild": patchBuild, "full": zstd(full), "audio-full": zstd(empty),
                 "diff": zstd(diff), "audio-diff": zstd(empty), "chunk": compressedChunk], servedPatch)
    }

    /// Multiple targets deliberately use the same valid HDIFF13 fixture, but
    /// their old source paths form a chain or cycle. Replacing a source too
    /// early will force a FULL request and is observable in the tests below.
    nonisolated static func graph(old: Data, new: Data, originalByTarget: [String: String]) throws -> (responses: [String: Data], patch: Data) {
        var fixture = try make(old: old, new: new, corruptPatch: false)
        let onePatch = fixture.patch
        let hash = SophonMetadataClient.md5(new)
        var full = Data(), diff = Data(), object = Data()
        let objectSize = onePatch.count * originalByTarget.count
        for path in originalByTarget.keys.sorted() {
            let chunk = string(1, "chunk") + string(2, hash) + integer(3, 0)
                + integer(4, UInt64(zstd(new).count)) + integer(5, UInt64(new.count))
            full.append(field(1, string(1, path) + field(2, chunk) + integer(4, UInt64(new.count)) + string(5, hash)))
            let patchInfo = string(1, "patch-object") + string(2, "1.0.0") + integer(4, UInt64(objectSize))
                + integer(6, UInt64(object.count)) + integer(7, UInt64(onePatch.count))
                + string(8, originalByTarget[path]!) + integer(9, UInt64(old.count)) + string(10, SophonMetadataClient.md5(old))
            diff.append(field(1, string(1, path) + integer(2, UInt64(new.count)) + string(3, hash)
                + field(4, string(1, "1.0.0") + field(2, patchInfo))))
            object.append(onePatch)
        }
        func updateManifest(in response: Data, contents: Data) throws -> Data {
            var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
            var data = try XCTUnwrap(envelope["data"] as? [String: Any])
            var manifests = try XCTUnwrap(data["manifests"] as? [[String: Any]])
            var manifest = try XCTUnwrap(manifests[0]["manifest"] as? [String: Any])
            manifest["checksum"] = SophonMetadataClient.md5(contents)
            manifest["uncompressed_size"] = String(contents.count)
            manifest["compressed_size"] = String(zstd(contents).count)
            manifests[0]["manifest"] = manifest
            data["manifests"] = manifests
            envelope["data"] = data
            return try JSONSerialization.data(withJSONObject: envelope)
        }
        fixture.responses["getBuild"] = try updateManifest(in: fixture.responses["getBuild"]!, contents: full)
        fixture.responses["getPatchBuild"] = try updateManifest(in: fixture.responses["getPatchBuild"]!, contents: diff)
        fixture.responses["full"] = zstd(full)
        fixture.responses["diff"] = zstd(diff)
        return (fixture.responses, object)
    }
}

private final class SophonUpdateFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: Data] = [:]
    nonisolated(unsafe) private static var patch = Data()
    nonisolated(unsafe) private static var promoted = false
    nonisolated(unsafe) private static var seen: [String] = []
    nonisolated(unsafe) private static var failures: Set<String> = []
    nonisolated static func configure(_ values: [String: Data], patch: Data) {
        lock.lock(); defer { lock.unlock() }
        responses = values; self.patch = patch; promoted = false; seen = []; failures = []
    }
    nonisolated static func fail(_ names: Set<String>) { lock.lock(); defer { lock.unlock() }; failures = names }
    nonisolated static func promoteMain() { lock.lock(); defer { lock.unlock() }; promoted = true }
    nonisolated static func clearRequests() { lock.lock(); defer { lock.unlock() }; seen = [] }
    nonisolated static func requests() -> [String] { lock.lock(); defer { lock.unlock() }; return seen }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let name = url.lastPathComponent
        Self.lock.lock()
        Self.seen.append(name)
        let data = name == "patch-object" ? Self.patch : Self.responses[name == "getGameBranches" ? (Self.promoted ? "branches-main" : "branches-pre") : name]
        let shouldFail = Self.failures.contains(name)
        Self.lock.unlock()
        if shouldFail { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return }
        guard let data else { client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable)); return }
        let isPatch = name == "patch-object"
        let headers = isPatch ? ["Content-Range": "bytes 0-\(data.count - 1)/\(data.count)", "Content-Length": String(data.count)] : ["Content-Length": String(data.count)]
        let response = HTTPURLResponse(url: url, statusCode: isPatch ? 206 : 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor SophonUpdateProgressRecorder {
    private var values: [SophonProgress] = []
    func record(_ value: SophonProgress) { values.append(value) }
    func snapshot() -> [SophonProgress] { values }
}

nonisolated private final class GraphicsImportToolFixture: @unchecked Sendable {
    enum Mode: Sendable, Equatable { case nested, badPlist, attachFailure, tooDeep, cancelled, existing }
    let source: URL
    let image: URL
    let mode: Mode
    private let lock = NSLock()
    private var mounts: Set<String>
    private var calls: [[String]] = []

    init(source: URL, image: URL, mode: Mode) {
        self.source = source; self.image = image; self.mode = mode
        mounts = mode == .existing ? [source.path] : []
    }

    func isMounted(_ url: URL) -> Bool { lock.withLock { mounts.contains(url.path) } }
    func snapshot() -> [[String]] { lock.withLock { calls } }

    func run(_ arguments: [String], _ timeout: TimeInterval) async throws -> String {
        lock.withLock { calls.append(arguments) }
        if arguments.first == "info" {
            let images: [[String: Any]] = mode == .existing
                ? [["image-path": image.path, "system-entities": [["mount-point": source.path]]]] : []
            return try plist(["images": images])
        }
        if arguments.first == "detach" {
            try Task.checkCancellation()
            _ = lock.withLock { mounts.remove(arguments[1]) }
            return "detached"
        }
        guard let index = arguments.firstIndex(of: "-mountpoint"), arguments.count > index + 1 else {
            throw GraphicsComponentImporter.Failure.invalid("fixture missing mountpoint")
        }
        let mount = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        _ = lock.withLock { mounts.insert(mount.path) }
        if mode == .attachFailure { throw GraphicsComponentImporter.Failure.invalid("fixture attach failed after mount") }
        if mode == .cancelled {
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        }
        if mode == .badPlist { return "warning: no plist was produced" }
        if mount.lastPathComponent == "mount-0" || mode == .tooDeep {
            try Data("fixture image".utf8).write(to: mount.appendingPathComponent("Evaluation environment for Windows games fixture.dmg"))
        } else {
            for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try FileManager.default.copyItem(at: child, to: mount.appendingPathComponent(child.lastPathComponent))
            }
        }
        return try plist(["system-entities": [["mount-point": mount.path, "dev-entry": "/dev/fixture"]]])
    }

    private func plist(_ value: [String: Any]) throws -> String {
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        return "hdiutil: WARNING: deprecated command\n" + String(decoding: data, as: UTF8.self) + "\ntrailing diagnostic"
    }
}

private actor GraphicsImportLiveToolRecorder {
    private var calls: [[String]] = []
    func record(_ arguments: [String]) { calls.append(arguments) }
    func snapshot() -> [[String]] { calls }
}

private actor LSFGPersistenceTestGate {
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

    func isReleased() -> Bool { released }
}

@MainActor extension MiPlayCoreTests {
    /// Explicit opt-in only. Copies the supplied DMG's component into a fresh
    /// test store and exercises real hdiutil mount/unmount without launching GPU.
    func testLiveGPTKDMGImportIntoTemporaryStore() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MIPLAY_GRAPHICS_DMG_PATH"] ?? environment["TEST_RUNNER_MIPLAY_GRAPHICS_DMG_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_GRAPHICS_DMG_PATH to test a real GPTK disk image")
        }
        let image = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        XCTAssertEqual(image.pathExtension.lowercased(), "dmg")
        let sourceFacts = try image.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let mountsRoot = root.appendingPathComponent("mounts", isDirectory: true)
        var cleanupConfirmed = false
        defer { if cleanupConfirmed { try? FileManager.default.removeItem(at: root) } }
        let process = ProcessManager()
        let recorder = GraphicsImportLiveToolRecorder()

        func snapshot() async throws -> [[String: Any]] {
            let output = try await process.launchAndWait(executablePath: "/usr/bin/hdiutil", arguments: ["info", "-plist"], timeout: 20)
            return try GraphicsComponentImporter.propertyList(from: output)["images"] as? [[String: Any]] ?? []
        }
        func identity(_ entry: [String: Any]) -> String {
            let paths = (entry["system-entities"] as? [[String: Any]] ?? []).map {
                (($0["dev-entry"] as? String) ?? "") + "\n" + (($0["mount-point"] as? String) ?? "")
            }.sorted().joined(separator: "\n")
            let value = ((entry["image-path"] as? String) ?? "") + "\n" + paths
            return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let before = try await snapshot()
        let beforeIDs = Set(before.map(identity))
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let importer = GraphicsComponentImporter(temporaryDirectory: mountsRoot, runner: { arguments, timeout in
            await recorder.record(arguments)
            return try await process.launchAndWait(executablePath: "/usr/bin/hdiutil", arguments: arguments, timeout: timeout)
        })
        let imported = try await importer.importComponent(from: image, backend: .gptk, store: store)
        XCTAssertNil(imported.cleanupWarning)
        let after = try await snapshot()
        let afterIDs = Set(after.map(identity))
        // Boolean assertions intentionally avoid logging anyone's other image
        // paths, names or full hdiutil dictionaries on a failure.
        XCTAssertTrue(beforeIDs.isSubset(of: afterIDs), "Pre-existing disk image attachments must remain unchanged")
        let newImages = after.filter { !beforeIDs.contains(identity($0)) }
        let ownPrefix = mountsRoot.path + "/"
        let hasNewImportAttachment = newImages.contains { entry in
            guard let imagePath = entry["image-path"] as? String else { return false }
            let actual = URL(fileURLWithPath: imagePath).resolvingSymlinksInPath().path
            return actual == image.path || actual.hasPrefix(ownPrefix)
        }
        let hasOwnMount = after.contains { entry in
            (entry["system-entities"] as? [[String: Any]] ?? []).contains {
                guard let path = $0["mount-point"] as? String else { return false }
                return URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(ownPrefix)
            }
        }
        XCTAssertFalse(hasNewImportAttachment, "Imported disk images must be detached after copying")
        XCTAssertFalse(hasOwnMount, "No temporary import mount may remain")
        cleanupConfirmed = !hasNewImportAttachment && !hasOwnMount
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: mountsRoot.path).isEmpty)

        let selectedValue = try await store.selected(backend: .gptk)
        let selected = try XCTUnwrap(selectedValue)
        XCTAssertEqual(selected, imported.component)
        XCTAssertEqual(selected.backend, .gptk)
        XCTAssertEqual(selected.id.count, 64)
        XCTAssertTrue(selected.directoryURL.path.hasPrefix(root.path + "/support/Graphics/gptk/"))
        for file in ["external/D3DMetal.framework/D3DMetal", "external/libd3dshared.dylib",
                     "wine/x86_64-windows/d3d11.dll", "wine/x86_64-windows/d3d12.dll", "wine/x86_64-windows/dxgi.dll"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: selected.directoryURL.appendingPathComponent(file).path), file)
        }
        let infoData = try Data(contentsOf: selected.directoryURL.appendingPathComponent("external/D3DMetal.framework/Resources/Info.plist"))
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any])
        let version = try XCTUnwrap((info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String))
        XCTAssertFalse(version.isEmpty)
        XCTAssertTrue(selected.displayName.contains(version))
        let sourceAfter = try image.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        XCTAssertEqual(sourceAfter.fileSize, sourceFacts.fileSize)
        XCTAssertEqual(sourceAfter.contentModificationDate, sourceFacts.contentModificationDate)
        let commands = await recorder.snapshot()
        let attachCount = commands.filter { $0.first == "attach" }.count
        let detachCount = commands.filter { $0.first == "detach" }.count
        XCTAssertLessThanOrEqual(attachCount, 2)
        XCTAssertEqual(detachCount, attachCount)
        print("GRAPHICS_DMG_IMPORT owned_attach_count=\(attachCount) owned_detach_count=\(detachCount) version=\(version)")
    }

    private func writeGraphicsImporterFixture(at root: URL) throws {
        let lib = root.appendingPathComponent("redist/lib")
        let external = lib.appendingPathComponent("external")
        let framework = external.appendingPathComponent("D3DMetal.framework")
        let windows = lib.appendingPathComponent("wine/x86_64-windows")
        let unix = lib.appendingPathComponent("wine/x86_64-unix")
        for directory in [framework, windows, unix] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var pe = [UInt8](repeating: 0, count: 256)
        pe[0] = 0x4d; pe[1] = 0x5a; pe[60] = 64; pe[64] = 0x50; pe[65] = 0x45
        pe[68] = 0x64; pe[69] = 0x86; pe[84] = 2; pe[88] = 0x0b; pe[89] = 2
        var macho = [UInt8](repeating: 0, count: 32)
        macho[0] = 0xcf; macho[1] = 0xfa; macho[2] = 0xed; macho[3] = 0xfe
        macho[4] = 7; macho[7] = 1; macho[12] = 6
        try Data(macho).write(to: framework.appendingPathComponent("D3DMetal"))
        try Data(macho).write(to: external.appendingPathComponent("libd3dshared.dylib"))
        for name in ["d3d11", "d3d12", "dxgi"] {
            try Data(pe).write(to: windows.appendingPathComponent(name + ".dll"))
            try FileManager.default.createSymbolicLink(atPath: unix.appendingPathComponent(name + ".so").path,
                                                     withDestinationPath: "../../external/libd3dshared.dylib")
        }
    }

    func testGraphicsImporterReadsWarnedPlistAndDoesNotTreatOrdinaryDirectoryAsMounted() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["system-entities": [["mount-point": root.path]]], format: .xml, options: 0)
        let output = "hdiutil: WARNING: deprecated\n" + String(decoding: plist, as: UTF8.self) + "\nmore diagnostics"
        let decoded = try GraphicsComponentImporter.propertyList(from: output)
        XCTAssertEqual((decoded["system-entities"] as? [[String: String]])?.first?["mount-point"], root.path)
        XCTAssertThrowsError(try GraphicsComponentImporter.propertyList(from: "warning without mount information"))
        XCTAssertFalse(GraphicsComponentImporter.isMountPoint(root))
    }

    func testGraphicsImporterHandlesTwoImagesAndNeverDetachesExistingUserVolume() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try writeGraphicsImporterFixture(at: source)
        let image = root.appendingPathComponent("GPTK.dmg")
        try Data("fixture".utf8).write(to: image)
        let temporary = root.appendingPathComponent("temporary")
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let fixture = GraphicsImportToolFixture(source: source, image: image, mode: .nested)
        let importer = GraphicsComponentImporter(
            temporaryDirectory: temporary,
            runner: { arguments, timeout in try await fixture.run(arguments, timeout) },
            isMounted: { fixture.isMounted($0) }
        )
        let result = try await importer.importComponent(from: image, backend: .gptk, store: store)
        XCTAssertNil(result.cleanupWarning)
        let current = try await store.selected(backend: .gptk)
        XCTAssertEqual(current, result.component)
        let attached = fixture.snapshot().filter { $0.first == "attach" }
        XCTAssertEqual(attached.count, 2)
        for arguments in attached {
            XCTAssertTrue(arguments.contains("-readonly"))
            XCTAssertTrue(arguments.contains("-nobrowse"))
            XCTAssertTrue(arguments.contains("-plist"))
        }
        let detached = fixture.snapshot().filter { $0.first == "detach" }.map { URL(fileURLWithPath: $0[1]).lastPathComponent }
        XCTAssertEqual(detached, ["mount-1", "mount-0"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)

        let existing = GraphicsImportToolFixture(source: source, image: image, mode: .existing)
        let reused = GraphicsComponentImporter(
            temporaryDirectory: temporary,
            runner: { arguments, timeout in try await existing.run(arguments, timeout) },
            isMounted: { existing.isMounted($0) }
        )
        let repeated = try await reused.importComponent(from: image, backend: .gptk, store: store)
        XCTAssertEqual(repeated.component, result.component)
        XCTAssertTrue(existing.isMounted(source))
        XCTAssertFalse(existing.snapshot().contains { $0.first == "attach" || $0.first == "detach" })
    }

    func testGraphicsImporterCleansFailedOrCancelledMountsAndPreservesSelection() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try writeGraphicsImporterFixture(at: source)
        let image = root.appendingPathComponent("GPTK.dmg")
        try Data("fixture".utf8).write(to: image)
        let temporary = root.appendingPathComponent("temporary")
        let store = GraphicsComponentStore(supportDirectory: root.appendingPathComponent("support"))
        let initial = try await store.importComponent(from: source, backend: .gptk)
        for mode in [GraphicsImportToolFixture.Mode.attachFailure, .badPlist, .tooDeep, .cancelled] {
            let fixture = GraphicsImportToolFixture(source: source, image: image, mode: mode)
            let importer = GraphicsComponentImporter(
                temporaryDirectory: temporary,
                runner: { arguments, timeout in try await fixture.run(arguments, timeout) },
                isMounted: { fixture.isMounted($0) }
            )
            let task = Task { try await importer.importComponent(from: image, backend: .gptk, store: store) }
            do { _ = try await task.value; XCTFail("Invalid/cancelled image import should fail") }
            catch { }
            let current = try await store.selected(backend: .gptk)
            XCTAssertEqual(current, initial)
            let calls = fixture.snapshot()
            XCTAssertEqual(calls.filter { $0.first == "detach" }.count, mode == .tooDeep ? 2 : 1)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
        }
    }

    func testGraphicsBackendDefaultsMigrateRoundTripAndRejectUnknownValues() throws {
        let legacy = Data(#"{"gameID":"GenshinImpact","metadataDisplayEnabled":false,"lastFailure":"existing","lsfg":{"enabled":true,"multiplier":3},"dualsenseXInput":true}"#.utf8)
        let decoded = try JSONDecoder().decode(PerGameSettings.self, from: legacy)
        XCTAssertEqual(decoded.graphicsBackend, .dxmt)
        XCTAssertEqual(PerGameSettings(gameID: "new-game").graphicsBackend, .dxmt)
        XCTAssertEqual(GraphicsBackend.allCases.map(\.rawValue), ["dxmt", "gptk"])
        XCTAssertEqual(GraphicsBackend.dxmt.displayName, "DXMT")
        XCTAssertEqual(GraphicsBackend.gptk.displayName, "GPTK（D3DMetal）")
        var updated = decoded
        updated.graphicsBackend = .gptk
        let encoded = try JSONEncoder().encode(updated)
        XCTAssertEqual(try JSONDecoder().decode(PerGameSettings.self, from: encoded), updated)
        XCTAssertEqual(updated.lsfg, LSFGSettings(enabled: true, multiplier: 3))
        XCTAssertFalse(updated.metadataDisplayEnabled)
        XCTAssertEqual(updated.lastFailure, "existing")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["graphicsBackend"] as? String, "gptk")
        XCTAssertNil(json["dualsenseXInput"])
        XCTAssertNil(json["nativeDualSenseHaptics"])
        for unknown in ["future-renderer", "GPTK", ""] {
            let malformed = try JSONSerialization.data(withJSONObject: ["gameID": "GenshinImpact", "graphicsBackend": unknown])
            do {
                _ = try JSONDecoder().decode(PerGameSettings.self, from: malformed)
                XCTFail("Unknown renderer must not silently become DXMT or GPTK")
            } catch DecodingError.dataCorrupted(let context) {
                XCTAssertEqual(context.codingPath.last?.stringValue, "graphicsBackend")
            }
        }
    }

    func testDirectX12DefaultsForLegacyJSONAndRoundTripsIndependentlyPerGame() throws {
        let legacy = Data(#"{"perGameSettings":{"GenshinImpact":{"gameID":"GenshinImpact","graphicsBackend":"gptk","metadataDisplayEnabled":false,"lastFailure":"existing","lsfg":{"enabled":true,"multiplier":3}},"ZenlessZoneZero":{"gameID":"ZenlessZoneZero"}}}"#.utf8)
        var data = try JSONDecoder().decode(AppData.self, from: legacy)
        let genshin = GameType.genshinImpact.rawValue, zzz = GameType.zenlessZoneZero.rawValue
        XCTAssertFalse(try XCTUnwrap(data.perGameSettings[genshin]).useDirectX12)
        XCTAssertFalse(try XCTUnwrap(data.perGameSettings[zzz]).useDirectX12)
        XCTAssertFalse(PerGameSettings(gameID: "new-game").useDirectX12)
        XCTAssertTrue(PerGameSettings(gameID: "new-game").compatibilityDLLReplacementEnabled)

        data.perGameSettings[zzz]?.useDirectX12 = true
        let encoded = try JSONEncoder().encode(data)
        let restored = try JSONDecoder().decode(AppData.self, from: encoded)
        XCTAssertEqual(restored.perGameSettings, data.perGameSettings)
        XCTAssertFalse(try XCTUnwrap(restored.perGameSettings[genshin]).useDirectX12)
        XCTAssertTrue(try XCTUnwrap(restored.perGameSettings[zzz]).useDirectX12)
        XCTAssertEqual(restored.perGameSettings[genshin]?.graphicsBackend, .gptk)
        XCTAssertEqual(restored.perGameSettings[genshin]?.lsfg, LSFGSettings(enabled: true, multiplier: 3))
        XCTAssertEqual(restored.perGameSettings[genshin]?.metadataDisplayEnabled, false)
        XCTAssertEqual(restored.perGameSettings[genshin]?.lastFailure, "existing")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let savedGames = try XCTUnwrap(json["perGameSettings"] as? [String: [String: Any]])
        XCTAssertEqual(savedGames[genshin]?["useDirectX12"] as? Bool, false)
        XCTAssertEqual(savedGames[zzz]?["useDirectX12"] as? Bool, true)
        XCTAssertEqual(restored.perGameSettings[zzz]?.graphicsBackend, .dxmt,
                       "Legacy mixed records remain decodable before launch normalizes the backend")
    }

    func testRetiredNativeDualSensePreferencesDecodeAndAreOmittedWhenSaved() throws {
        let legacy = Data(#"""
        {
            "perGameSettings": {
                "GenshinImpact": {
                    "gameID": "GenshinImpact", "nativeDualSenseHaptics": true, "graphicsBackend": "gptk",
                    "metadataDisplayEnabled": false, "lsfg": {"enabled": true, "multiplier": 3}
                },
                "ZenlessZoneZero": {"gameID": "ZenlessZoneZero", "nativeDualSenseHaptics": false, "lastFailure": "existing"},
                "HonkaiStarRail": {"gameID": "HonkaiStarRail"}
            },
            "gameEnvironmentSettings": {"metalHUD": true}
        }
        """#.utf8)
        var withGlobalPreference = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        withGlobalPreference["schemaVersion"] = AppData.currentSchemaVersion
        withGlobalPreference["nativeDualSenseHaptics"] = false
        let global = try JSONSerialization.data(withJSONObject: withGlobalPreference)
        for fixture in [legacy, global] {
            let decoded = try JSONDecoder().decode(AppData.self, from: fixture)
            let genshin = try XCTUnwrap(decoded.perGameSettings[GameType.genshinImpact.rawValue])
            XCTAssertEqual(genshin.graphicsBackend, .gptk)
            XCTAssertFalse(genshin.metadataDisplayEnabled)
            XCTAssertEqual(genshin.lsfg, LSFGSettings(enabled: true, multiplier: 3))
            XCTAssertEqual(decoded.perGameSettings[GameType.zenlessZoneZero.rawValue]?.lastFailure, "existing")
            XCTAssertTrue(decoded.gameEnvironmentSettings.metalHUD)

            let canonical = try JSONEncoder().encode(decoded)
            let roundTripped = try JSONDecoder().decode(AppData.self, from: canonical)
            XCTAssertEqual(roundTripped.schemaVersion, decoded.schemaVersion)
            XCTAssertEqual(roundTripped.perGameSettings, decoded.perGameSettings)
            XCTAssertEqual(roundTripped.gameEnvironmentSettings, decoded.gameEnvironmentSettings)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: canonical) as? [String: Any])
            XCTAssertNil(json["nativeDualSenseHaptics"])
            let savedGames = try XCTUnwrap(json["perGameSettings"] as? [String: [String: Any]])
            XCTAssertTrue(savedGames.values.allSatisfy { $0["nativeDualSenseHaptics"] == nil })
        }
    }

    /// Both backends use tiny synthetic binaries, so settings validation never
    /// copies the app's bundled DXMT or touches the user's component store.
    private func makeSettingsCancellationFixture() async throws -> (
        root: URL, fixture: SchedulerFixture, model: SettingsViewModel,
        component: GraphicsComponentStore.Component
    ) {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        let fixture = try await makeScheduler(store: PersistenceStore(baseURL: root.appendingPathComponent("persistence")))
        let support = root.appendingPathComponent("support")
        let source = root.appendingPathComponent("gptk-source")
        try writeGraphicsImporterFixture(at: source)
        let store = GraphicsComponentStore(supportDirectory: support)
        let component = try await store.importComponent(from: source, backend: .gptk)
        let dxmt = root.appendingPathComponent("dxmt-source")
        try FileManager.default.createDirectory(at: dxmt, withIntermediateDirectories: true)
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"] {
            try FileManager.default.copyItem(
                at: source.appendingPathComponent("redist/lib/wine/x86_64-windows/d3d11.dll"),
                to: dxmt.appendingPathComponent(name)
            )
        }
        try FileManager.default.copyItem(
            at: source.appendingPathComponent("redist/lib/external/libd3dshared.dylib"),
            to: dxmt.appendingPathComponent("winemetal.so")
        )
        _ = try await store.importComponent(from: dxmt, backend: .dxmt)
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: support),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger),
            bundledDXMTDirectory: dxmt
        )
        return (root, fixture, model, component)
    }

    func testCancelledSettingsComponentLoadDoesNotPublishErrorAndReleasesBusyState() async throws {
        let context = try await makeSettingsCancellationFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model

        let alreadyCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.loadGraphicsComponents()
        }
        await alreadyCancelled.value
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isManagingGraphicsComponents)
        XCTAssertTrue(model.graphicsComponentsByBackend.isEmpty)

        // Observation's willSet callback runs synchronously inside this load's
        // task: cancel after entry, exercising the catch and deferred cleanup.
        let beganLoading = expectation(description: "Component load acquired its busy state")
        withObservationTracking {
            _ = model.isManagingGraphicsComponents
        } onChange: {
            withUnsafeCurrentTask { $0?.cancel() }
            beganLoading.fulfill()
        }
        let interrupted = Task { await model.loadGraphicsComponents() }
        await interrupted.value
        await fulfillment(of: [beganLoading], timeout: 3)
        XCTAssertTrue(interrupted.isCancelled)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isManagingGraphicsComponents)
        XCTAssertNil(model.graphicsComponentOperationBackend)
        XCTAssertTrue(model.graphicsComponentsByBackend.isEmpty)

        await model.loadGraphicsComponents()
        XCTAssertEqual(model.selectedGraphicsComponents[.gptk], context.component)
        XCTAssertEqual(model.graphicsComponentsByBackend[.gptk], [context.component])
        XCTAssertFalse(model.isManagingGraphicsComponents)
        XCTAssertNil(model.errorMessage)
    }

    func testFirstSettingsLoadReadsSavedGameEnvironmentBeforeOtherChecks() async throws {
        let context = try await makeSettingsCancellationFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        let saved = GameEnvironmentSettings(
            metalHUD: true, retinaMode: false, leftCommandIsCtrl: true, dlssCompatibility: true
        )
        try await context.fixture.persistence.updateAppData { $0.gameEnvironmentSettings = saved }
        XCTAssertFalse(model.hasLoadedGameEnvironmentSettings)

        // Interrupt the first unrelated check so a load that puts the
        // saved switches at the end cannot accidentally pass.
        let beganSystemChecks = expectation(description: "Settings started its system checks")
        withObservationTracking {
            _ = model.systemVersion
        } onChange: {
            withUnsafeCurrentTask { $0?.cancel() }
            beganSystemChecks.fulfill()
        }
        await model.loadSettings()
        await fulfillment(of: [beganSystemChecks], timeout: 3)
        XCTAssertTrue(model.hasLoadedGameEnvironmentSettings)
        XCTAssertEqual(model.gameEnvironmentSettings, saved)
    }

    func testSettingsReopenAfterCancellationWaitsForSaveAndLoadsComponentsAndLSFG() async throws {
        let context = try await makeSettingsCancellationFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        let gameID = GameType.genshinImpact.rawValue
        let savedLSFG = LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5, targetFPS: 120)
        var data = try await context.fixture.persistence.readAppData()
        data.gameEnvironmentSettings.metalHUD = true
        data.perGameSettings[gameID] = PerGameSettings(gameID: gameID, lsfg: savedLSFG)
        try await context.fixture.persistence.writeAppData(data)

        let saveGate = LSFGPersistenceTestGate()
        defer { Task { await saveGate.release() } }
        GraphicsSettingsPersistence.enqueue(store: context.fixture.persistence, gameID: gameID) {
            await saveGate.wait()
        }
        model.applyGraphicsBackend(.gptk, for: gameID)
        let reachedGraphicsLoad = expectation(description: "Settings reached the pending graphics save")
        withObservationTracking {
            _ = model.gameEnvironmentSettings
        } onChange: {
            reachedGraphicsLoad.fulfill()
        }
        let firstOpening = Task { await model.loadSettings() }
        await fulfillment(of: [reachedGraphicsLoad], timeout: 3)
        XCTAssertTrue(model.gameEnvironmentSettings.metalHUD)
        let releasedEarly = await saveGate.isReleased()
        XCTAssertFalse(releasedEarly)
        XCTAssertTrue(model.graphicsComponentsByBackend.isEmpty)
        XCTAssertTrue(model.lsfgSettingsByGame.isEmpty)

        firstOpening.cancel()
        let reopeningStarted = expectation(description: "A replacement settings load started")
        let reopened = Task {
            reopeningStarted.fulfill()
            await model.loadSettings()
        }
        await fulfillment(of: [reopeningStarted], timeout: 3)
        await saveGate.release()
        await firstOpening.value
        await reopened.value
        await model.waitForGraphicsSettingsSave()

        XCTAssertEqual(model.graphicsBackend(for: gameID), .gptk)
        XCTAssertEqual(model.selectedGraphicsComponents[.gptk], context.component)
        XCTAssertEqual(model.graphicsComponentsByBackend[.gptk], [context.component])
        XCTAssertEqual(model.graphicsComponentsByBackend[.dxmt]?.count, 1)
        XCTAssertEqual(model.lsfgSettings(for: gameID), savedLSFG)
        XCTAssertFalse(model.isManagingGraphicsComponents)
        XCTAssertNil(model.graphicsComponentOperationBackend)
        XCTAssertNil(model.errorMessage)
    }

    func testSettingsStillReportsCorruptGraphicsComponentAndCancellationPreservesError() async throws {
        let context = try await makeSettingsCancellationFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        try Data("corrupt component".utf8).write(
            to: context.component.directoryURL.appendingPathComponent("wine/x86_64-windows/d3d11.dll")
        )

        await model.loadGraphicsComponents()
        let error = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(error.contains(L10n.text("组件清单或文件校验不一致，请重新导入")), error)
        XCTAssertFalse(model.isManagingGraphicsComponents)
        XCTAssertNil(model.selectedGraphicsComponents[.gptk])

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.loadGraphicsComponents()
        }
        await cancelled.value
        XCTAssertEqual(model.errorMessage, error, "A cancelled refresh must not erase a real diagnostic")
        XCTAssertFalse(model.isManagingGraphicsComponents)
    }

    func testSettingsBundledDXMTRollbackRefreshesSelectionDespiteCorruptOlderVersion() async throws {
        let context = try await makeSettingsCancellationFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let model = context.model
        await model.loadGraphicsComponents()
        let bundled = try XCTUnwrap(model.bundledDXMTComponent)
        XCTAssertEqual(model.selectedGraphicsComponents[.dxmt], bundled)

        let updatedSource = context.root.appendingPathComponent("downloaded-dxmt")
        try FileManager.default.copyItem(at: context.root.appendingPathComponent("dxmt-source"), to: updatedSource)
        try Data("downloaded-test-version".utf8).write(to: updatedSource.appendingPathComponent("VERSION"))
        await model.importGraphicsComponent(from: updatedSource, backend: .dxmt)
        let updated = try XCTUnwrap(model.selectedGraphicsComponents[.dxmt])
        XCTAssertNotEqual(updated.id, bundled.id)
        XCTAssertNil(model.errorMessage)

        // The old version remains on disk for active sessions, but a corrupt
        // entry in its inventory must not hide a successful explicit rollback.
        let damagedFile = updated.directoryURL.appendingPathComponent("d3d11.dll")
        let damagedBytes = Data("corrupt former DXMT version".utf8)
        try damagedBytes.write(to: damagedFile)
        await model.selectGraphicsComponent(id: bundled.id, backend: .dxmt)

        XCTAssertEqual(model.selectedGraphicsComponents[.dxmt], bundled,
                       "A failed version-list read must not retain the previous selected renderer in the UI")
        XCTAssertTrue(model.graphicsComponentsByBackend[.dxmt]?.contains(bundled) == true)
        XCTAssertFalse(model.isManagingGraphicsComponents)
        XCTAssertNil(model.graphicsComponentOperationBackend)
        let store = GraphicsComponentStore(supportDirectory: context.root.appendingPathComponent("support"))
        let selected = try await store.selected(backend: .dxmt)
        XCTAssertEqual(selected, bundled)
        XCTAssertEqual(try Data(contentsOf: damagedFile), damagedBytes)

        await model.loadGraphicsComponents()
        XCTAssertEqual(model.selectedGraphicsComponents[.dxmt], bundled, "Reopening Settings preserves the repaired selection")
        XCTAssertTrue(model.graphicsComponentsByBackend[.dxmt]?.contains(bundled) == true)
    }

    func testGraphicsBackendSavesIndependentlyAndRetainsLSFGPreferences() async throws {
        let fixture = try await makeScheduler()
        let genshin = GameType.genshinImpact.rawValue, zzz = GameType.zenlessZoneZero.rawValue
        let existingLSFG = LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5)
        var initial = try await fixture.persistence.readAppData()
        initial.perGameSettings[genshin] = PerGameSettings(
            gameID: genshin, metadataDisplayEnabled: false,
            compatibilityCapabilityStatus: ["compatibility": "verified"], lastFailure: "preserve diagnostic",
            lsfg: existingLSFG
        )
        initial.lastSelectedGame = zzz
        try await fixture.persistence.writeAppData(initial)
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory()),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        await model.loadGraphicsSettings()
        await model.loadLSFGSettings()
        model.applyGraphicsBackend(.gptk, for: genshin)
        XCTAssertEqual(model.graphicsBackend(for: genshin), .gptk)
        XCTAssertEqual(model.lsfgSettings(for: genshin), existingLSFG, "Renderer selection must not rewrite the user's LSFG request")
        // The independently queued transactions touch different fields in the
        // same game record and must preserve one another's writes.
        model.applyLSFGSettingsChange(for: genshin) { $0.targetFPS = 120 }
        model.applyGraphicsBackend(.gptk, for: zzz)
        model.applyGraphicsBackend(.dxmt, for: zzz)
        await model.waitForGraphicsSettingsSave()
        await model.waitForLSFGSettingsSave()
        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.perGameSettings[genshin]?.graphicsBackend, .gptk)
        XCTAssertEqual(saved.perGameSettings[zzz]?.graphicsBackend, .dxmt)
        XCTAssertEqual(saved.perGameSettings[genshin]?.lsfg,
                       LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5, targetFPS: 120))
        XCTAssertEqual(saved.perGameSettings[zzz]?.lsfg, LSFGSettings())
        XCTAssertEqual(saved.perGameSettings[genshin]?.metadataDisplayEnabled, false)
        XCTAssertEqual(saved.perGameSettings[genshin]?.compatibilityCapabilityStatus, ["compatibility": "verified"])
        XCTAssertEqual(saved.perGameSettings[genshin]?.lastFailure, "preserve diagnostic")
        XCTAssertEqual(saved.lastSelectedGame, zzz)

        model.applyGraphicsBackend(.dxmt, for: genshin)
        let restored = try await fixture.wineManager.graphicsBackend(for: genshin)
        XCTAssertEqual(restored, .dxmt)
        XCTAssertEqual(model.lsfgSettings(for: genshin), saved.perGameSettings[genshin]?.lsfg)
        let afterReturn = try await fixture.persistence.readAppData()
        XCTAssertEqual(afterReturn.perGameSettings[genshin]?.lsfg, saved.perGameSettings[genshin]?.lsfg)

        await fixture.persistence.injectWriteFailure("graphics fixture failure")
        model.applyGraphicsBackend(.gptk, for: genshin)
        await model.waitForGraphicsSettingsSave()
        XCTAssertEqual(model.graphicsBackend(for: genshin), .dxmt)
        XCTAssertNotNil(model.errorMessage)
        await fixture.persistence.clearWriteFailure()
    }

    func testLaunchFlushesRendererSavesForOnlyItsGameAndStore() async throws {
        let fixture = try await makeScheduler()
        let other = try await makeScheduler()
        let gameID = GameType.genshinImpact.rawValue
        var initial = try await fixture.persistence.readAppData()
        initial.perGameSettings[gameID] = PerGameSettings(gameID: gameID, graphicsBackend: .gptk)
        try await fixture.persistence.writeAppData(initial)
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory()),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        await model.loadGraphicsSettings()
        let gate = LSFGPersistenceTestGate()
        GraphicsSettingsPersistence.enqueue(store: fixture.persistence, gameID: gameID) { await gate.wait() }
        model.applyGraphicsBackend(.dxmt, for: gameID)
        model.applyGraphicsBackend(.gptk, for: gameID)
        model.applyGraphicsBackend(.dxmt, for: gameID)
        XCTAssertEqual(model.graphicsBackend(for: gameID), .dxmt)
        let launchRead = Task { try await fixture.wineManager.graphicsBackend(for: gameID) }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            await gate.release()
        }
        defer {
            watchdog.cancel()
            Task { await gate.release() }
        }
        let unrelatedStore = try await other.wineManager.graphicsBackend(for: gameID)
        let unrelatedGame = try await fixture.wineManager.graphicsBackend(for: GameType.zenlessZoneZero.rawValue)
        let rendererReleasedBeforeSignal = await gate.isReleased()
        XCTAssertFalse(rendererReleasedBeforeSignal, "A pending edit must not block other stores or games")
        XCTAssertEqual(unrelatedStore, .dxmt)
        XCTAssertEqual(unrelatedGame, .dxmt)

        // Launch reads the preference directly without waiting for the settings view.
        await gate.release()
        watchdog.cancel()

        let backend = try await launchRead.value
        XCTAssertEqual(backend, .dxmt)
        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.perGameSettings[gameID]?.graphicsBackend, .dxmt)
        XCTAssertNil(model.errorMessage)
    }

    func testGraphicsLaunchSnapshotWaitsForRapidBackendAndDirectX12Saves() async throws {
        let context = try await makeSettingsCancellationFixture()
        defer { try? FileManager.default.removeItem(at: context.root) }
        let other = try await makeScheduler()
        let fixture = context.fixture, model = context.model
        let gameID = GameType.zenlessZoneZero.rawValue
        let otherGameID = GameType.genshinImpact.rawValue
        let existingLSFG = LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5)
        var initialData = try await fixture.persistence.readAppData()
        initialData.perGameSettings[gameID] = PerGameSettings(
            gameID: gameID, metadataDisplayEnabled: false,
            compatibilityCapabilityStatus: ["compatibility": "verified"], lastFailure: "keep diagnostic",
            lsfg: existingLSFG
        )
        initialData.perGameSettings[otherGameID] = PerGameSettings(gameID: otherGameID, graphicsBackend: .gptk)
        try await fixture.persistence.writeAppData(initialData)
        await model.loadGraphicsSettings()
        let gate = LSFGPersistenceTestGate()
        GraphicsSettingsPersistence.enqueue(store: fixture.persistence, gameID: gameID) { await gate.wait() }
        model.applyDirectX12(true, for: gameID)
        XCTAssertEqual(model.graphicsBackend(for: gameID), .gptk)
        model.applyGraphicsBackend(.dxmt, for: gameID)
        XCTAssertEqual(model.graphicsBackend(for: gameID), .gptk, "An active DX12 request requires GPTK")
        model.applyDirectX12(false, for: gameID)
        XCTAssertEqual(model.graphicsBackend(for: gameID), .gptk, "Disabling DX12 retains the selected backend")
        model.applyGraphicsBackend(.dxmt, for: gameID)
        model.applyDirectX12(true, for: gameID)
        XCTAssertEqual(model.graphicsBackend(for: gameID), .gptk)
        XCTAssertTrue(model.directX12Enabled(for: gameID))
        let launchRead = Task { try await fixture.wineManager.graphicsLaunchSettings(for: gameID) }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            await gate.release()
        }
        defer {
            watchdog.cancel()
            Task { await gate.release() }
        }

        let unrelatedStore = try await other.wineManager.graphicsLaunchSettings(for: gameID)
        let unrelatedGame = try await fixture.wineManager.graphicsLaunchSettings(for: otherGameID)
        let releasedBeforeSignal = await gate.isReleased()
        XCTAssertFalse(releasedBeforeSignal, "Only this store and game's queued edits may delay its launch snapshot")
        XCTAssertEqual(unrelatedStore, GraphicsLaunchSettings(backend: .dxmt, useDirectX12: false))
        XCTAssertEqual(unrelatedGame, GraphicsLaunchSettings(backend: .gptk, useDirectX12: false))
        await gate.release()
        watchdog.cancel()

        // Launch must flush both fields itself; no settings-view save wait precedes this read.
        let snapshot = try await launchRead.value
        XCTAssertEqual(snapshot.backend, .gptk)
        XCTAssertTrue(snapshot.useDirectX12)
        let saved = try await fixture.persistence.readAppData()
        let settings = try XCTUnwrap(saved.perGameSettings[gameID])
        XCTAssertEqual(settings.graphicsBackend, snapshot.backend)
        XCTAssertEqual(settings.useDirectX12, snapshot.useDirectX12)
        XCTAssertEqual(settings.lsfg, existingLSFG)
        XCTAssertFalse(settings.metadataDisplayEnabled)
        XCTAssertEqual(settings.compatibilityCapabilityStatus, ["compatibility": "verified"])
        XCTAssertEqual(settings.lastFailure, "keep diagnostic")
        XCTAssertEqual(saved.perGameSettings[otherGameID]?.graphicsBackend, .gptk)
        XCTAssertEqual(saved.perGameSettings[otherGameID]?.useDirectX12, false)
        XCTAssertNil(model.errorMessage)

        let enabledByGPTK = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .zenlessZoneZero, executablePath: "/fixture/ZenlessZoneZero.exe", prefixURL: context.root,
            renderer: snapshot.renderer, useDirectX12: snapshot.useDirectX12
        )
        XCTAssertEqual(enabledByGPTK.arguments, ["-use-d3d12"])
        await model.loadGraphicsSettings()
        XCTAssertTrue(model.directX12Enabled(for: gameID), "Reopening settings must restore the saved DX12 request")
        XCTAssertEqual(model.graphicsBackend(for: gameID), .gptk)
        model.applyDirectX12(false, for: gameID)
        let disabled = try await fixture.wineManager.graphicsLaunchSettings(for: gameID)
        XCTAssertEqual(disabled, GraphicsLaunchSettings(backend: .gptk, useDirectX12: false))
        let disabledInvocation = LaunchCompatibilityEnvironment.launchInvocation(
            gameType: .zenlessZoneZero, executablePath: "/fixture/ZenlessZoneZero.exe", prefixURL: context.root,
            renderer: disabled.renderer, useDirectX12: disabled.useDirectX12
        )
        XCTAssertTrue(disabledInvocation.arguments.isEmpty)
        model.applyGraphicsBackend(.dxmt, for: gameID)
        let dxmt = try await fixture.wineManager.graphicsLaunchSettings(for: gameID)
        XCTAssertEqual(dxmt, GraphicsLaunchSettings(backend: .dxmt, useDirectX12: false))
    }

    func testGraphicsLaunchSnapshotNormalizesLegacyDXMTDirectX12RequestsToGPTK() async throws {
        let fixture = try await makeScheduler()
        let gameID = GameType.zenlessZoneZero.rawValue
        var initialData = try await fixture.persistence.readAppData()
        initialData.perGameSettings[gameID] = PerGameSettings(gameID: gameID, graphicsBackend: .dxmt, useDirectX12: true)
        try await fixture.persistence.writeAppData(initialData)

        let normalized = GraphicsLaunchSettings(backend: .dxmt, useDirectX12: true)
        XCTAssertEqual(normalized.backend, .gptk)
        XCTAssertTrue(normalized.useDirectX12)
        let snapshot = try await fixture.wineManager.graphicsLaunchSettings(for: gameID)
        XCTAssertEqual(snapshot.backend, .gptk)
        XCTAssertTrue(snapshot.useDirectX12)
        let legacyGetter = try await fixture.wineManager.graphicsBackend(for: gameID)
        XCTAssertEqual(legacyGetter, .gptk)
        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.perGameSettings[gameID]?.graphicsBackend, .dxmt,
                       "Reading the launch snapshot must not rewrite the stored legacy record")
        XCTAssertEqual(saved.perGameSettings[gameID]?.useDirectX12, true)
    }

    func testLSFGDefaultsMigrateAndSettingsValidate() throws {
        let legacy = Data(#"{"gameID":"GenshinImpact","metadataDisplayEnabled":false,"lastFailure":"existing"}"#.utf8)
        let decoded = try JSONDecoder().decode(PerGameSettings.self, from: legacy)
        XCTAssertEqual(decoded.lsfg, LSFGSettings())
        XCTAssertFalse(decoded.lsfg.enabled)
        XCTAssertFalse(decoded.metadataDisplayEnabled)
        XCTAssertEqual(decoded.lastFailure, "existing")
        let sparse = try JSONDecoder().decode(LSFGSettings.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertEqual(sparse, LSFGSettings(enabled: true))

        let requested = LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5, performanceMode: true, targetFPS: 120)
        var updated = decoded
        updated.lsfg = requested
        XCTAssertEqual(try JSONDecoder().decode(PerGameSettings.self, from: JSONEncoder().encode(updated)), updated)
        XCTAssertEqual(try requested.validated(), requested)
        for invalid in [LSFGSettings(multiplier: 1), LSFGSettings(multiplier: 5),
                        LSFGSettings(flowScale: .nan), LSFGSettings(flowScale: .infinity),
                        LSFGSettings(flowScale: 0.2), LSFGSettings(flowScale: 1.1),
                        LSFGSettings(targetFPS: 0), LSFGSettings(targetFPS: 1001)] {
            XCTAssertThrowsError(try invalid.validated())
        }
    }

    func testLSFGSettingsSerializeRapidEditsAndPreserveOtherGameFacts() async throws {
        let fixture = try await makeScheduler()
        let genshin = GameType.genshinImpact.rawValue, zzz = GameType.zenlessZoneZero.rawValue
        try await fixture.persistence.updateAppData { data in
            data.perGameSettings[genshin] = PerGameSettings(gameID: genshin, metadataDisplayEnabled: false,
                                                          compatibilityCapabilityStatus: ["compatibility": "verified"],
                                                          lastFailure: "preserve diagnostic")
            data.lastSelectedGame = zzz
        }
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory()),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        await model.loadLSFGSettings()
        model.applyLSFGSettingsChange(for: genshin) { $0.enabled = true }
        XCTAssertTrue(model.lsfgSettings(for: genshin).enabled)
        model.applyLSFGSettingsChange(for: genshin) { $0.multiplier = 3 }
        model.applyLSFGSettingsChange(for: genshin) { $0.flowScale = 0.5; $0.targetFPS = 120 }
        model.applyLSFGSettingsChange(for: zzz) { $0.performanceMode = true }
        await model.waitForLSFGSettingsSave()

        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.perGameSettings[genshin]?.lsfg,
                       LSFGSettings(enabled: true, multiplier: 3, flowScale: 0.5, targetFPS: 120))
        XCTAssertEqual(saved.perGameSettings[zzz]?.lsfg, LSFGSettings(performanceMode: true))
        XCTAssertEqual(saved.perGameSettings[genshin]?.metadataDisplayEnabled, false)
        XCTAssertEqual(saved.perGameSettings[genshin]?.compatibilityCapabilityStatus, ["compatibility": "verified"])
        XCTAssertEqual(saved.perGameSettings[genshin]?.lastFailure, "preserve diagnostic")
        XCTAssertEqual(saved.lastSelectedGame, zzz)

        await fixture.persistence.injectWriteFailure("LSFG fixture failure")
        model.applyLSFGSettingsChange(for: genshin) { $0.multiplier = 4 }
        await model.waitForLSFGSettingsSave()
        XCTAssertEqual(model.lsfgSettings(for: genshin), saved.perGameSettings[genshin]?.lsfg)
        XCTAssertNotNil(model.errorMessage)
        await fixture.persistence.clearWriteFailure()
        model.clearError()
        model.applyLSFGSettingsChange(for: genshin) { $0.flowScale = .nan }
        XCTAssertEqual(model.lsfgSettings(for: genshin), saved.perGameSettings[genshin]?.lsfg)
        XCTAssertNotNil(model.errorMessage)

        // A malformed enabled request must not lock the user out of turning
        // LSFG off and starting the game with the normal renderer.
        try await fixture.persistence.updateAppData { data in
            data.perGameSettings[genshin]?.lsfg = LSFGSettings(enabled: true, multiplier: 99)
        }
        await model.loadLSFGSettings()
        model.clearError()
        model.applyLSFGSettingsChange(for: genshin) { $0.enabled = false }
        await model.waitForLSFGSettingsSave()
        XCTAssertEqual(model.lsfgSettings(for: genshin), LSFGSettings())
        let repaired = try await fixture.persistence.readAppData()
        XCTAssertEqual(repaired.perGameSettings[genshin]?.lsfg, LSFGSettings())
        XCTAssertEqual(repaired.perGameSettings[genshin]?.lastFailure, "preserve diagnostic")
        XCTAssertNil(model.errorMessage)
    }

    func testLSFGLaunchReadsLatestQueuedSettingAndDoesNotWaitForOtherStoresOrGames() async throws {
        let fixture = try await makeScheduler()
        let other = try await makeScheduler()
        let gameID = GameType.genshinImpact.rawValue
        try await fixture.persistence.updateAppData { data in
            data.perGameSettings[gameID] = PerGameSettings(gameID: gameID, lsfg: LSFGSettings(enabled: true))
        }
        let model = SettingsViewModel(
            systemDetector: SystemEnvironmentDetector(), wineVersionManager: fixture.wineManager,
            gameRegistry: fixture.registry,
            fileSystemRepository: GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory()),
            taskScheduler: fixture.scheduler,
            performanceOptionManager: PerformanceOptionManager(persistenceStore: fixture.persistence, logWriter: fixture.logger)
        )
        await model.loadLSFGSettings()
        let gate = LSFGPersistenceTestGate()
        LSFGSettingsPersistence.enqueue(store: fixture.persistence, gameID: gameID) { await gate.wait() }
        model.applyLSFGSettingsChange(for: gameID) { $0.enabled = false }
        model.applyLSFGSettingsChange(for: gameID) { $0.enabled = true }
        model.applyLSFGSettingsChange(for: gameID) { $0.enabled = false }
        XCTAssertFalse(model.lsfgSettings(for: gameID).enabled)
        let launchRead = Task { try await fixture.wineManager.lsfgSettings(for: gameID) }

        // Bound this regression even if the implementation accidentally waits
        // globally: the assertions below then fail instead of hanging XCTest.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            await gate.release()
        }
        defer {
            watchdog.cancel()
            Task { await gate.release() }
        }
        let unrelatedStore = try await other.wineManager.lsfgSettings(for: gameID)
        let unrelatedGame = try await fixture.wineManager.lsfgSettings(for: GameType.zenlessZoneZero.rawValue)
        let releasedBeforeExplicitSignal = await gate.isReleased()
        XCTAssertFalse(releasedBeforeExplicitSignal, "A pending edit must not block another PersistenceStore or another game")
        XCTAssertEqual(unrelatedStore, LSFGSettings())
        XCTAssertEqual(unrelatedGame, LSFGSettings())
        await gate.release()
        watchdog.cancel()

        // No waitForLSFGSettingsSave() here: the same getter used by launch
        // must wait for all queued edits and observe the final disabled value.
        let launchSettings = try await launchRead.value
        XCTAssertFalse(launchSettings.enabled)
        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.perGameSettings[gameID]?.lsfg, launchSettings)
        XCTAssertNil(model.errorMessage)
    }

    func testGameRailOrderMigratesLegacySnapshotsAndNormalizesCatalogChanges() throws {
        let legacy = try JSONDecoder().decode(AppData.self, from: Data(#"{"schemaVersion":4}"#.utf8))
        XCTAssertTrue(legacy.gameRailOrder.isEmpty)
        XCTAssertEqual(GameRailOrder.normalized(legacy.gameRailOrder), GameType.allCases)

        let genshin = GameType.genshinImpact.rawValue, zzz = GameType.zenlessZoneZero.rawValue
        let stored = [zzz, "future-or-retired-game", zzz, genshin]
        XCTAssertEqual(GameRailOrder.normalized(stored), [.zenlessZoneZero, .genshinImpact, .honkaiStarRail, .petitPlanet])
        XCTAssertEqual(GameRailOrder.normalized(stored, catalog: [.genshinImpact, .honkaiStarRail]),
                       [.genshinImpact, .honkaiStarRail])
        let encoded = try JSONEncoder().encode(AppData(gameRailOrder: stored))
        XCTAssertEqual(try JSONDecoder().decode(AppData.self, from: encoded).gameRailOrder, stored)
    }

    func testGameRailOrderRapidSavesPreserveOtherPreferencesAndRestoreOnReopen() async throws {
        let game = Game(id: "installed-genshin-id", type: .genshinImpact, location: nil,
                        state: .notInstalled, version: nil, lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [game])
        try await fixture.persistence.updateAppData {
            $0.lastSelectedGame = game.id
            $0.perGameSettings[game.id] = PerGameSettings(gameID: game.id, graphicsBackend: .gptk)
        }
        let model = gameRailLibraryModel(fixture)
        try await model.loadLibraryPreferences()
        await model.refreshGames()
        let gate = LSFGPersistenceTestGate()
        GameRailOrderPersistence.enqueue(store: fixture.persistence) { await gate.wait() }
        model.setGameRailOrder([.zenlessZoneZero, .genshinImpact, .honkaiStarRail])
        model.setGameRailOrder([.honkaiStarRail, .zenlessZoneZero, .genshinImpact])
        let final: [GameType] = [.zenlessZoneZero, .honkaiStarRail, .genshinImpact, .petitPlanet]
        model.setGameRailOrder(final)
        // Another preferences writer commits while the queued drags wait.
        try await fixture.persistence.updateAppData { $0.backgroundModes[game.id] = "Static" }
        XCTAssertEqual(model.selectedGameId, game.id)
        XCTAssertEqual(model.games.map(\.id), [game.id])
        XCTAssertEqual(model.gameRailOrder, final)

        let reopened = gameRailLibraryModel(fixture)
        let restoration = Task { try await reopened.loadLibraryPreferences() }
        await gate.release()
        try await restoration.value
        await model.waitForGameRailOrderSave()
        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.gameRailOrder, final.map(\.rawValue))
        XCTAssertEqual(saved.games.map(\.id), [game.id])
        XCTAssertEqual(saved.lastSelectedGame, game.id)
        XCTAssertEqual(saved.backgroundModes[game.id], "Static")
        XCTAssertEqual(saved.perGameSettings[game.id]?.graphicsBackend, .gptk)
        XCTAssertEqual(reopened.gameRailOrder, final)
        XCTAssertEqual(reopened.selectedGameId, game.id)
        XCTAssertNil(model.errorMessage)
    }

    func testPartialLibraryRestoresCatalogSelectionToLegacyGameRecord() async throws {
        let installed = Game(id: "legacy-star-rail", type: .honkaiStarRail, location: nil,
                             state: .installed, version: "1.0", lastLaunchDate: nil, solutionApplications: [])
        let fixture = try await makeScheduler(games: [installed])
        try await fixture.persistence.updateAppData {
            $0.lastSelectedGame = GameType.honkaiStarRail.rawValue
            $0.gameRailOrder = [GameType.petitPlanet.rawValue, GameType.honkaiStarRail.rawValue]
        }
        let model = gameRailLibraryModel(fixture)
        try await model.loadLibraryPreferences()
        await model.refreshGames()
        XCTAssertEqual(model.games.map(\.id), [installed.id])
        XCTAssertEqual(model.gameRailOrder, [.petitPlanet, .honkaiStarRail, .genshinImpact, .zenlessZoneZero])
        XCTAssertEqual(model.selectedGameId, installed.id)
        XCTAssertEqual(model.selectedGame?.id, installed.id)

        model.selectGame(id: GameType.petitPlanet.rawValue)
        await model.refreshGames()
        XCTAssertNil(model.selectedGame)
        XCTAssertEqual(model.selectedGameId, GameType.petitPlanet.rawValue)
        XCTAssertEqual(model.gameRailOrder.count, GameType.allCases.count)
    }

    func testGameRailOrderFailureRollsBackOnlyLatestEditToCommittedOrder() async throws {
        let fixture = try await makeScheduler()
        let model = gameRailLibraryModel(fixture)
        let gate = LSFGPersistenceTestGate()
        GameRailOrderPersistence.enqueue(store: fixture.persistence) { await gate.wait() }
        await fixture.persistence.injectWriteFailure("rail fixture failure")
        model.setGameRailOrder([.zenlessZoneZero, .genshinImpact, .honkaiStarRail])
        GameRailOrderPersistence.enqueue(store: fixture.persistence) { await fixture.persistence.clearWriteFailure() }
        let committed: [GameType] = [.honkaiStarRail, .zenlessZoneZero, .genshinImpact, .petitPlanet]
        model.setGameRailOrder(committed)
        await gate.release()
        await model.waitForGameRailOrderSave()
        XCTAssertEqual(model.gameRailOrder, committed)
        XCTAssertNil(model.errorMessage, "A failed older drag must not roll back or report failure over a newer edit")

        await fixture.persistence.injectWriteFailure("rail fixture failure")
        model.setGameRailOrder(GameType.allCases)
        await model.waitForGameRailOrderSave()
        XCTAssertEqual(model.gameRailOrder, committed)
        let writeFailure = PersistenceStore.StoreError.writeFailed("rail fixture failure")
        XCTAssertEqual(model.errorMessage, L10n.text("无法保存游戏图标顺序：%@", writeFailure.localizedDescription))
        let saved = try await fixture.persistence.readAppData()
        XCTAssertEqual(saved.gameRailOrder, committed.map(\.rawValue))
        await fixture.persistence.clearWriteFailure()
    }

    func testGameRailOrderCancelledRestoreDoesNotApplyStoredPreferences() async throws {
        let fixture = try await makeScheduler()
        try await fixture.persistence.updateAppData { $0.gameRailOrder = GameType.allCases.reversed().map(\.rawValue) }
        let model = gameRailLibraryModel(fixture)
        let gate = LSFGPersistenceTestGate()
        GameRailOrderPersistence.enqueue(store: fixture.persistence) { await gate.wait() }
        let restoration = Task { try await model.loadLibraryPreferences() }
        restoration.cancel()
        await gate.release()
        do {
            try await restoration.value
            XCTFail("Cancelled restoration must stop before applying preferences")
        } catch is CancellationError { }
        XCTAssertEqual(model.gameRailOrder, GameType.allCases)
        XCTAssertNil(model.selectedGameId)
    }

    private func gameRailLibraryModel(_ fixture: SchedulerFixture) -> LibraryViewModel {
        LibraryViewModel(gameRegistry: fixture.registry, launchOrchestrator: fixture.launchOrchestrator,
                         persistenceStore: fixture.persistence, taskScheduler: fixture.scheduler,
                         logWriter: fixture.logger)
    }

    func testLegacyLibraryCatalogMigrationPreservesExistingAndRemovedGames() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PersistenceStore(baseURL: base)
        let location = GameLocation(gameID: "legacy-id", bookmarkData: Data([1, 2, 3]),
                                    lastKnownPath: "/existing/game", scope: .readWrite,
                                    resolutionState: .resolvable)
        let existing = Game(id: "legacy-id", type: .genshinImpact, location: location,
                            state: .installed, version: "1.2.3", lastLaunchFailure: "old failure",
                            lastLaunchDate: Date(timeIntervalSince1970: 1000), solutionApplications: [])
        try await store.writeAppData(AppData(games: [existing], backgroundModes: [existing.id: "Static"],
                                             lastSelectedGame: existing.id))
        let fixture = try await makeScheduler(store: store)
        let snapshot = await fixture.registry.currentSnapshot()
        XCTAssertEqual(snapshot.state, .loaded)
        XCTAssertEqual(snapshot.games.map(\.id), [existing.id, GameType.petitPlanet.rawValue], "Add the new title while respecting removed legacy games")
        let migrated = try await store.readAppData()
        XCTAssertEqual(migrated.knownBuiltInGameTypes, GameType.allCases.map(\.rawValue))
        XCTAssertEqual(migrated.games.first?.location, location)
        XCTAssertEqual(migrated.games.first?.state, .installed)
        XCTAssertEqual(migrated.games.first?.version, "1.2.3")
        XCTAssertEqual(migrated.games.first?.lastLaunchFailure, "old failure")
        XCTAssertEqual(migrated.games.first?.lastLaunchDate, existing.lastLaunchDate)
        XCTAssertEqual(migrated.lastSelectedGame, existing.id)
        XCTAssertEqual(migrated.backgroundModes[existing.id], "Static")

        let before = try Data(contentsOf: base.appendingPathComponent("AppData.json"))
        await store.injectWriteFailure("unexpected second migration")
        await fixture.registry.initialize()
        let again = await fixture.registry.currentSnapshot()
        XCTAssertEqual(again.state, .loaded, "A completed migration must not write again")
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("AppData.json")), before)
    }

    func testCatalogMigrationOnlyAddsNewlyIntroducedGameAndRemembersRemoval() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PersistenceStore(baseURL: base)
        let existing = Game(id: "legacy-id", type: .genshinImpact, location: nil,
                            state: .launchFailed, version: "1.0", lastLaunchDate: nil, solutionApplications: [])
        // Removed legacy games stay absent when Petit Planet joins the catalog.
        let known = [GameType.genshinImpact.rawValue, GameType.honkaiStarRail.rawValue,
                     GameType.zenlessZoneZero.rawValue, "future-unknown"]
        try await store.writeAppData(AppData(games: [existing], knownBuiltInGameTypes: known))
        let fixture = try await makeScheduler(store: store)
        let snapshot = await fixture.registry.currentSnapshot()
        XCTAssertEqual(snapshot.state, .loaded)
        XCTAssertEqual(snapshot.games.map(\.id), [existing.id, GameType.petitPlanet.rawValue])
        XCTAssertEqual(snapshot.games.last?.state, .notInstalled)
        XCTAssertNil(snapshot.games.last?.location)
        let first = try await store.readAppData()
        XCTAssertEqual(first.knownBuiltInGameTypes, known + [GameType.petitPlanet.rawValue])
        XCTAssertEqual(first.games.first?.state, .launchFailed)
        XCTAssertEqual(first.games.first?.version, "1.0")

        try await fixture.registry.removeGame(id: GameType.petitPlanet.rawValue)
        await fixture.registry.initialize()
        let afterRemoval = await fixture.registry.currentSnapshot()
        XCTAssertEqual(afterRemoval.state, .loaded)
        XCTAssertEqual(afterRemoval.games.map(\.id), [existing.id], "A deliberately removed game must stay removed after restart")
    }

    func testCatalogMigrationDistinguishesFreshInstallFromPersistedEmptyLibrary() async throws {
        let fresh = try await makeScheduler()
        let freshSnapshot = await fresh.registry.currentSnapshot()
        XCTAssertEqual(freshSnapshot.games.map(\.type), GameType.allCases)
        let freshData = try await fresh.persistence.readAppData()
        XCTAssertEqual(freshData.knownBuiltInGameTypes, GameType.allCases.map(\.rawValue))

        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PersistenceStore(baseURL: base)
        // Other services may create an empty untracked AppData first.
        try await store.writeAppData(AppData(games: []))
        let oldEmpty = try await makeScheduler(store: store)
        let oldSnapshot = await oldEmpty.registry.currentSnapshot()
        XCTAssertEqual(oldSnapshot.games.map(\.type), GameType.allCases)
        let oldData = try await store.readAppData()
        XCTAssertEqual(oldData.knownBuiltInGameTypes, GameType.allCases.map(\.rawValue))

        for game in oldSnapshot.games { try await oldEmpty.registry.removeGame(id: game.id) }
        await oldEmpty.registry.initialize()
        let cleared = await oldEmpty.registry.currentSnapshot()
        XCTAssertTrue(cleared.games.isEmpty, "A tracked empty library reflects user removal")

        try await store.updateAppData {
            $0.gameRailOrder = [GameType.zenlessZoneZero.rawValue]
            $0.lastSelectedGame = GameType.petitPlanet.rawValue
        }
        let home = gameRailLibraryModel(oldEmpty)
        try await home.loadLibraryPreferences()
        await home.refreshGames()
        XCTAssertEqual(home.gameRailOrder, [.zenlessZoneZero, .genshinImpact, .honkaiStarRail, .petitPlanet])
        XCTAssertEqual(home.selectedGameId, GameType.petitPlanet.rawValue)
        XCTAssertNil(home.selectedGame)
        XCTAssertTrue(home.games.isEmpty)
    }

    func testCatalogMigrationRejectsIDCollisionAndPreservesOriginalData() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PersistenceStore(baseURL: base)
        let occupied = Game(id: GameType.honkaiStarRail.rawValue, type: .genshinImpact, location: nil,
                            state: .notInstalled, version: "keep", lastLaunchDate: nil, solutionApplications: [])
        try await store.writeAppData(AppData(games: [occupied], knownBuiltInGameTypes: [GameType.genshinImpact.rawValue]))
        let dataURL = base.appendingPathComponent("AppData.json")
        let before = try Data(contentsOf: dataURL)
        let fixture = try await makeScheduler(store: store)
        let snapshot = await fixture.registry.currentSnapshot()
        guard case .recoveryRequired = snapshot.state else { return XCTFail("A conflicting new ID must require recovery") }
        XCTAssertEqual(try Data(contentsOf: dataURL), before, "Collision must not rewrite user data")
    }

    func testCatalogMigrationWriteFailureCanRetryWithoutChangingOriginalData() async throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PersistenceStore(baseURL: base)
        let existing = Game(id: GameType.genshinImpact.rawValue, type: .genshinImpact, location: nil,
                            state: .notInstalled, version: "keep", lastLaunchDate: nil, solutionApplications: [])
        try await store.writeAppData(AppData(games: [existing], knownBuiltInGameTypes: [GameType.genshinImpact.rawValue]))
        let dataURL = base.appendingPathComponent("AppData.json")
        let before = try Data(contentsOf: dataURL)
        await store.injectWriteFailure("test migration failure")
        let fixture = try await makeScheduler(store: store)
        let failed = await fixture.registry.currentSnapshot()
        guard case .loadingFailed = failed.state else { return XCTFail("A failed write must not report a loaded catalog") }
        XCTAssertEqual(try Data(contentsOf: dataURL), before)
        await store.setWriteFailure(nil)
        await fixture.registry.initialize()
        let recovered = await fixture.registry.currentSnapshot()
        XCTAssertEqual(recovered.state, .loaded)
        XCTAssertEqual(recovered.games.map(\.type), GameType.allCases)
        let recoveredData = try await store.readAppData()
        XCTAssertEqual(recoveredData.games.first?.version, "keep")
    }

    func testSophonPatchNetworkFailureDoesNotSilentlyDownloadFullAndCanRetry() async throws {
        for scenario in ["metadata", "predownload", "update"] {
            let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: base) }
            let game = base.appendingPathComponent("game", isDirectory: true)
            try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
            let old = Data((0..<2048).map { UInt8($0 % 256) })
            var updated = old
            updated.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
            let expected = updated
            let executable = game.appendingPathComponent("YuanShen.exe")
            try old.write(to: executable)
            let config = "[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n"
            let configURL = game.appendingPathComponent("config.ini")
            try Data(config.utf8).write(to: configURL)
            let fixture = try SophonUpdateFixture.make(old: old, new: expected, corruptPatch: false)
            SophonUpdateFixtureProtocol.configure(fixture.responses, patch: fixture.patch)
            if scenario == "update" { SophonUpdateFixtureProtocol.promoteMain() }
            SophonUpdateFixtureProtocol.fail([scenario == "metadata" ? "getPatchBuild" : "patch-object"])
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let installer = SophonInstaller(session: session)
            do {
                if scenario == "update" {
                    _ = try await installer.run(game: .genshinImpact, destination: game, mode: .update) { _ in }
                } else {
                    _ = try await installer.preDownload(game: .genshinImpact, destination: game, expectedVersion: "2.0.0") { _ in }
                }
                XCTFail("Network failure must be reported: \(scenario)")
            } catch { }
            XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("chunk"), scenario)
            XCTAssertEqual(try Data(contentsOf: executable), old, scenario)
            XCTAssertEqual(try Data(contentsOf: configURL), Data(config.utf8), scenario)
            SophonUpdateFixtureProtocol.fail([])
            SophonUpdateFixtureProtocol.clearRequests()
            if scenario == "update" {
                _ = try await installer.run(game: .genshinImpact, destination: game, mode: .update) { _ in }
                XCTAssertEqual(try Data(contentsOf: executable), expected)
                try await installer.finalizeCommittedUpdate(destination: game, game: .genshinImpact)
            } else {
                _ = try await installer.preDownload(game: .genshinImpact, destination: game, expectedVersion: "2.0.0") { _ in }
                XCTAssertEqual(try Data(contentsOf: executable), old)
            }
            XCTAssertTrue(SophonUpdateFixtureProtocol.requests().contains("patch-object"), scenario)
            XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("chunk"), scenario)
        }
    }

    func testSophonInstallRejectsFIFOReceiptWithoutBlocking() async throws {
        let game = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: game) }
        try SophonResumeCache.ensureOwnedRoot(destination: game, game: .genshinImpact)
        let receipt = game.appendingPathComponent(SophonInstaller.resumeDirectoryName).appendingPathComponent("committed-install.json")
        XCTAssertEqual(mkfifo(receipt.path, mode_t(0o600)), 0)
        do {
            _ = try await SophonInstaller().run(game: .genshinImpact, destination: game, mode: .install) { _ in }
            XCTFail("A FIFO is not a valid install receipt")
        } catch { }
    }

    func testSophonCorruptFullCacheUsesPatchInsteadOfRedownloadingFull() async throws {
        let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let game = base.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        var expected = old
        expected.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
        var invalidSource = old
        invalidSource[1] ^= 1
        let executable = game.appendingPathComponent("YuanShen.exe")
        try invalidSource.write(to: executable)
        try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: game.appendingPathComponent("config.ini"))
        let fixture = try SophonUpdateFixture.make(old: old, new: expected, corruptPatch: false)
        SophonUpdateFixtureProtocol.configure(fixture.responses, patch: fixture.patch)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let installer = SophonInstaller(session: session)
        SophonUpdateFixtureProtocol.promoteMain()
        _ = try await installer.downloadUpdate(game: .genshinImpact, destination: game) { _ in }
        XCTAssertTrue(SophonUpdateFixtureProtocol.requests().contains("chunk"))
        // When every FULL chunk is already verified, the patch service may be
        // unavailable without preventing the cached resources being reused.
        SophonUpdateFixtureProtocol.clearRequests()
        SophonUpdateFixtureProtocol.fail(["getPatchBuild"])
        _ = try await installer.downloadUpdate(game: .genshinImpact, destination: game) { _ in }
        XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("getPatchBuild"))
        XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("chunk"))
        SophonUpdateFixtureProtocol.fail([])
        let root = game.appendingPathComponent(SophonInstaller.resumeDirectoryName)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let paths = enumerator.allObjects.compactMap { $0 as? URL }.filter { $0.pathExtension == "data" }
        let dataURL = try XCTUnwrap(paths.first)
        var damaged = try Data(contentsOf: dataURL)
        damaged[0] ^= 1
        try damaged.write(to: dataURL)
        try old.write(to: executable)
        SophonUpdateFixtureProtocol.clearRequests()
        _ = try await installer.downloadUpdate(game: .genshinImpact, destination: game) { _ in }
        XCTAssertTrue(SophonUpdateFixtureProtocol.requests().contains("patch-object"))
        XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("chunk"))
        XCTAssertEqual(try Data(contentsOf: executable), old)
    }

    func testOptInOfficialSophonPatchSampleAgainstInstalledSource() async throws {
        guard ProcessInfo.processInfo.environment["MIPLAY_SOPHON_LIVE_SAMPLE"] == "1" else {
            throw XCTSkip("Set MIPLAY_SOPHON_LIVE_SAMPLE=1 to run the official read-only sample")
        }
        let appData = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MiPlay/AppData.json")
        let rootObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: appData)) as? [String: Any])
        let games = try XCTUnwrap(rootObject["games"] as? [[String: Any]])
        let game = try XCTUnwrap(games.first { $0["type"] as? String == "GenshinImpact" })
        let sourceVersion = try XCTUnwrap(game["version"] as? String)
        let location = try XCTUnwrap(game["location"] as? [String: Any])
        let encoded = try XCTUnwrap(location["bookmarkData"] as? String)
        let bookmark = try XCTUnwrap(Data(base64Encoded: encoded))
        var stale = false
        let root = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw XCTSkip("The game bookmark needs renewal") }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let metadata = SophonMetadataClient()
        let availableBuild = try await metadata.fetchPreDownloadBuild(for: .genshinImpact)
        let build = try XCTUnwrap(availableBuild)
        guard build.diffTags.contains(sourceVersion) else { throw XCTSkip("No direct patch for installed version") }
        let patches = try await SophonPatchClient().fetch(build: build, from: sourceVersion)
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var selected: (SophonPatchFile, SophonPatchCategory, URL)?
        for category in patches {
            guard let fullCategory = build.categories.first(where: { $0.id == category.id }) else { continue }
            let full = try await metadata.downloadManifest(fullCategory)
            let byPath = Dictionary(uniqueKeysWithValues: full.map { ($0.path.lowercased(), $0) })
            for patch in category.files.sorted(by: { $0.objectSize < $1.objectSize }) {
                guard patch.length <= 1024 * 1024,
                      patch.size <= 20 * 1024 * 1024, patch.originalSize <= 20 * 1024 * 1024,
                      let path = patch.originalPath, let originalHash = patch.originalMD5,
                      let target = byPath[patch.path.lowercased()], target.size == patch.size,
                      target.md5.lowercased() == patch.md5.lowercased(), SophonPatchClient.safePath(path) else { continue }
                var source = canonicalRoot
                var safe = true
                for component in path.split(separator: "/") {
                    source.appendPathComponent(String(component))
                    var info = stat()
                    if lstat(source.path, &info) != 0 || (info.st_mode & S_IFMT) == S_IFLNK { safe = false; break }
                }
                guard safe, let attrs = try? FileManager.default.attributesOfItem(atPath: source.path),
                      (attrs[.size] as? NSNumber)?.uint64Value == patch.originalSize,
                      let reader = try? StreamingFileHasher<Insecure.MD5>(path: source.path) else { continue }
                let hash = try reader.hash().digest
                reader.close()
                if hash == originalHash { selected = (patch, category, source); break }
            }
            if selected != nil { break }
        }
        guard let (entry, category, source) = selected else { throw XCTSkip("No small patch has a matching installed source") }
        let url = try XCTUnwrap(URL(string: category.prefix.appendingPathComponent(entry.objectID).absoluteString + category.suffix))
        var request = URLRequest(url: url)
        request.setValue("bytes=\(entry.offset)-\(entry.offset + entry.length - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (stream, response) = try await URLSession.shared.bytes(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        guard http.statusCode == 206, http.url?.host == url.host,
              http.value(forHTTPHeaderField: "Content-Range")?.lowercased() ==
                "bytes \(entry.offset)-\(entry.offset + entry.length - 1)/\(entry.objectSize)" else {
            throw SophonProtocolError.invalidResponse("官方未返回预期的有限范围")
        }
        var bytes = Data()
        for try await byte in stream {
            guard bytes.count < Int(entry.length) else { throw SophonProtocolError.corrupt("官方样本范围超出限制") }
            bytes.append(byte)
        }
        XCTAssertEqual(bytes.count, Int(entry.length))
        let temporary = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let diff = temporary.appendingPathComponent("patch")
        let result = temporary.appendingPathComponent("result")
        try bytes.write(to: diff)
        let applied = try await SophonInstaller().stagePatch(source: source, diff: diff, output: result, entry: entry, diffOffset: 0)
        XCTAssertTrue(applied, "The official sample must produce the FULL manifest's verified target")
        if applied { XCTAssertEqual(try Data(contentsOf: result).count, Int(entry.size)) }
        print("Official Sophon sample: patch=\(entry.length) bytes, object=\(entry.objectSize) bytes, output=\(entry.size) bytes; target MD5 verified")
    }

    func testSophonIncrementalPatchDependenciesAndCycleResumeUseOldSourcesUntilLastConsumer() async throws {
        for cycle in [false, true] {
            let game = try makeTemporaryDirectory().resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: game) }
            let old = Data((0..<2048).map { UInt8($0 % 256) })
            var updated = old
            updated.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
            let expected = updated
            for path in ["YuanShen.exe", "A.bin", "B.bin"] { try old.write(to: game.appendingPathComponent(path)) }
            let config = Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            try config.write(to: game.appendingPathComponent("config.ini"))
            let dependencies = ["A.bin": "B.bin", "B.bin": cycle ? "A.bin" : "YuanShen.exe"]
            let fixture = try SophonUpdateFixture.graph(old: old, new: expected, originalByTarget: dependencies)
            SophonUpdateFixtureProtocol.configure(fixture.responses, patch: fixture.patch)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let first = SophonInstaller(session: session)
            _ = try await first.preDownload(game: .genshinImpact, destination: game, expectedVersion: "2.0.0") { _ in }
            SophonUpdateFixtureProtocol.promoteMain()
            SophonUpdateFixtureProtocol.clearRequests()
            let firstRun = Task {
                try await first.run(game: .genshinImpact, destination: game, mode: .update) { progress in
                    guard matchesLocalizedProgress(progress.message, key: "已安装 %@/%@ 个文件") else { return }
                    let installed = ["A.bin", "B.bin"].filter { (try? Data(contentsOf: game.appendingPathComponent($0))) == expected }
                    if installed.count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do { _ = try await firstRun.value; XCTFail("Expected a pause after the first dependency consumer") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            let firstRequests = SophonUpdateFixtureProtocol.requests()
            XCTAssertFalse(firstRequests.contains("patch-object"), "The first batch should use predownloaded data")
            XCTAssertFalse(firstRequests.contains("chunk"), "A valid dependency must not fall back to FULL")
            XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("config.ini")), config)
            SophonUpdateFixtureProtocol.clearRequests()
            let retry = SophonInstaller(session: session)
            let recovered = try await retry.recover(destination: game, game: .genshinImpact)
            XCTAssertNil(recovered)
            _ = try await retry.run(game: .genshinImpact, destination: game, mode: .update) { _ in }
            XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("A.bin")), expected)
            XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("B.bin")), expected)
            XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("YuanShen.exe")), old,
                           "An unchanged source outside the update targets must be preserved")
            let resumedRequests = SophonUpdateFixtureProtocol.requests()
            XCTAssertFalse(resumedRequests.contains("patch-object"), "A shared patch segment cannot be cleaned before its last consumer")
            XCTAssertFalse(resumedRequests.contains("chunk"), "Cycle recovery must retain the exact old source, not download FULL")
            try await retry.finalizeCommittedUpdate(destination: game, game: .genshinImpact)
            let pending = await retry.hasPendingTransaction(destination: game)
            XCTAssertFalse(pending)
        }
    }

    func testReleasedUpdateDownloadsWhileInstalledFilesAreInUseAndAppliesCachedResources() async throws {
        for usePatch in [true, false] {
            let game = try makeTemporaryDirectory().resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: game) }
            let old = Data((0..<2048).map { UInt8($0 % 256) })
            var expected = old
            expected.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
            let executable = game.appendingPathComponent("YuanShen.exe")
            var installed = old
            if !usePatch { installed[1] ^= 1 }
            try installed.write(to: executable)
            let originalConfig = Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            let config = game.appendingPathComponent("config.ini")
            try originalConfig.write(to: config)
            let fixture = try SophonUpdateFixture.make(old: old, new: expected, corruptPatch: false)
            var responses = fixture.responses
            // Only the released branch is present, as it may be after launch day.
            var branches = try XCTUnwrap(JSONSerialization.jsonObject(with: responses["branches-main"]!) as? [String: Any])
            var payload = try XCTUnwrap(branches["data"] as? [String: Any])
            var items = try XCTUnwrap(payload["game_branches"] as? [[String: Any]])
            items[0].removeValue(forKey: "pre_download")
            payload["game_branches"] = items
            branches["data"] = payload
            responses["branches-main"] = try JSONSerialization.data(withJSONObject: branches)
            SophonUpdateFixtureProtocol.configure(responses, patch: fixture.patch)
            SophonUpdateFixtureProtocol.promoteMain()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let installer = SophonInstaller(session: session)
            let openExecutable = try FileHandle(forReadingFrom: executable)
            let prepared = try await installer.downloadUpdate(game: .genshinImpact, destination: game) { _ in }
            XCTAssertEqual(prepared.version, "2.0.0")
            let downloaded = SophonUpdateFixtureProtocol.requests()
            XCTAssertEqual(downloaded.filter { $0 == (usePatch ? "patch-object" : "chunk") }.count, 1)
            XCTAssertFalse(downloaded.contains(usePatch ? "chunk" : "patch-object"))
            XCTAssertEqual(try openExecutable.readToEnd(), installed)
            XCTAssertEqual(try Data(contentsOf: executable), installed)
            XCTAssertEqual(try Data(contentsOf: config), originalConfig)
            let transaction = game.appendingPathComponent(SophonInstaller.transactionDirectoryName)
            XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
            try openExecutable.close()

            SophonUpdateFixtureProtocol.clearRequests()
            do {
                _ = try await installer.run(game: .genshinImpact, destination: game, mode: .update,
                                            expectedUpdateVersion: "1.9.0") { _ in }
                XCTFail("Installation must use the release approved at the end of the download")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: transaction.path))
            XCTAssertEqual(try Data(contentsOf: executable), installed)
            let applied = try await installer.run(game: .genshinImpact, destination: game, mode: .update,
                                                  expectedUpdateVersion: prepared.version) { _ in }
            XCTAssertEqual(applied.version, prepared.version)
            XCTAssertEqual(try Data(contentsOf: executable), expected)
            XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("game_version=2.0.0"))
            let applicationRequests = SophonUpdateFixtureProtocol.requests()
            XCTAssertFalse(applicationRequests.contains("patch-object"))
            XCTAssertFalse(applicationRequests.contains("chunk"))
            try await installer.finalizeCommittedUpdate(destination: game, game: .genshinImpact)
        }
    }

    func testReleasedUpdateReportsCombinedPatchAndFullDownloadProgress() async throws {
        let game = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: game) }
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        var new = old
        new.replaceSubrange(700..<705, with: Data("ABCDE".utf8))
        try old.write(to: game.appendingPathComponent("YuanShen.exe"))
        try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: game.appendingPathComponent("config.ini"))
        let fixture = try SophonUpdateFixture.graph(old: old, new: new,
            originalByTarget: ["patch-target.bin": "YuanShen.exe", "full-target.bin": "absent-source.bin"])
        SophonUpdateFixtureProtocol.configure(fixture.responses, patch: fixture.patch)
        SophonUpdateFixtureProtocol.promoteMain()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let progress = SophonUpdateProgressRecorder()
        let installer = SophonInstaller(session: session, preDownloadAvailableBytes: { _ in UInt64.max })
        _ = try await installer.downloadUpdate(game: .genshinImpact, destination: game) { await progress.record($0) }

        let patchBytes = Int64(fixture.patch.count)
        let fullBytes = Int64(try XCTUnwrap(fixture.responses["chunk"]).count)
        let total = patchBytes + fullBytes
        let transfers = await progress.snapshot().filter { $0.bytesTotal != nil }
        XCTAssertTrue(transfers.allSatisfy { $0.bytesTotal == total })
        let received = transfers.map(\.bytesCompleted)
        XCTAssertEqual(received, received.sorted())
        XCTAssertEqual(received.first, 0)
        XCTAssertEqual(received.last, total)
        XCTAssertTrue(transfers.contains {
            $0.bytesCompleted == patchBytes && $0.fractionCompleted == Double(patchBytes) / Double(total)
        })
        XCTAssertEqual(transfers.last?.fractionCompleted, 1)
        let requests = SophonUpdateFixtureProtocol.requests()
        XCTAssertEqual(requests.filter { $0 == "patch-object" }.count, 1)
        XCTAssertEqual(requests.filter { $0 == "chunk" }.count, 1)
    }

    func testPlayingSessionPredownloadsThenAppliesReleasedUpdateOnlyAfterExit() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        var new = old
        new.replaceSubrange(700..<705, with: Data("ABCDE".utf8))
        let executable = root.appendingPathComponent("YuanShen.exe")
        try old.write(to: executable)
        let config = root.appendingPathComponent("config.ini")
        let original = Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
        try original.write(to: config)
        let server = try SophonUpdateFixture.make(old: old, new: new, corruptPatch: false)
        SophonUpdateFixtureProtocol.configure(server.responses, patch: server.patch)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
        let id = GameType.genshinImpact.rawValue
        let token = Data([0x42])
        let location = GameLocation(gameID: id, bookmarkData: token, lastKnownPath: root.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: id, type: .genshinImpact, location: location, state: .installed,
                        version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: root, isStale: false) },
                                        refresh: { _, _ in token }, startAccessing: { _ in true }, stopAccessing: { _ in })
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver,
                                              sophonSession: URLSession(configuration: configuration))
        await fixture.scheduler.initialize()
        try await fixture.registry.transitionGame(id: id, to: .launching)
        try await fixture.registry.transitionGame(id: id, to: .running)
        var session = try GameInstallationLease.acquireIfAvailable(at: root, access: .play)
        XCTAssertNotNil(session)
        let preload = try await fixture.scheduler.enqueue(type: .gamePredownload, gameId: id, context: [
            "predownloadVersion": "2.0.0", "predownloadLocationBookmark": token.base64EncodedString(),
            "predownloadLocationPath": root.path
        ])
        let ready = try await waitForTask(preload, scheduler: fixture.scheduler)
        XCTAssertEqual(ready.outcome, "gamePredownloaded", ready.error ?? "")
        XCTAssertEqual(try Data(contentsOf: executable), old)
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertTrue(SophonUpdateFixtureProtocol.requests().contains("patch-object"))

        SophonUpdateFixtureProtocol.promoteMain()
        SophonUpdateFixtureProtocol.clearRequests()
        let release = try await fixture.scheduler.enqueue(type: .gameUpdate, gameId: id)
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            let transfer = try await fixture.scheduler.taskSnapshot(id: release)
            if transfer.phaseDescription == ScheduledTask.sophonWaitingForGameExitPhaseDescription { break }
            guard transfer.state != .failed, ContinuousClock.now < deadline else {
                return XCTFail("Update never reached the exit gate: " + (transfer.error ?? transfer.phaseDescription))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try Data(contentsOf: executable), old)
        XCTAssertEqual(try Data(contentsOf: config), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(SophonInstaller.transactionDirectoryName).path))
        try await fixture.registry.commitProcessExit(gameID: id, processID: UUID(), statusCode: 0, terminatedBySignal: false)
        XCTAssertNotNil(session)
        session = nil
        let applied = try await waitForTask(release, scheduler: fixture.scheduler, timeout: 10)
        XCTAssertEqual(applied.outcome, "gameUpdated", applied.error ?? "")
        XCTAssertEqual(try Data(contentsOf: executable), new)
        let installed = await fixture.registry.getGame(by: id)
        XCTAssertEqual(installed?.version, "2.0.0")
        XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("patch-object"))
        XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("chunk"))
    }

    func testReleasedUpdateWithLimitedSpaceDownloadsOneFileAtATimeAfterExit() async throws {
        let root = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ["YuanShen.exe", "A.bin", "B.bin"]
        let old = Data(repeating: 0x41, count: 2 * 1024)
        let new = Data(repeating: 0x42, count: old.count)
        for path in paths { try old.write(to: root.appendingPathComponent(path)) }
        let config = root.appendingPathComponent("config.ini")
        let original = Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
        try original.write(to: config)
        let server = try SophonUpdateFixture.graph(old: old, new: new, originalByTarget:
            Dictionary(uniqueKeysWithValues: paths.map { ($0, "missing-source.bin") }))
        SophonUpdateFixtureProtocol.configure(server.responses, patch: server.patch)
        SophonUpdateFixtureProtocol.promoteMain()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let id = GameType.genshinImpact.rawValue
        let token = Data([0x42])
        let location = GameLocation(gameID: id, bookmarkData: token, lastKnownPath: root.path,
                                    scope: .readWrite, resolutionState: .resolvable)
        let game = Game(id: id, type: .genshinImpact, location: location, state: .installed,
                        version: "1.0.0", lastLaunchDate: nil, solutionApplications: [])
        let resolver = BookmarkResolver(resolve: { _ in .init(url: root, isStale: false) },
                                        refresh: { _, _ in token }, startAccessing: { _ in true }, stopAccessing: { _ in })
        // 5 KiB above the reserve can stage one 2 KiB replacement even if
        // staging needs a copy, but cannot hold all three replacements at once.
        let freeBytes = SophonInstaller.preDownloadSpaceReserve + 5 * 1024
        let fixture = try await makeScheduler(games: [game], bookmarkResolver: resolver, sophonSession: session,
                                              sophonAvailableBytes: { _ in freeBytes })
        await fixture.scheduler.initialize()
        try await fixture.registry.transitionGame(id: id, to: .launching)
        try await fixture.registry.transitionGame(id: id, to: .running)
        var playing = try GameInstallationLease.acquireIfAvailable(at: root, access: .play)
        XCTAssertNotNil(playing)

        let update = try await fixture.scheduler.enqueue(type: .gameUpdate, gameId: id)
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            let task = try await fixture.scheduler.taskSnapshot(id: update)
            if task.phaseDescription == ScheduledTask.sophonLowSpaceWaitingForGameExitPhaseDescription { break }
            guard task.state == .pending || task.state == .running, ContinuousClock.now < deadline else {
                try? await fixture.scheduler.cancel(taskId: update)
                return XCTFail("Limited-space update never reached the exit gate: " + (task.error ?? task.phaseDescription))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waitingRequests = SophonUpdateFixtureProtocol.requests()
        XCTAssertTrue(waitingRequests.contains("getBuild"))
        XCTAssertFalse(waitingRequests.contains("chunk"))
        XCTAssertFalse(waitingRequests.contains("patch-object"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(SophonInstaller.transactionDirectoryName).path))
        for path in paths { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), old) }
        XCTAssertEqual(try Data(contentsOf: config), original)

        try await fixture.registry.commitProcessExit(gameID: id, processID: UUID(), statusCode: 0, terminatedBySignal: false)
        XCTAssertNotNil(playing)
        playing = nil
        let completed = try await waitForTask(update, scheduler: fixture.scheduler, timeout: 10)
        XCTAssertEqual(completed.state, .completed, completed.error ?? "")
        XCTAssertEqual(completed.outcome, "gameUpdated")
        XCTAssertEqual(SophonUpdateFixtureProtocol.requests().filter { $0 == "chunk" }.count, paths.count)
        for path in paths { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), new) }
        let installed = await fixture.registry.getGame(by: id)
        XCTAssertEqual(installed?.version, "2.0.0")
    }

    func testCompressedPatchMetadataAllowsRangesAndKeepsWholeArchiveFallback() async throws {
        let fixture = try SophonUpdateFixture.make(old: Data([1]), new: Data([2]), corruptPatch: false, zstdPatch: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        SophonUpdateFixtureProtocol.configure(fixture.responses, patch: fixture.patch)
        let metadata = SophonMetadataClient(session: session)
        let predownload = try await metadata.fetchPreDownloadBuild(for: .genshinImpact)
        let build = try XCTUnwrap(predownload)
        let client = SophonPatchClient(session: session)
        let addressable = try await client.fetch(build: build, from: "1.0.0", allowCompressedFallback: true)
        XCTAssertEqual(addressable.map(\.id), ["game"])
        XCTAssertEqual(addressable.first?.files.count, 1)

        var responses = fixture.responses
        let descriptor = try XCTUnwrap(responses["getPatchBuild"])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: descriptor) as? [String: Any])
        var data = try XCTUnwrap(json["data"] as? [String: Any])
        var entries = try XCTUnwrap(data["manifests"] as? [[String: Any]])
        entries[0]["stats"] = ["1.0.0": ["compressed_size": "35", "uncompressed_size": "54"]]
        data["manifests"] = entries
        json["data"] = data
        responses["getPatchBuild"] = try JSONSerialization.data(withJSONObject: json)
        SophonUpdateFixtureProtocol.configure(responses, patch: fixture.patch)
        let fallback = try await client.fetch(build: build, from: "1.0.0", allowCompressedFallback: true)
        XCTAssertTrue(fallback.isEmpty)
        XCTAssertFalse(SophonUpdateFixtureProtocol.requests().contains("diff"))
        do {
            _ = try await client.fetch(build: build, from: "1.0.0")
            XCTFail("Predownload must not complete with a non-addressable patch")
        } catch SophonProtocolError.unsupported { }
    }

    func testSophonPatchPredownloadReusesCacheAndUpdateFallsBackWhenNeeded() async throws {
        for scenario in ["reuse", "zstd-reuse", "bad-source", "bad-patch", "raw", "raw-corrupt"] {
            let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: base) }
            let game = base.appendingPathComponent("game", isDirectory: true)
            try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
            let old = Data((0..<2048).map { UInt8($0 % 256) })
            var expected = old
            expected.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
            var installed = old
            if scenario == "bad-source" { installed[1] ^= 1 }
            let executable = game.appendingPathComponent("YuanShen.exe")
            let target = game.appendingPathComponent(scenario.hasPrefix("raw") ? "new-resource.bin" : "YuanShen.exe")
            try installed.write(to: executable)
            let configURL = game.appendingPathComponent("config.ini")
            let config = "[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n"
            try Data(config.utf8).write(to: configURL)
            let fixture = try SophonUpdateFixture.make(old: old, new: expected,
                                                        corruptPatch: scenario == "bad-patch" || scenario == "raw-corrupt",
                                                        rawNewFile: scenario == "raw" || scenario == "raw-corrupt",
                                                        zstdPatch: scenario == "zstd-reuse")
            SophonUpdateFixtureProtocol.configure(fixture.responses, patch: fixture.patch)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SophonUpdateFixtureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let installer = SophonInstaller(session: session)
            let progress = SophonUpdateProgressRecorder()
            SophonUpdateFixtureProtocol.fail(["full", "audio-full", "chunk"])
            if scenario == "bad-source" {
                try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: executable.path)
            }
            _ = try await installer.preDownload(game: .genshinImpact, destination: game, expectedVersion: "2.0.0") { await progress.record($0) }
            if scenario == "bad-source" {
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: executable.path)
            }
            XCTAssertEqual(try Data(contentsOf: executable), installed, scenario)
            if scenario.hasPrefix("raw") { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
            XCTAssertEqual(try Data(contentsOf: configURL), Data(config.utf8), scenario)
            let preRequests = SophonUpdateFixtureProtocol.requests()
            XCTAssertTrue(preRequests.contains("patch-object"), scenario)
            XCTAssertTrue(Set(preRequests).isDisjoint(with: ["full", "audio-full", "chunk"]), scenario)
            let updates = await progress.snapshot()
            XCTAssertTrue(updates.contains { matchesLocalizedProgress($0.message, key: "正在预下载差分资源（阶段进度，%@/%@ 组）") && $0.bytesCompleted == Int64(fixture.patch.count) && $0.bytesTotal == Int64(fixture.patch.count) },
                          "Patch progress must report actual selected bytes")
            let fullBytes = Int64(try XCTUnwrap(fixture.responses["chunk"]).count)
            let preExpected = Int64(fixture.patch.count)
            let preEvents = await progress.snapshot()
            let preFinal = try XCTUnwrap(preEvents.last)
            XCTAssertEqual(preFinal.bytesCompleted, preExpected, scenario)
            XCTAssertEqual(preFinal.bytesTotal, preExpected, scenario)
            SophonUpdateFixtureProtocol.fail([])
            SophonUpdateFixtureProtocol.promoteMain()
            SophonUpdateFixtureProtocol.clearRequests()
            let updateProgress = SophonUpdateProgressRecorder()
            _ = try await installer.run(game: .genshinImpact, destination: game, mode: .update) { await updateProgress.record($0) }
            XCTAssertEqual(try Data(contentsOf: target), expected, scenario)
            if scenario.hasPrefix("raw") { XCTAssertEqual(try Data(contentsOf: executable), installed, scenario) }
            XCTAssertTrue(try String(contentsOf: configURL, encoding: .utf8).contains("game_version=2.0.0"))
            let updateRequests = SophonUpdateFixtureProtocol.requests()
            XCTAssertFalse(updateRequests.contains("patch-object"), "A pre-downloaded patch must be reused")
            if scenario == "bad-source" || scenario == "bad-patch" || scenario == "raw-corrupt" { XCTAssertTrue(updateRequests.contains("chunk")) }
            else { XCTAssertFalse(updateRequests.contains("chunk")) }
            let updateEvents = await updateProgress.snapshot()
            let updateFinal = try XCTUnwrap(updateEvents.last)
            XCTAssertEqual(updateFinal.message, ScheduledTask.sophonCommitPhaseDescription, scenario)
            XCTAssertEqual(updateFinal.fractionCompleted, 0.99, "Registration must finish before displaying completion")
            XCTAssertNil(updateFinal.bytesTotal, "Final installation progress must not invent a cross-batch download total")
            if scenario == "bad-source" || scenario == "bad-patch" || scenario == "raw-corrupt" {
                XCTAssertTrue(updateEvents.contains { $0.message.contains("完整资源") && $0.bytesTotal == fullBytes && $0.bytesCompleted == fullBytes })
            }
            try await installer.finalizeCommittedUpdate(destination: game, game: .genshinImpact)
            if scenario == "reuse" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent(SophonInstaller.resumeDirectoryName).path),
                               "Successfully committed patch cache should be removed")
            }
        }
    }

    func testUpdatePatchStagesVerifiedResultAndFallsBackSafely() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let oldURL = dir.appendingPathComponent("old")
        let diffURL = dir.appendingPathComponent("diff")
        let output = dir.appendingPathComponent("staged")
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        var expected = old
        expected.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
        let patch = try XCTUnwrap(Data(base64Encoded: "SERJRkYxMyYAkACQAAIIAAIAAAAFAAAAhTwFBYo/L39BQkNERQ=="))
        try old.write(to: oldURL)
        try (Data([1, 2, 3]) + patch).write(to: diffURL)
        let installer = SophonInstaller()
        func entry(sourceHash: String, targetHash: String, length: UInt64) -> SophonPatchFile {
            SophonPatchFile(path: "game.bin", size: UInt64(expected.count), md5: targetHash,
                            objectID: "object", objectSize: UInt64(patch.count + 3), offset: 3, length: length,
                            originalPath: "game.bin", originalSize: UInt64(old.count), originalMD5: sourceHash)
        }
        let sourceHash = SophonMetadataClient.md5(old), targetHash = SophonMetadataClient.md5(expected)
        do {
            _ = try await installer.stagePatch(source: oldURL, diff: dir.appendingPathComponent("missing"), output: output,
                entry: entry(sourceHash: sourceHash, targetHash: targetHash, length: UInt64(patch.count)))
            XCTFail("An unavailable patch file is an I/O failure, not an incompatible patch")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .ENOENT)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let wrongSource = try await installer.stagePatch(source: oldURL, diff: diffURL, output: output,
            entry: entry(sourceHash: String(repeating: "0", count: 32), targetHash: targetHash, length: UInt64(patch.count)))
        XCTAssertFalse(wrongSource)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let wrongTarget = try await installer.stagePatch(source: oldURL, diff: diffURL, output: output,
            entry: entry(sourceHash: sourceHash, targetHash: String(repeating: "0", count: 32), length: UInt64(patch.count)))
        XCTAssertFalse(wrongTarget)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let truncated = try await installer.stagePatch(source: oldURL, diff: diffURL, output: output,
            entry: entry(sourceHash: sourceHash, targetHash: targetHash, length: UInt64(patch.count - 1)))
        XCTAssertFalse(truncated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let applied = try await installer.stagePatch(source: oldURL, diff: diffURL, output: output,
            entry: entry(sourceHash: sourceHash, targetHash: targetHash, length: UInt64(patch.count)))
        XCTAssertTrue(applied)
        XCTAssertEqual(try Data(contentsOf: output), expected)
        XCTAssertEqual(try Data(contentsOf: oldURL), old)
    }

    func testNewFileRawPatchAcceptsOnlyVerifiedBoundedContents() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("empty")
        let patch = dir.appendingPathComponent("patch")
        let output = dir.appendingPathComponent("result")
        let target = Data((0..<(1024 * 1024 + 17)).map { UInt8($0 % 251) })
        try Data().write(to: source)
        try (Data([1, 2, 3]) + target + Data([4, 5])).write(to: patch)
        let installer = SophonInstaller()
        func entry(size: UInt64, length: UInt64, hash: String, sourcePath: String? = nil) -> SophonPatchFile {
            SophonPatchFile(path: "new.bin", size: size, md5: hash, objectID: "object",
                            objectSize: UInt64(target.count + 5), offset: 3, length: length,
                            originalPath: sourcePath, originalSize: 0, originalMD5: nil)
        }
        let hash = SophonMetadataClient.md5(target), count = UInt64(target.count)
        let wrongHash = try await installer.stagePatch(source: source, diff: patch, output: output,
            entry: entry(size: count, length: count, hash: String(repeating: "0", count: 32)))
        XCTAssertFalse(wrongHash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let wrongLength = try await installer.stagePatch(source: source, diff: patch, output: output,
            entry: entry(size: count, length: count - 1, hash: hash))
        XCTAssertFalse(wrongLength)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let missingRange = try await installer.stagePatch(source: source, diff: patch, output: output,
            entry: entry(size: count, length: count, hash: hash), diffOffset: 6)
        XCTAssertFalse(missingRange)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let claimedSource = try await installer.stagePatch(source: source, diff: patch, output: output,
            entry: entry(size: count, length: count, hash: hash, sourcePath: "old.bin"))
        XCTAssertFalse(claimedSource)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let valid = try await installer.stagePatch(source: source, diff: patch, output: output,
            entry: entry(size: count, length: count, hash: hash))
        XCTAssertTrue(valid)
        XCTAssertEqual(try Data(contentsOf: output), target)
    }

    func testHDiffAppliesOnlyBoundedSliceToSeparateEmptyOutput() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let oldURL = dir.appendingPathComponent("old")
        let diffURL = dir.appendingPathComponent("diff")
        let outURL = dir.appendingPathComponent("out")
        let old = Data((0..<2048).map { UInt8($0 % 256) })
        var expected = old
        expected.replaceSubrange(700..<705, with: Array("ABCDE".utf8))
        // Generated independently by upstream hdiffz 5.1.3 with no compression.
        let patch = try XCTUnwrap(Data(base64Encoded: "SERJRkYxMyYAkACQAAIIAAIAAAAFAAAAhTwFBYo/L39BQkNERQ=="))
        try old.write(to: oldURL)
        try (Data([0x01, 0x02, 0x03]) + patch + Data([0x04])).write(to: diffURL)
        XCTAssertTrue(FileManager.default.createFile(atPath: outURL.path, contents: Data()))
        let oldFD = Darwin.open(oldURL.path, O_RDONLY)
        let diffFD = Darwin.open(diffURL.path, O_RDONLY)
        let outFD = Darwin.open(outURL.path, O_RDWR)
        defer { Darwin.close(oldFD); Darwin.close(diffFD); Darwin.close(outFD) }
        XCTAssertGreaterThanOrEqual(min(oldFD, diffFD, outFD), 0)

        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: outFD,
                                                   offset: 3, length: UInt64(patch.count - 1), oldSize: 2048, newSize: 2048))
        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: outFD,
                                                   offset: UInt64.max, length: 10, oldSize: 2048, newSize: 2048))
        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: oldFD,
                                                   offset: 3, length: UInt64(patch.count), oldSize: 2048, newSize: 2048))
        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: outFD,
                                                   offset: 3, length: UInt64(patch.count), oldSize: 2047, newSize: 2048))
        // Failed decoding is allowed to leave partial output; reset the owned fixture.
        XCTAssertEqual(ftruncate(outFD, 0), 0)
        try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: outFD,
                              offset: 3, length: UInt64(patch.count), oldSize: 2048, newSize: 2048)
        XCTAssertEqual(try Data(contentsOf: outURL), expected)
        XCTAssertEqual(try Data(contentsOf: oldURL), old)
        XCTAssertThrowsError(try SophonHDiff.apply(oldFD: oldFD, diffFD: diffFD, outputFD: outFD,
                                                   offset: 3, length: UInt64(patch.count), oldSize: 2048, newSize: 2048))
    }

    func testPersistencePreservesCorruptDataAndRestoresBackup() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)

        try await store.writeAppData(AppData())
        try await store.writeAppData(AppData(lastSelectedGame: GameType.genshinImpact.rawValue))
        let appDataURL = baseURL.appendingPathComponent("AppData.json")
        try Data("not json".utf8).write(to: appDataURL, options: [.atomic])

        let result = try await store.loadAppData()
        XCTAssertNil(result.data)
        guard case .restoreAvailable(let diagnosticPath) = result.state else {
            return XCTFail("Expected backup recovery state, got \(result.state)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: appDataURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: diagnosticPath))

        let restored = try await store.restoreAppDataFromBackup()
        XCTAssertEqual(restored.lastSelectedGame, nil)
        XCTAssertEqual(restored.schemaVersion, AppData.currentSchemaVersion)
    }

    func testPersistenceMigratesLegacySchemaWithoutDroppingPathRecord() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)

        let legacy = "{\"schemaVersion\":1,\"games\":[],\"lastSelectedGame\":\"legacy\"}"
        try Data(legacy.utf8).write(to: baseURL.appendingPathComponent("AppData.json"))

        let result = try await store.loadAppData()

        XCTAssertEqual(result.data?.schemaVersion, AppData.currentSchemaVersion)
        XCTAssertEqual(result.data?.lastSelectedGame, "legacy")
        guard case .migratedAndVerified = result.state else {
            return XCTFail("Expected verified migration, got \(result.state)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseURL.appendingPathComponent("AppData.json.bak").path))
    }

    func testSchema2MigratesToSchema4AndDropsLegacyWineSelection() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let store = PersistenceStore(baseURL: baseURL)
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        let schema2 = """
        {"schemaVersion":2,"games":[],"selectedWineVersion":"wine-devel-9.0","installedWineVersions":["wine-devel-9.0"]}
        """
        try Data(schema2.utf8).write(to: baseURL.appendingPathComponent("AppData.json"))

        let result = try await store.loadAppData()

        XCTAssertEqual(result.data?.schemaVersion, AppData.currentSchemaVersion)
        XCTAssertNil(result.data?.selectedWineVersion)
        XCTAssertTrue(result.data?.installedWineVersions.isEmpty == true)
        XCTAssertNil(result.data?.selectedWineSource)
        XCTAssertNil(result.data?.perGameSettings[GameType.genshinImpact.rawValue]?.wineVersionOverride)

        let reread = try await store.loadAppData()
        guard case .readable = reread.state else {
            return XCTFail("Canonical schema 4 data should not be migrated again: \(reread.state)")
        }
    }

    func testLaunchIntegrityChecksInstalledResourcesAndIgnoresStagedPredownload() async throws {
        let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        let game = base.appendingPathComponent("game")
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        let verifier = FileIntegrityVerifier(fileSystemRepository: GameFileSystemRepository(
            appSupportDirectory: base.appendingPathComponent("support")
        ))
        try Data("[General]\ngame_version=1.0.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: game.appendingPathComponent("config.ini"))
        func storePackage(_ name: String, _ resource: String, _ bytes: Data) throws {
            let entry = VersionChecker.PkgVersionEntry(remoteName: resource, fileSize: Int64(bytes.count),
                                                       md5: SophonMetadataClient.md5(bytes))
            try JSONEncoder().encode(entry).write(to: game.appendingPathComponent(name))
            try bytes.write(to: game.appendingPathComponent(resource))
        }
        try storePackage("pkg_version", "YuanShen.exe", Data("installed executable".utf8))
        let voice = Data("installed voice".utf8)
        try storePackage("Audio_Chinese_pkg_version", "voice.pck", voice)
        let staging = game.appendingPathComponent(SophonInstaller.resumeDirectoryName)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try Data("incomplete future asset".utf8).write(to: staging.appendingPathComponent("chunk.data"))

        func verify(_ samples: VerificationProgressSamples? = nil) async throws -> FileIntegrityVerifier.VerificationResult {
            try await verifier.verify(gameType: .genshinImpact, installPath: game.path, expectedVersion: "1.0.0") { fraction in
                if let fraction { await samples?.append(fraction) }
            }
        }
        let progress = VerificationProgressSamples()
        let passed = try await verify(progress)
        let samples = await progress.values
        XCTAssertEqual(samples.first, 0)
        XCTAssertEqual(samples.last, 1)
        XCTAssertEqual(samples, samples.sorted())
        XCTAssertTrue(passed.passed)
        XCTAssertEqual(passed.verifiedFiles, 2)
        let restored = try await verify()
        XCTAssertTrue(restored.passed)
        let audio = game.appendingPathComponent("voice.pck")
        try Data(repeating: 0xff, count: voice.count).write(to: audio)
        let changedProgress = VerificationProgressSamples()
        let changed = try await verify(changedProgress)
        let changes = await changedProgress.values
        XCTAssertFalse(changes.contains(1))
        XCTAssertEqual(changed.status, .failed)
        XCTAssertTrue(changed.corruptedFiles.contains("voice.pck"))
        try FileManager.default.removeItem(at: game.appendingPathComponent("YuanShen.exe"))
        let missing = try await verify()
        XCTAssertFalse(missing.passed)
    }

    func testParallelInstalledPackageVerificationReportsEveryInvalidFileAndRecovers() async throws {
        let fm = FileManager.default
        let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let game = base.appendingPathComponent("game")
        try fm.createDirectory(at: game, withIntermediateDirectories: false)
        let cache = base.appendingPathComponent("receipts")
        let names = ["YuanShen.exe"] + (0..<25).map { "asset-\($0)" }
        var contents: [String: Data] = [:]
        var manifest = Data()
        for (index, name) in names.enumerated() {
            let data = Data(repeating: UInt8(index), count: (index + 1) * 1024)
            contents[name] = data
            try data.write(to: game.appendingPathComponent(name))
            let entry = VersionChecker.PkgVersionEntry(remoteName: name, fileSize: Int64(data.count),
                                                       md5: SophonMetadataClient.md5(data))
            manifest.append(try JSONEncoder().encode(entry))
            manifest.append(0x0a)
        }
        try manifest.write(to: game.appendingPathComponent("pkg_version"))
        try Data("[General]\ngame_version=1.0.0\n".utf8).write(to: game.appendingPathComponent("config.ini"))
        func verify() async throws -> FileIntegrityVerifier.VerificationResult {
            try await InstalledPackageIntegrityVerifier.verify(gameType: .genshinImpact, root: game,
                                                               expectedVersion: "1.0.0", cacheDirectory: cache)
        }
        let first = try await verify()
        XCTAssertTrue(first.passed)

        let missing = ["asset-16", "asset-3"]
        let corrupt = ["asset-11", "asset-20"]
        let link = "asset-4"
        for name in missing + [link] { try fm.removeItem(at: game.appendingPathComponent(name)) }
        let sameSize = try XCTUnwrap(contents[corrupt[0]]).count
        try Data(repeating: 0xff, count: sameSize).write(to: game.appendingPathComponent(corrupt[0]), options: .atomic)
        try Data().write(to: game.appendingPathComponent(corrupt[1]))
        // The target has the right contents: a worker must still reject a symlink.
        let outside = base.appendingPathComponent("outside")
        try XCTUnwrap(contents[link]).write(to: outside)
        try fm.createSymbolicLink(at: game.appendingPathComponent(link), withDestinationURL: outside)
        let failed = try await verify()
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.verifiedFiles, names.count - 5)
        XCTAssertEqual(failed.missingFiles, missing.sorted())
        XCTAssertEqual(failed.corruptedFiles, corrupt.sorted())
        XCTAssertEqual(failed.errors.count, 1)
        XCTAssertTrue(failed.errors.first?.contains(link) == true)

        try fm.removeItem(at: game.appendingPathComponent(link))
        for name in missing + corrupt + [link] {
            try XCTUnwrap(contents[name]).write(to: game.appendingPathComponent(name))
        }
        let repaired = try await verify()
        XCTAssertTrue(repaired.passed)
        XCTAssertEqual(repaired.verifiedFiles, names.count)
    }

    func testInstalledIntegrityCacheReusesOnlyUnchangedFilesAndKeepsLegacyAPFSReceipts() async throws {
        let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        guard try integrityCacheFileSystem(at: base) == "apfs" else { throw XCTSkip("Requires an APFS fixture volume") }
        let fixture = try makeIntegrityCacheFixture(at: base)
        try await exerciseIntegrityCache(fixture, exFAT: false)
    }

    /// The caller supplies a mounted exFAT scratch volume. All files created by
    /// this test are contained in its own disposable directory.
    func testExFATIntegrityCacheReusesOnlyChangedFilesAndRejectsOtherVolumeIdentity() async throws {
        let base = try makeExFATIntegrityCacheDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try makeIntegrityCacheFixture(at: base)
        try await exerciseIntegrityCache(fixture, exFAT: true)
    }

    func testSeededReceiptLetsNextIntegrityCheckReuseMetadata() async throws {
        let base = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: base) }
        guard try integrityCacheFileSystem(at: base) == "apfs" else { throw XCTSkip("Requires an APFS fixture volume") }
        let fixture = try makeIntegrityCacheFixture(at: base)
        var proven: [String: InstalledPackageIntegrityVerifier.Stamp] = [:]
        for path in fixture.contents.keys {
            proven[path.lowercased()] = InstalledPackageIntegrityVerifier.fileStamp(
                at: fixture.game.appendingPathComponent(path).path)
        }
        let seeded = InstalledPackageIntegrityVerifier.seedReceipt(
            gameType: .genshinImpact, root: fixture.game, expectedVersion: "1.0.0",
            verified: proven, cacheDirectory: fixture.cache)
        XCTAssertTrue(seeded)
        let reused = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertTrue(reused.passed)
        XCTAssertEqual(reused.cachedFiles, 3)
        XCTAssertEqual(reused.hashedFiles, 0)
        XCTAssertEqual(reused.hashedBytes, 0)
        XCTAssertFalse(InstalledPackageIntegrityVerifier.seedReceipt(
            gameType: .genshinImpact, root: fixture.game, expectedVersion: "1.0.0",
            verified: ["asset-a.bin": proven["asset-a.bin"]!], cacheDirectory: fixture.cache),
            "An incomplete target set must not publish a completed receipt")
    }

    func testExFATIntegrityCacheRequiresSuccessfulInitialVerification() async throws {
        let base = try makeExFATIntegrityCacheDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try makeIntegrityCacheFixture(at: base)
        let original = try XCTUnwrap(fixture.contents["asset-a.bin"])
        let changed = fixture.game.appendingPathComponent("asset-a.bin")
        try Data(repeating: 0xff, count: original.count).write(to: changed)
        let failed = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.hashedFiles, 3)
        XCTAssertEqual(failed.cachedFiles, 0)

        try original.write(to: changed)
        let firstComplete = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertTrue(firstComplete.passed)
        XCTAssertEqual(firstComplete.hashedFiles, 3, "A failed initial scan cannot supply the completed baseline")
        XCTAssertEqual(firstComplete.cachedFiles, 0)
        let warm = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertEqual(warm.cachedFiles, 3)
        XCTAssertEqual(warm.hashedFiles, 0)

        let cancellationCache = fixture.cache.deletingLastPathComponent().appendingPathComponent("cancelled-receipts")
        let reading = expectation(description: "Initial verification is reading file contents")
        let gate = IntegrityReaderTestGate()
        let scan = Task {
            try await InstalledPackageIntegrityVerifier.verify(gameType: .genshinImpact, root: fixture.game,
                expectedVersion: "1.0.0", cacheDirectory: cancellationCache) { fraction in
                    if fraction == 0 {
                        // Let the next content-read sample pass the UI throttle.
                        try? await Task.sleep(for: .milliseconds(1_100))
                    } else if let fraction, fraction > 0, fraction < 1 {
                        reading.fulfill()
                        await gate.wait()
                    }
                }
        }
        await fulfillment(of: [reading], timeout: 5)
        scan.cancel()
        await gate.release()
        do {
            _ = try await scan.value
            XCTFail("The initial scan must honour cancellation")
        } catch is CancellationError {}
        let afterCancellation = try await InstalledPackageIntegrityVerifier.verify(gameType: .genshinImpact,
            root: fixture.game, expectedVersion: "1.0.0", cacheDirectory: cancellationCache)
        XCTAssertTrue(afterCancellation.passed)
        XCTAssertEqual(afterCancellation.hashedFiles, 3, "A cancelled initial scan cannot supply the completed baseline")
        XCTAssertEqual(afterCancellation.cachedFiles, 0)
    }

    private struct IntegrityCacheFixture: Sendable {
        let game: URL
        let cache: URL
        let contents: [String: Data]
    }

    private func makeIntegrityCacheFixture(at base: URL) throws -> IntegrityCacheFixture {
        let game = base.appendingPathComponent("game")
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        let contents = [
            "YuanShen.exe": Data(repeating: 0x31, count: 4_096),
            "asset-a.bin": Data(repeating: 0x52, count: 2 * 1024 * 1024),
            "asset-b.bin": Data(repeating: 0x73, count: 1024 * 1024)
        ]
        var manifest = Data()
        for name in contents.keys.sorted() {
            let bytes = try XCTUnwrap(contents[name])
            try bytes.write(to: game.appendingPathComponent(name))
            let entry = VersionChecker.PkgVersionEntry(remoteName: name, fileSize: Int64(bytes.count),
                                                       md5: SophonMetadataClient.md5(bytes))
            manifest.append(try JSONEncoder().encode(entry))
            manifest.append(0x0a)
        }
        try manifest.write(to: game.appendingPathComponent("pkg_version"))
        try Data("[General]\ngame_version=1.0.0\n".utf8).write(to: game.appendingPathComponent("config.ini"))
        return .init(game: game, cache: base.appendingPathComponent("receipts"), contents: contents)
    }

    private func makeExFATIntegrityCacheDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["MIPLAY_EXFAT_TEST_ROOT"] else {
            throw XCTSkip("Set TEST_RUNNER_MIPLAY_EXFAT_TEST_ROOT to a mounted exFAT scratch directory")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard try integrityCacheFileSystem(at: root) == "exfat" else {
            throw XCTSkip("The supplied scratch directory is not on exFAT")
        }
        let directory = root.appendingPathComponent("MiPlay-integrity-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func integrityCacheFileSystem(at root: URL) throws -> String {
        var volume = statfs()
        guard statfs(root.path, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return withUnsafeBytes(of: &volume.f_fstypename) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    private func verifyIntegrityCacheFixture(_ fixture: IntegrityCacheFixture, forceFullScan: Bool = false) async throws
        -> FileIntegrityVerifier.VerificationResult {
        try await InstalledPackageIntegrityVerifier.verify(gameType: .genshinImpact, root: fixture.game,
            expectedVersion: "1.0.0", cacheDirectory: fixture.cache, forceFullScan: forceFullScan)
    }

    private func exerciseIntegrityCache(_ fixture: IntegrityCacheFixture, exFAT: Bool) async throws {
        let first = try await verifyIntegrityCacheFixture(fixture)
        let expectedBytes = Int64(fixture.contents.values.reduce(0) { $0 + $1.count })
        XCTAssertTrue(first.passed)
        XCTAssertEqual(first.hashedFiles, 3)
        XCTAssertEqual(first.hashedBytes, expectedBytes)
        XCTAssertEqual(first.cachedFiles, 0)
        let second = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertTrue(second.passed)
        XCTAssertEqual(second.hashedFiles, 0)
        XCTAssertEqual(second.hashedBytes, 0)
        XCTAssertEqual(second.cachedFiles, 3)

        let receipt = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: fixture.cache,
            includingPropertiesForKeys: nil).first { $0.pathExtension == "plist" })
        if !exFAT {
            let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: receipt), format: nil) as? [String: Any])
            let identity = try XCTUnwrap(decoded["identity"] as? [String: Any])
            let files = try XCTUnwrap(decoded["files"] as? [String: [String: Any]])
            let oldIdentity = identity.filter { ["game", "root", "version", "manifests"].contains($0.key) }
            let oldStampKeys = Set(["device", "inode", "size", "modified", "modifiedNS", "changed", "changedNS"])
            let oldFiles = files.mapValues { $0.filter { oldStampKeys.contains($0.key) } }
            let legacy: [String: Any] = ["identity": oldIdentity, "files": oldFiles]
            try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0).write(to: receipt)
            let reusedLegacy = try await verifyIntegrityCacheFixture(fixture)
            XCTAssertTrue(reusedLegacy.passed)
            XCTAssertEqual(reusedLegacy.cachedFiles, 3, "An existing APFS receipt must remain reusable")
            XCTAssertEqual(reusedLegacy.hashedFiles, 0)
        }

        let changed = fixture.game.appendingPathComponent("asset-a.bin")
        let original = try XCTUnwrap(fixture.contents["asset-a.bin"])
        let file = try FileHandle(forWritingTo: changed)
        try file.write(contentsOf: Data(repeating: 0xff, count: original.count))
        try file.close()
        let changedTime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: changedTime], ofItemAtPath: changed.path)
        let corrupt = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertEqual(corrupt.status, .failed)
        XCTAssertEqual(corrupt.corruptedFiles, ["asset-a.bin"])
        XCTAssertEqual(corrupt.hashedFiles, 1)
        XCTAssertEqual(corrupt.hashedBytes, Int64(original.count))
        XCTAssertEqual(corrupt.cachedFiles, 2)

        try original.write(to: changed)
        try FileManager.default.setAttributes([.modificationDate: changedTime.addingTimeInterval(10)], ofItemAtPath: changed.path)
        let repaired = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertTrue(repaired.passed)
        XCTAssertEqual(repaired.hashedFiles, 1)
        XCTAssertEqual(repaired.cachedFiles, 2)
        let removed = fixture.game.appendingPathComponent("asset-b.bin")
        try FileManager.default.removeItem(at: removed)
        let missing = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertEqual(missing.missingFiles, ["asset-b.bin"])
        XCTAssertEqual(missing.hashedFiles, 0)
        XCTAssertEqual(missing.cachedFiles, 2)
        try XCTUnwrap(fixture.contents["asset-b.bin"]).write(to: removed)
        let restored = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertTrue(restored.passed)
        XCTAssertEqual(restored.hashedFiles, 1)
        XCTAssertEqual(restored.cachedFiles, 2)

        let forced = try await verifyIntegrityCacheFixture(fixture, forceFullScan: true)
        XCTAssertTrue(forced.passed)
        XCTAssertEqual(forced.hashedFiles, 3)
        XCTAssertEqual(forced.hashedBytes, expectedBytes)
        XCTAssertEqual(forced.cachedFiles, 0)
        var manifest = try Data(contentsOf: fixture.game.appendingPathComponent("pkg_version"))
        manifest.append(0x0a)
        try manifest.write(to: fixture.game.appendingPathComponent("pkg_version"))
        let updatedManifest = try await verifyIntegrityCacheFixture(fixture)
        XCTAssertTrue(updatedManifest.passed)
        XCTAssertEqual(updatedManifest.hashedFiles, 3)
        XCTAssertEqual(updatedManifest.cachedFiles, 0)

        if exFAT {
            var stored = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: receipt), format: nil) as? [String: Any])
            var remountedFiles = try XCTUnwrap(stored["files"] as? [String: [String: Any]])
            for name in remountedFiles.keys {
                var stamp = try XCTUnwrap(remountedFiles[name])
                stamp["device"] = -12_345
                stamp["inode"] = ((stamp["inode"] as? NSNumber)?.uint64Value ?? 0) + 1
                remountedFiles[name] = stamp
            }
            stored["files"] = remountedFiles
            try PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0).write(to: receipt)
            let remounted = try await verifyIntegrityCacheFixture(fixture)
            XCTAssertTrue(remounted.passed)
            XCTAssertEqual(remounted.hashedFiles, 0, "exFAT device and inode values are not persistent identities")
            XCTAssertEqual(remounted.cachedFiles, 3)

            stored = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: receipt), format: nil) as? [String: Any])
            var identity = try XCTUnwrap(stored["identity"] as? [String: Any])
            XCTAssertFalse((identity["volumeUUID"] as? String ?? "").isEmpty)
            identity["volumeUUID"] = "another-volume"
            stored["identity"] = identity
            try PropertyListSerialization.data(fromPropertyList: stored, format: .binary, options: 0).write(to: receipt)
            let changedVolume = try await verifyIntegrityCacheFixture(fixture)
            XCTAssertTrue(changedVolume.passed)
            XCTAssertEqual(changedVolume.hashedFiles, 3)
            XCTAssertEqual(changedVolume.cachedFiles, 0)
        }
    }

    func testIntegrityScansShareVolumeReadersAndCancelWhileWaiting() async throws {
        let firstRoot = try makeTemporaryDirectory()
        let secondRoot = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }
        let limit = IntegrityWorkers.workerLimit(at: firstRoot)
        XCTAssertGreaterThan(limit, 1)
        let full = expectation(description: "Independent file readers filled the volume budget")
        full.expectedFulfillmentCount = limit
        let gate = IntegrityReaderTestGate()
        let first = Task {
            try await IntegrityWorkers.forEach(Array(0..<limit), at: firstRoot) { item in
                full.fulfill()
                await gate.wait()
                return item
            } consume: { _, _ in }
        }
        await fulfillment(of: [full], timeout: 3)
        let started = expectation(description: "Another game's scan was submitted")
        let cancelled = expectation(description: "Cancelling a waiting scan does not require the first scan to finish")
        let second = Task {
            started.fulfill()
            defer { cancelled.fulfill() }
            do {
                try await IntegrityWorkers.forEach([0, 1], at: secondRoot) { _ in
                    XCTFail("Two game directories on one volume must share a reader budget")
                } consume: { _, _ in }
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        await fulfillment(of: [started], timeout: 3)
        try? await Task.sleep(for: .milliseconds(40))
        second.cancel()
        await fulfillment(of: [cancelled], timeout: 3)
        await gate.release()
        try await first.value
        let didCancel = await second.value
        XCTAssertTrue(didCancel)
        var results: [Int] = []
        try await IntegrityWorkers.forEach(Array(0..<limit * 2), at: secondRoot) { $0 } consume: { _, i in results.append(i) }
        XCTAssertEqual(results.sorted(), Array(0..<limit * 2))
    }

    func testLaunchIntegrityMeterBoundsFrequencyAndReservesCompletion() {
        var meter = IntegrityProgressMeter()
        let start = ContinuousClock.now
        XCTAssertEqual(meter.sample(0, at: start), 0)
        XCTAssertNil(meter.sample(0.45, at: start + .milliseconds(200)))
        XCTAssertEqual(meter.sample(0.46, at: start + .seconds(1)), 0.46)
        XCTAssertNil(meter.sample(0.46, at: start + .seconds(2)))
        XCTAssertEqual(meter.sample(1, at: start + .seconds(2)), 0.99)
    }

    func testIntegrityVerifierUsesManifestHash() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let fileURL = baseURL.appendingPathComponent("game.bin")
        try Data("hello".utf8).write(to: fileURL)
        let repository = GameFileSystemRepository()
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            files: ["game.bin": "2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824"]
        )
        let verifier = FileIntegrityVerifier(fileSystemRepository: repository, manifests: [.genshinImpact: manifest])

        let passed = try await verifier.verify(gameType: .genshinImpact, installPath: baseURL.path)
        XCTAssertEqual(passed.status, .passed)
        XCTAssertEqual(passed.verifiedFiles, 1)

        try Data("changed".utf8).write(to: fileURL, options: [.atomic])
        let failed = try await verifier.verify(gameType: .genshinImpact, installPath: baseURL.path)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.corruptedFiles, ["game.bin"])
    }

    func testIntegrityVerifierDistinguishesMissingAndUnsupportedManifest() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let repository = GameFileSystemRepository()
        let verifier = FileIntegrityVerifier(fileSystemRepository: repository)

        let unsupported = try await verifier.verify(gameType: .genshinImpact, installPath: baseURL.path)
        XCTAssertEqual(unsupported.status, .unsupported)
        XCTAssertFalse(unsupported.passed)

        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            files: ["missing.bin": String(repeating: "0", count: 64)]
        )
        let manifestVerifier = FileIntegrityVerifier(fileSystemRepository: repository, manifests: [.genshinImpact: manifest])
        let missing = try await manifestVerifier.verify(gameType: .genshinImpact, installPath: baseURL.path)
        XCTAssertEqual(missing.status, .failed)
        XCTAssertEqual(missing.missingFiles, ["missing.bin"])
    }

    func testIntegrityVerifierRejectsManifestForUnknownOrDifferentVersion() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let repository = GameFileSystemRepository()
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            version: "2.0.0",
            files: ["game.bin": String(repeating: "0", count: 64)]
        )
        let verifier = FileIntegrityVerifier(fileSystemRepository: repository, manifests: [.genshinImpact: manifest])

        let unknown = try await verifier.verify(gameType: .genshinImpact, installPath: baseURL.path)
        XCTAssertEqual(unknown.status, .unsupported)

        let different = try await verifier.verify(
            gameType: .genshinImpact,
            installPath: baseURL.path,
            expectedVersion: "1.0.0"
        )
        XCTAssertEqual(different.status, .unsupported)
    }

    func testVersionCheckerComparesLocalAndInjectedRemoteManifest() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let repository = GameFileSystemRepository()
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        let payload = Data("versioned game evidence".utf8)
        let dataURL = baseURL.appendingPathComponent("data/file.bin")
        try FileManager.default.createDirectory(at: dataURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: dataURL)
        let md5 = await repository.calculateMD5(of: payload)
        let sha256 = await repository.calculateSHA256(of: payload)
        try Data("{\"remoteName\":\"data/file.bin\",\"fileSize\":\(payload.count),\"md5\":\"\(md5)\"}\n".utf8)
            .write(to: baseURL.appendingPathComponent("pkg_version"))
        let logger = LogWriter(fileSystemRepository: repository)
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            version: "1.2.3",
            channel: "1",
            subChannel: "0",
            files: ["data/file.bin": sha256],
            fileSizes: ["data/file.bin": Int64(payload.count)]
        )
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: logger,
            latestVersions: [.genshinImpact: "1.3.0"],
            integrityManifests: [.genshinImpact: manifest]
        )

        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.outcome, .versionEvidenceConflict)
        XCTAssertNil(result.currentVersion)
        XCTAssertEqual(result.latestVersion, "1.3.0")
        XCTAssertFalse(result.updateAvailable)
    }

    func testVersionCheckerRetainsPkgEvidenceAndBlocksUnmappedVersionSuccess() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data(
            "[General]\ngame_version=1.2.3\nchannel=14\nsub_channel=0\ncps=bilibili\nsdk_version=\nwpf_version=must-not-be-read\n".utf8
        ).write(to: baseURL.appendingPathComponent("config.ini"))
        try Data(
            "{\"remoteName\":\"data/file.bin\",\"fileSize\":12,\"md5\":\"0123456789abcdef0123456789abcdef\"}\n"
                .utf8
        ).write(to: baseURL.appendingPathComponent("pkg_version"))

        let repository = GameFileSystemRepository()
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"]
        )
        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.outcome, .current)
        XCTAssertEqual(result.currentVersion, "1.2.3")
        XCTAssertFalse(result.updateAvailable)
        XCTAssertEqual(result.localEvidence.gameVersion, "1.2.3")
        XCTAssertEqual(result.localEvidence.channel, "14")
        XCTAssertEqual(result.localEvidence.subChannel, "0")
        XCTAssertEqual(result.localEvidence.cps, "bilibili")
        XCTAssertEqual(result.localEvidence.sdkVersion, "")
        XCTAssertEqual(result.localEvidence.pkgVersionEntries.count, 1)
        XCTAssertEqual(result.localEvidence.pkgVersionEntries.first?.remoteName, "data/file.bin")
        XCTAssertEqual(result.localEvidence.pkgVersionEntries.first?.fileSize, 12)
        XCTAssertEqual(result.localEvidence.pkgVersionMapping, .unmapped)
        XCTAssertTrue(result.conflictDetails.isEmpty)
    }

    func testVersionCheckSkipsFullPkgValidationWithoutManifest() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        // 条目指向不存在的文件：只要执行逐文件校验就必然产生校验错误
        try Data(
            "{\"remoteName\":\"data/missing.bin\",\"fileSize\":12,\"md5\":\"0123456789abcdef0123456789abcdef\"}\n".utf8
        ).write(to: baseURL.appendingPathComponent("pkg_version"))
        let repository = GameFileSystemRepository()
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"]
        )

        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.outcome, .current)
        XCTAssertEqual(result.localEvidence.pkgVersionEntries.count, 1)
        XCTAssertTrue(result.localEvidence.pkgVersionValidationErrors.isEmpty)
        XCTAssertEqual(result.localEvidence.fileVerificationPerformed, false)
    }

    func testVersionCheckPerformsFullPkgValidationOnExplicitRequest() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        // 条目指向不存在的文件：显式请求完整校验时必然产生校验错误
        try Data(
            "{\"remoteName\":\"data/missing.bin\",\"fileSize\":12,\"md5\":\"0123456789abcdef0123456789abcdef\"}\n".utf8
        ).write(to: baseURL.appendingPathComponent("pkg_version"))
        let repository = GameFileSystemRepository()
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"]
        )

        let result = try await checker.checkVersion(
            for: .genshinImpact,
            installPath: baseURL.path,
            fileVerification: true
        )

        XCTAssertEqual(result.outcome, .current)
        XCTAssertFalse(result.localEvidence.pkgVersionValidationErrors.isEmpty)
        XCTAssertEqual(result.localEvidence.fileVerificationPerformed, true)
    }

    func testFileVerificationReportsByteProgressAcrossLargeAndMissingFiles() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        let data = Data(repeating: 0x42, count: 4 * 1024 * 1024)
        try data.write(to: baseURL.appendingPathComponent("large.bin"))
        let repository = GameFileSystemRepository()
        let md5 = await repository.calculateMD5(of: data)
        let entries = """
        {"remoteName":"large.bin","fileSize":\(data.count),"md5":"\(md5)"}
        {"remoteName":"missing.bin","fileSize":1048576,"md5":"00000000000000000000000000000000"}
        """
        try Data(entries.utf8).write(to: baseURL.appendingPathComponent("pkg_version"))
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"]
        )
        let samples = VerificationProgressSamples()
        let result = try await checker.checkVersion(
            for: .genshinImpact, installPath: baseURL.path, fileVerification: true
        ) { progress in await samples.append(progress) }
        let values = await samples.values
        XCTAssertEqual(values.first, 0)
        XCTAssertEqual(values.last, 1)
        XCTAssertTrue(values.contains { $0 > 0 && $0 < 0.8 }, "Large files must report progress before completion")
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0.0 <= $0.1 })
        XCTAssertEqual(result.localEvidence.pkgVersionValidationErrors.count, 1)
    }

    func testFileVerificationRejectsMissingManifest() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        let repository = GameFileSystemRepository()
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"]
        )
        do {
            _ = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path, fileVerification: true)
            XCTFail("Missing file list must not be reported as a successful verification")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("pkg_version"))
        }
    }

    func testVersionCheckKeepsFullPkgValidationWhenManifestExists() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        try Data(
            "{\"remoteName\":\"data/missing.bin\",\"fileSize\":12,\"md5\":\"0123456789abcdef0123456789abcdef\"}\n".utf8
        ).write(to: baseURL.appendingPathComponent("pkg_version"))
        let repository = GameFileSystemRepository()
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            version: "1.2.3",
            channel: "1",
            files: ["data/missing.bin": String(repeating: "0", count: 64)]
        )
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"],
            integrityManifests: [.genshinImpact: manifest]
        )

        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.outcome, .versionEvidenceConflict)
        XCTAssertFalse(result.localEvidence.pkgVersionValidationErrors.isEmpty)
    }

    func testVersionCheckerReadsOfficialHoyoPlayBranchesResponse() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=6.9.0\nchannel=1\nsub_channel=1\ncps=mihoyo\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))

        let branches = Data("""
        {
          "retcode": 0,
          "message": "OK",
          "data": {
            "game_branches": [
              {
                "game": {"id": "1Z8W5NHUQb", "biz": "hk4e_cn"},
                "main": {"tag": "7.0.0"}
              },
              {
                "game": {"id": "x6znKlJ0xK", "biz": "nap_cn"},
                "main": {"tag": "3.2.0"}
              }
            ]
          }
        }
        """.utf8)
        let network = try makeMockNetwork(response: branches)
        let checker = VersionChecker(
            fileSystemRepository: GameFileSystemRepository(),
            networkProvider: network,
            logWriter: LogWriter(fileSystemRepository: GameFileSystemRepository()),
            remoteManifestURL: VersionChecker.defaultRemoteManifestURL
        )

        let result = try await checker.checkVersion(
            for: .genshinImpact,
            installPath: baseURL.path
        )

        XCTAssertEqual(result.outcome, .updateAvailable)
        XCTAssertEqual(result.currentVersion, "6.9.0")
        XCTAssertEqual(result.latestVersion, "7.0.0")
        XCTAssertTrue(result.updateAvailable)
        XCTAssertEqual(result.localEvidence.channel, "1")
    }

    func testVersionCheckerUsesGlobalBranchAndRejectsChangedClientRegion() async throws {
        let directory = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("\u{feff}[general]\nGame_Version=7.1.0\nchannel=1\nsub_channel=1\ngame_biz=hk4e_global\n".utf8)
            .write(to: directory.appendingPathComponent("config.ini"))
        let repository = GameFileSystemRepository(appSupportDirectory: directory, bookmarkResolver: BookmarkResolver(
            resolve: { _ in .init(url: directory, isStale: false) }, refresh: { _, _ in Data([1]) },
            startAccessing: { _ in true }, stopAccessing: { _ in }
        ))
        let globalResponse = Data("""
            {"retcode":0,"data":{"game_branches":[
              {"game":{"id":"1Z8W5NHUQb","biz":"hk4e_cn"},"main":{"tag":"9.0.0"}},
              {"game":{"id":"gopR6Cufr3","biz":"hk4e_global"},"main":{"branch":"main","tag":"7.2.0"}}
            ]}}
            """.utf8)
        MockURLProtocol.configure { request in
            if request.url == VersionChecker.defaultGlobalRemoteManifestURL {
                return .init(data: globalResponse, statusCode: 200)
            }
            return .init(data: Data(), statusCode: 404)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(session: URLSession(configuration: configuration)),
            logWriter: LogWriter(fileSystemRepository: repository),
            remoteManifestURL: VersionChecker.defaultRemoteManifestURL
        )
        let location = GameLocation(gameID: GameType.genshinImpact.rawValue, bookmarkData: Data([1]),
                                    lastKnownPath: directory.path, resolutionState: .resolvable)
        var game = Game(id: location.gameID, type: .genshinImpact, location: location, clientRegion: .global,
                        state: .installed, version: nil, lastLaunchDate: nil, solutionApplications: [])

        let global = try await checker.checkVersion(for: game)
        XCTAssertEqual(global.outcome, .updateAvailable)
        XCTAssertEqual(global.latestVersion, "7.2.0")
        XCTAssertEqual(global.detectedRegion, .global)
        XCTAssertEqual(global.checkedLocation?.bookmarkData, location.bookmarkData)

        game.clientRegion = .cn
        let mismatch = try await checker.checkVersion(for: game)
        XCTAssertEqual(mismatch.outcome, .versionEvidenceConflict)
        XCTAssertNil(mismatch.latestVersion)
    }

    func testCommittedVersionCheckUpdatesAndClearsBusinessUpdateState() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        let fileSystem = GameFileSystemRepository(appSupportDirectory: try makeTemporaryDirectory())
        let store = PersistenceStore(baseURL: baseURL)
        let gameID = GameType.genshinImpact.rawValue
        let game = Game(
            id: gameID,
            type: .genshinImpact,
            location: nil,
            state: .launchFailed,
            version: nil,
            lastLaunchDate: nil,
            solutionApplications: []
        )
        try await store.writeAppData(AppData(games: [game]))
        let registry = GameRegistry(
            persistenceStore: store,
            fileSystemRepository: fileSystem,
            stateMachine: GameStateMachine(),
            systemDetector: SystemEnvironmentDetector(),
            logWriter: LogWriter(fileSystemRepository: fileSystem)
        )
        await registry.initialize()

        let evidence = VersionChecker.LocalEvidence(
            gameVersion: "1.0.0",
            channel: "1",
            subChannel: "1",
            cps: "mihoyo",
            sdkVersion: nil
        )
        try await registry.commitVersionCheck(
            id: gameID,
            result: .init(
                outcome: .updateAvailable,
                currentVersion: "1.0.0",
                latestVersion: "2.0.0",
                updateAvailable: true,
                localEvidence: evidence
            )
        )
        let updatedGame = await registry.getGame(by: gameID)
        XCTAssertEqual(updatedGame?.state, .updateAvailable)

        try await registry.commitVersionCheck(
            id: gameID,
            result: .init(
                outcome: .current,
                currentVersion: "2.0.0",
                latestVersion: "2.0.0",
                updateAvailable: false,
                localEvidence: evidence
            )
        )
        let currentGame = await registry.getGame(by: gameID)
        XCTAssertEqual(currentGame?.state, .installed)
    }

    func testVersionCheckerPublishesCurrentOnlyForMappedAndLocallyVerifiedPkgEvidence() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=1\nsub_channel=0\ncps=test\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        let payload = Data("verified pkg evidence".utf8)
        let payloadURL = baseURL.appendingPathComponent("data/file.bin")
        try FileManager.default.createDirectory(at: payloadURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: payloadURL)

        let repository = GameFileSystemRepository()
        let md5 = await repository.calculateMD5(of: payload)
        let sha256 = await repository.calculateSHA256(of: payload)
        try Data("{\"remoteName\":\"data/file.bin\",\"fileSize\":\(payload.count),\"md5\":\"\(md5)\"}\n".utf8)
            .write(to: baseURL.appendingPathComponent("pkg_version"))
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            version: "1.2.3",
            channel: "1",
            subChannel: "0",
            files: ["data/file.bin": sha256],
            fileSizes: ["data/file.bin": Int64(payload.count)]
        )
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"],
            integrityManifests: [.genshinImpact: manifest]
        )

        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.outcome, .current)
        XCTAssertEqual(result.currentVersion, "1.2.3")
        XCTAssertEqual(result.latestVersion, "1.2.3")
        XCTAssertFalse(result.updateAvailable)
        XCTAssertEqual(result.localEvidence.pkgVersionMapping, .mapped)
        XCTAssertTrue(result.localEvidence.pkgVersionValidationErrors.isEmpty)
    }

    func testVersionCheckerTreatsMissingChannelAsConflictWhenManifestRequiresIt() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))
        let repository = GameFileSystemRepository()
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.3"],
            integrityManifests: [.genshinImpact: .init(
                gameID: GameType.genshinImpact.rawValue,
                version: "1.2.3",
                channel: "1",
                files: ["YuanShen.exe": String(repeating: "0", count: 64)]
            )]
        )

        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)

        XCTAssertEqual(result.outcome, .versionEvidenceConflict)
        XCTAssertNil(result.currentVersion)
        XCTAssertTrue(result.conflictDetails.contains(L10n.text("config.ini.channel 缺失，无法与 IntegrityManifest 渠道关联")))
    }

    func testVersionCheckerRejectsManifestAndChannelConflictWithoutPublishingVersion() async throws {
        let baseURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: baseURL) }
        try Data("[General]\ngame_version=1.2.3\nchannel=14\nsub_channel=0\ncps=test\n".utf8)
            .write(to: baseURL.appendingPathComponent("config.ini"))

        let repository = GameFileSystemRepository()
        let manifest = FileIntegrityVerifier.Manifest(
            gameID: GameType.genshinImpact.rawValue,
            version: "1.2.4",
            channel: "1",
            subChannel: "0",
            files: ["YuanShen.exe": String(repeating: "0", count: 64)]
        )
        let checker = VersionChecker(
            fileSystemRepository: repository,
            networkProvider: NetworkDownloadProvider(),
            logWriter: LogWriter(fileSystemRepository: repository),
            latestVersions: [.genshinImpact: "1.2.4"],
            integrityManifests: [.genshinImpact: manifest]
        )

        let result = try await checker.checkVersion(for: .genshinImpact, installPath: baseURL.path)
        XCTAssertEqual(result.outcome, .versionEvidenceConflict)
        XCTAssertNil(result.currentVersion)
        XCTAssertFalse(result.updateAvailable)
        XCTAssertTrue(result.conflictDetails.contains { $0.contains("game_version") })
        XCTAssertTrue(result.conflictDetails.contains { $0.contains("channel") })
    }

}

private actor VerificationProgressSamples {
    private(set) var values: [Double] = []
    func append(_ value: Double) { values.append(value) }
}

private actor IntegrityReaderTestGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        open = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
