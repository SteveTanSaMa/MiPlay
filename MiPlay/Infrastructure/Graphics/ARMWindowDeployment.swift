import Foundation
import Darwin

/// Only private ARM generations can host the AppKit adapter. The original
/// driver is both its re-export dependency and the crash-recovery record.
nonisolated enum ARMWindowDeployment {
    private typealias Store = ExperimentalDXMTComponentStore
    private struct Marker: Decodable { let schema: Int; let tag: String; let runtimePath: String }
    private static let backup = "miplay-original.so"
    private static let drivers = [
        "cxpreview-1123-arm64": Set(["e4cf8a8f74b0b5261ef909dbd99ad631c0e62558530ab7b8badcfc7e4fdf8c5b"]),
        "wine-11-22-alpha1": Set(["eec72148b1e783494712774d9a3692b3ca9c4751b5392ad1bd47f7e8d67abdb9"]),
        "metalsharp-16-arm64": Set(["9a2b0a0391ee0a476ce511ab043e9443d86b1eb4a8650436b34048f57212d45c",
                                   "b224d105a38e886c968eb6b6f98f5d9c6e44df4bf319ece2f7d42f6e1e20439b"])
    ]

    private static func validate(_ file: URL, runtime: URL, prefix: URL) throws -> String {
        let root = runtime.resolvingSymlinksInPath()
        try Store.requireRealDirectory(runtime)
        try Store.requireRealDirectory(prefix)
        let owner = try JSONDecoder().decode(Marker.self, from: Store.regularData(
            prefix.appendingPathComponent(".miplay-experimental-prefix.json"), maximumSize: 32768))
        let directory = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let paths = ["lib/wine/aarch64-unix", "MetalSharp-Wine.app/Contents/lib/wine/aarch64-unix"]
        guard root.lastPathComponent == "runtime", prefix.lastPathComponent == "prefix",
              root.deletingLastPathComponent().path == prefix.resolvingSymlinksInPath().deletingLastPathComponent().path,
              owner.schema == 1, owner.runtimePath == root.path,
              paths.contains(where: { root.appendingPathComponent($0).path == directory.path }),
              let hashes = drivers[owner.tag] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let digest = Store.digest(try Store.regularData(file, maximumSize: 2 << 20))
        guard hashes.contains(digest) else { throw CocoaError(.fileReadCorruptFile) }
        return digest
    }

    static func recover(runtime: URL, prefix: URL) throws {
        let directory = runtime.appendingPathComponent("lib/wine/aarch64-unix")
        let original = directory.appendingPathComponent(backup)
        guard Store.exists(original) else { return }
        _ = try validate(original, runtime: runtime, prefix: prefix)
        let driver = directory.appendingPathComponent("winemac.so")
        guard rename(original.path, driver.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func stage(runtime: URL, prefix: URL, adapter: URL) throws {
        let directory = runtime.appendingPathComponent("lib/wine/aarch64-unix")
        let original = directory.appendingPathComponent(backup)
        let driver = directory.appendingPathComponent("winemac.so")
        guard !Store.exists(original) else { throw CocoaError(.fileWriteFileExists) }
        let expected = try validate(driver, runtime: runtime, prefix: prefix)
        let fm = FileManager.default
        let temporary = prefix.appendingPathComponent(".window-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        try ARMModuleManifest.copyVerified(adapter, as: "winemac.so", to: temporary)
        // Publish a complete backup before replacing the driver. Copy rather
        // than hard-link so rename also recovers an interrupted first step.
        let saved = prefix.appendingPathComponent(".original-" + UUID().uuidString)
        defer { try? fm.removeItem(at: saved) }
        try fm.copyItem(at: driver, to: saved)
        guard Store.digest(try Store.regularData(saved, maximumSize: 2 << 20)) == expected else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try fm.moveItem(at: saved, to: original)
        guard rename(temporary.path, driver.path) == 0 else {
            try recover(runtime: runtime, prefix: prefix)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
