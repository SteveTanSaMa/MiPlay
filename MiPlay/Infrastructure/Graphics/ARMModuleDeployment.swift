import Foundation
import Darwin

/// Runs under the per-game lease after Wine stops. Each module set forms one
/// ABI unit. Publishing the originals first makes partial installs recoverable.
nonisolated struct ARMModuleDeployment: Sendable {
    private typealias Store = ExperimentalDXMTComponentStore
    private var tag = "metalsharp-16-arm64"
    private let journal: String
    private let stock: [String: Set<String>]

    static let cxDualSense = Self(tag: "cxpreview-1123-arm64", journal: ".miplay-cx-dualsense", stock: [
        "dinput8.dll": ["587c310f95ccd14c2cb3ea773da84e297397e89a6e7ac10379d8aa89b0ad960f"],
        "mmdevapi.dll": ["f19aaa9006c56df90b36e64186d0d2f2aba3a6620dcb1ae8e56d9dca646a1b2d"],
        "winebus.so": ["85ff1a15898169ef08a69f5010eef6157e5cc3c2d9d3a01352b5967ae15d325a"],
        "winebus.sys": ["09c617d42453d5fe8c38af7ea1058e5a65f7c4954ffa17df9cec4c79e25d0454"],
        "winecoreaudio.so": ["234a49e3185a98fdd0773775ddb20e0e487037b69422e7108c1fe652bfb31ed4"],
    ])
    static let browser = Self(journal: ".miplay-arm-browser", stock: [
        "kernelbase.dll": ["874f2e03b89eb916ee7c7de9228832050c00c85a145819dc4cd7a287d58b3648"]
    ])
    static let dualSense = Self(journal: ".miplay-arm-dualsense", stock: [
        "winebus.so": ["f033e878048f18dbcd14caeaa15370875168f9e0955e2da9e159db37a69873b1",
                       "c6149d7eee6cfaf027dcf5f002b2372a03e89489592f16aac69fc4914f247563"],
        "winecoreaudio.so": ["e6a65d8d1803c04b9bc0d56bbf492556dd918729274c8d6b233c63d50569ac6b",
                             "84df9876737db16966f4086b87427e1496d47cca5fde457cc197ce465c2934fe"],
        "winebus.sys": ["88f33abe1e33fb97beb4d04cf30cdbb4bfea09c4afc3a8b88c72289b12109926"],
        "mmdevapi.dll": ["63c9d503c65f6d6db00676f66b1d59c2da61a22d7324356d97a65fb0a66d9b41"],
        "dinput8.dll": ["709ead3039c5c463532ea9b0d66d29b9e47dd288ced51fc399cd1a829050a8eb"]
    ])
    private struct Owner: Decodable { let schema: Int; let tag: String; let runtimePath: String }

    private func targets(_ runtime: URL, _ prefix: URL) throws -> [String: URL] {
        let root = runtime.resolvingSymlinksInPath()
        try Store.requireRealDirectory(runtime)
        try Store.requireRealDirectory(prefix)
        let owner = try JSONDecoder().decode(Owner.self, from: Store.regularData(
            prefix.appendingPathComponent(".miplay-experimental-prefix.json"), maximumSize: 32768))
        guard owner.tag == tag, owner.schema == 1, owner.runtimePath == root.path,
              root.lastPathComponent == "runtime", prefix.lastPathComponent == "prefix",
              root.deletingLastPathComponent().path == prefix.resolvingSymlinksInPath().deletingLastPathComponent().path
        else { throw CocoaError(.fileReadCorruptFile) }
        var result: [String: URL] = [:]
        for name in stock.keys {
            let component = name.hasSuffix(".so") ? "aarch64-unix" : "aarch64-windows"
            let path = "lib/wine/" + component
            let directory = root.appendingPathComponent(path).resolvingSymlinksInPath()
            guard [path, "MetalSharp-Wine.app/Contents/" + path].contains(where: {
                root.appendingPathComponent($0).path == directory.path
            }) else { throw CocoaError(.fileReadCorruptFile) }
            result[name] = directory.appendingPathComponent(name)
        }
        return result
    }

    private func validatedDigest(_ url: URL, name: String) throws -> String {
        let data = try Store.regularData(url, maximumSize: 8 << 20)
        let digest = Store.digest(data)
        guard stock[name]?.contains(digest) == true else { throw CocoaError(.fileReadCorruptFile) }
        return digest
    }

    func stage(runtime: URL, prefix: URL, assets: URL) throws -> Int {
        let fm = FileManager.default
        let targets = try targets(runtime, prefix)
        let temporary = prefix.appendingPathComponent(journal + "." + UUID().uuidString)
        let originals = prefix.appendingPathComponent(journal)
        guard !Store.exists(originals) else { throw CocoaError(.fileWriteFileExists) }
        try Store.requireRealDirectory(assets)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let pending = temporary.appendingPathComponent("pending", isDirectory: true)
        try fm.createDirectory(at: pending, withIntermediateDirectories: false)
        for (name, url) in targets {
            let expected = try validatedDigest(url, name: name)
            let saved = temporary.appendingPathComponent(name)
            try fm.copyItem(at: url, to: saved)
            guard try validatedDigest(saved, name: name) == expected else { throw CocoaError(.fileReadCorruptFile) }
            let key = tag == "cxpreview-1123-arm64" ? "cxpreview/" + name : name
            try ARMModuleManifest.copyVerified(assets.appendingPathComponent(name), as: key,
                                               to: pending.appendingPathComponent(name))
        }
        try fm.moveItem(at: temporary, to: originals)
        do {
            for (name, url) in targets {
                let file = originals.appendingPathComponent("pending").appendingPathComponent(name)
                guard rename(file.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            }
        } catch {
            try recover(runtime: runtime, prefix: prefix)
            throw error
        }
        return targets.count
    }

    func recover(runtime: URL, prefix: URL) throws {
        let originals = prefix.appendingPathComponent(journal)
        guard Store.exists(originals) else { return }
        try Store.requireRealDirectory(originals)
        let targets = try targets(runtime, prefix)
        // Check the whole group before restoring its first member. Older
        // journals contain the same originals but no pending directory.
        var expected: [String: String] = [:]
        for name in targets.keys {
            expected[name] = try validatedDigest(originals.appendingPathComponent(name), name: name)
        }
        for (name, url) in targets {
            let file = originals.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try FileManager.default.copyItem(at: originals.appendingPathComponent(name), to: file)
            guard try validatedDigest(file, name: name) == expected[name] else { throw CocoaError(.fileReadCorruptFile) }
            guard rename(file.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        let retired = prefix.appendingPathComponent(journal + ".retired-" + UUID().uuidString)
        try FileManager.default.moveItem(at: originals, to: retired)
        try? FileManager.default.removeItem(at: retired)
    }
}
