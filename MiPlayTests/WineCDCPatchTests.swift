import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MiPlay

@MainActor final class WineCDCPatchTests: XCTestCase {
    private func withFixture(_ run: (URL, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("MiPlay-CDC-\(UUID().uuidString)")
        let base = root.appendingPathComponent("base")
        let out = root.appendingPathComponent("stage")
        let archive = root.appendingPathComponent("patch.zst")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: out, withIntermediateDirectories: false)
        try run(base, out, archive)
    }

    private func hash(_ data: Data) -> String { SHA256.hash(data: data).lowercaseHexString }

    // A single raw block in a standard Zstandard frame. Fixture generation
    // requires no compressor or Homebrew tools on the machine running tests.
    private func frame(_ content: Data) -> Data {
        precondition(content.count < 128 * 1024)
        let length = UInt32(content.count)
        let block = (length << 3) | 1
        var frame = Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0])
        frame.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: length >> (8 * $0)) })
        frame.append(contentsOf: (0..<3).map { UInt8(truncatingIfNeeded: block >> (8 * $0)) })
        frame.append(content)
        return frame
    }

    private func archive(entries: [[String: Any]], baseFiles: [[String: Any]] = [], payload: Data = Data()) throws -> Data {
        let manifest = try JSONSerialization.data(withJSONObject: [
            "entries": entries, "baseFiles": baseFiles, "payloadSize": payload.count,
        ])
        var content = WineCDCPatch.magic
        let length = UInt32(manifest.count)
        content.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: length >> (8 * $0)) })
        content.append(manifest)
        content.append(payload)
        return frame(content)
    }

    private func restore(_ bytes: Data, through patch: URL, base: URL, destination: URL, expected: String? = nil) throws {
        try bytes.write(to: patch)
        try WineCDCPatch.restore(archive: patch, expectedSize: Int64(bytes.count), expectedSHA256: expected ?? hash(bytes),
                                 base: base, destination: destination)
    }

    func testRestoresBaselineAndLiteralChunksWithPermissionsLinkAndMetadata() throws {
        try withFixture { base, destination, patch in
            let baseline = Data("prefix-hello-rest".utf8)
            let expected = Data("hello worldhello".utf8)
            try baseline.write(to: base.appendingPathComponent("from"))
            let bytes = try archive(entries: [
                ["path": "bin", "type": "directory", "mode": 0o755],
                ["path": "bin/wine", "type": "file", "mode": 0o755, "mtimeNS": 1_700_000_000_500_000_000,
                 "xattrs": ["com.miplay.test": Data("metadata".utf8).base64EncodedString()],
                 "size": expected.count, "sha256": hash(expected), "chunks": [[0, 7, 5], [-1, 0, 6], [0, 7, 5]]],
                ["path": "link", "type": "symlink", "mode": 0o777, "target": "bin/wine"],
            ], baseFiles: [["path": "from", "size": baseline.count, "sha256": hash(baseline)]], payload: Data(" world".utf8))
            try bytes.write(to: patch)
            try WineCDCPatch.verifyBaseline(archive: patch, expectedSize: Int64(bytes.count),
                                            expectedSHA256: hash(bytes), base: base,
                                            temporaryDirectory: destination.deletingLastPathComponent())
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            try restore(bytes, through: patch, base: base, destination: destination)

            let output = destination.appendingPathComponent("bin/wine")
            XCTAssertEqual(try Data(contentsOf: output), expected)
            let fm = FileManager.default
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: destination.appendingPathComponent("link").path), "bin/wine")
            var info = stat()
            XCTAssertEqual(lstat(output.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o755)
            XCTAssertEqual(info.st_mtimespec.tv_sec, 1_700_000_000)
            XCTAssertEqual(info.st_mtimespec.tv_nsec, 500_000_000)
            var metadata = Data(count: 8)
            let length = metadata.withUnsafeMutableBytes {
                Darwin.getxattr(output.path, "com.miplay.test", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            XCTAssertEqual(length, metadata.count)
            XCTAssertEqual(metadata, Data("metadata".utf8))
        }
    }

    func testOfficialWineForgeArchiveMaterializesSignedRuntime() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let archivePath = env["MIPLAY_TEST_WINE_CDC_ARCHIVE"],
              let basePath = env["MIPLAY_TEST_WINE_CDC_BASE"] else {
            throw XCTSkip("Set MIPLAY_TEST_WINE_CDC_ARCHIVE and MIPLAY_TEST_WINE_CDC_BASE to run the real differential restore")
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("MiPlay-CDC-Official-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let destination = root.appendingPathComponent("runtime")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let archive = URL(fileURLWithPath: archivePath)
        let base = URL(fileURLWithPath: basePath)
        let patch = try XCTUnwrap(WineRuntimeArchive.patch(for: .wine1122X86_64))
        XCTAssertEqual(patch.baseline, .stable)
        try await Task.detached {
            try WineCDCPatch.restore(archive: archive, expectedSize: patch.size, expectedSHA256: patch.sha256,
                                     base: base, destination: destination)
        }.value
        let bin = destination.appendingPathComponent("bin")
        let wine = bin.appendingPathComponent("wine")
        let tools = ProcessManager()
        _ = try await tools.launchAndWait(executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", "-R=anchor apple generic and certificate leaf[subject.OU] = \"58HZ49VDDX\"",
                        wine.path, bin.appendingPathComponent("wineserver").path], timeout: 30)
        let prefix = root.appendingPathComponent("unused-prefix")
        let version = try await tools.launchAndWait(executablePath: wine.path, arguments: ["--version"],
            environment: ["WINEPREFIX": prefix.path], timeout: 30)
        XCTAssertTrue(version.contains("wine-11.22 (WineForge 0.6.0.9)"))
        XCTAssertFalse(fm.fileExists(atPath: prefix.path))
    }

    func testRejectsIncorrectPinAndAppendedFramesBeforeWritingAnyEntries() throws {
        try withFixture { base, destination, patch in
            let bytes = try archive(entries: [["path": "bin", "type": "directory", "mode": 0o755]])
            XCTAssertThrowsError(try restore(bytes, through: patch, base: base, destination: destination,
                                             expected: String(repeating: "0", count: 64)))
            XCTAssertThrowsError(try restore(bytes + bytes, through: patch, base: base, destination: destination))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }

    func testRejectsTraversingEntriesAndLinksThatEscapeThroughAnotherSymlink() throws {
        try withFixture { base, destination, patch in
            let traversal = try archive(entries: [["path": "../bin", "type": "directory", "mode": 0o755]])
            XCTAssertThrowsError(try restore(traversal, through: patch, base: base, destination: destination))
            let links = try archive(entries: [
                ["path": "bin", "type": "directory", "mode": 0o755],
                ["path": "bin/up", "type": "symlink", "mode": 0o777, "target": ".."],
                ["path": "escape", "type": "symlink", "mode": 0o777, "target": "bin/up/../outside"],
            ])
            XCTAssertThrowsError(try restore(links, through: patch, base: base, destination: destination))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }

    func testRejectsModifiedBaselineEvenWhenAReferencedSliceStillMatches() throws {
        try withFixture { base, destination, patch in
            let expected = Data("hello".utf8)
            let original = Data("hello rest".utf8)
            try Data("hello past".utf8).write(to: base.appendingPathComponent("from"))
            let bytes = try archive(entries: [
                ["path": "out", "type": "file", "mode": 0o644, "size": expected.count,
                 "sha256": hash(expected), "chunks": [[0, 0, expected.count]]],
            ], baseFiles: [["path": "from", "size": original.count, "sha256": hash(original)]])
            try bytes.write(to: patch)
            XCTAssertThrowsError(try WineCDCPatch.verifyBaseline(archive: patch, expectedSize: Int64(bytes.count),
                expectedSHA256: hash(bytes), base: base, temporaryDirectory: destination.deletingLastPathComponent())) {
                guard case WineCDCPatch.Failure.baseMismatch("from") = $0 else {
                    return XCTFail("Unexpected baseline verification result: \($0)")
                }
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            XCTAssertThrowsError(try restore(bytes, through: patch, base: base, destination: destination)) {
                guard case WineCDCPatch.Failure.baseMismatch("from") = $0 else {
                    return XCTFail("Unexpected restoration result: \($0)")
                }
            }
        }
    }
}
