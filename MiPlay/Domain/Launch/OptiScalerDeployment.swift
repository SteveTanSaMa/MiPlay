import CryptoKit
import Darwin
import Foundation

/// Caller owns the installation write lease and has confirmed Wine is stopped.
/// The directory is a fixed-name transaction. Never trust paths from game data.
nonisolated enum OptiScalerDeployment {
    static let folder = "ZZZ-MetalFX-308613e"
    static let journal = ".miplay-optiscaler-winmm-308613e"
    static let coreJournal = ".miplay-apple-ngx-1"
    static let oldJournal = ".miplay-optiscaler-308613e"
    static let legacy = "2e522873d2dec412c29f73096f1c1dc6bd8016dc40fd76fbeddd2eb7e226d3cb"
    static let oldPayload = [
        ("OptiScaler.ini", "7935c523d85752e0d7d9a20db57a35eed83820816b08668b6a1a97c24502f1ef"),
        ("dxgi.dll", "dfdd7d02bf0e0bd012468a684c914cfe8c27f46648332745fab0680cb1847ddf")
    ]
    static let payload = [
        ("OptiScaler.ini", "51e370f0a2fc6274cde3d763bb81b8ab3119f6ecf403bdeef2e6338ade5ca387"),
        ("winmm.dll", oldPayload[1].1)
    ]
    static let cores = ["nvngx.dll", "_nvngx.dll"]

    static func enabled(_ type: GameType, _ settings: GraphicsLaunchSettings?) -> Bool {
        guard let settings else { return false }
        return type == .zenlessZoneZero && settings.runtimeVariant.usesCXPreview
            && settings.backend == .gptk && settings.useDirectX12
    }

    /// A failed 308613e run leaves its diagnostic log after rollback. Keep the
    /// native GPTK path until that log is archived or the proxy is upgraded.
    static func failedPluginLoad(_ root: URL) -> Bool {
        let log = root.appendingPathComponent("OptiScaler.log")
        guard let stamp = try? GameLaunchDLLReplacement.stamp(at: log), stamp.size > 0,
              let file = try? FileHandle(forReadingFrom: log) else { return false }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 2 << 20) else { return false }
        // Wine may append localized non-UTF8 error text.
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("(308613e) loaded") else { return false }
        let failures = text.split(separator: "\n").filter { $0.contains("Failed to load plugin") }
        return failures.contains { $0.contains("sl.dlss.dll") }
            && failures.contains { $0.contains("sl.dlss_g.dll") }
    }

    static func pending(_ root: URL) -> Bool {
        var s = stat()
        return [journal, oldJournal, coreJournal].contains {
            lstat(root.appendingPathComponent($0).path, &s) == 0 || errno != ENOENT
        }
    }

    private static func checked(_ url: URL, _ digest: String) throws -> Data {
        guard let stamp = try GameLaunchDLLReplacement.stamp(at: url), stamp.size <= 32 << 20 else {
            throw POSIXError(.EINVAL)
        }
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest,
              try GameLaunchDLLReplacement.stamp(at: url) == stamp else { throw POSIXError(.ESTALE) }
        return data
    }

    private static func move(_ from: URL, _ to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func stage(_ root: URL, assets: URL) throws {
        let dir = root.appendingPathComponent(journal)
        guard !pending(root), try GameLaunchDLLReplacement.stamp(at: root.appendingPathComponent("dxgi.dll")) == nil else {
            throw POSIXError(.EEXIST)
        }
        // Keep GPTK's DXGI entry point. Unity imports WINMM before creating its D3D12 device.
        let files = try zip(payload, oldPayload).map { target, source in
            let (name, hash) = target
            guard try GameLaunchDLLReplacement.stamp(at: root.appendingPathComponent(name)) == nil else {
                throw POSIXError(.EEXIST)
            }
            var bytes = try checked(assets.appendingPathComponent(source.0), source.1)
            if name == "OptiScaler.ini" {
                bytes = Data(String(decoding: bytes, as: UTF8.self)
                    .replacingOccurrences(of: "LogAsync=true", with: "LogAsync=false").utf8)
                guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == hash else {
                    throw POSIXError(.EINVAL)
                }
            }
            return (name, bytes)
        }
        try publish(root, dir: dir, files: files)
    }

    /// No proxy DLL is owned by this transaction, even during crash recovery.
    static func isolateLegacyCores(_ root: URL) throws {
        guard !pending(root) else { throw POSIXError(.EEXIST) }
        try publish(root, dir: root.appendingPathComponent(coreJournal), files: [])
    }

    private static func publish(_ root: URL, dir: URL, files: [(String, Data)]) throws {
        let originals = try cores.filter { name in
            let url = root.appendingPathComponent(name)
            guard try GameLaunchDLLReplacement.stamp(at: url) != nil else { return false }
            _ = try checked(url, legacy)
            return true
        }
        guard !files.isEmpty || !originals.isEmpty else { return }
        guard mkdir(dir.path, 0o700) == 0 else { throw POSIXError(.EEXIST) }
        do {
            for name in originals {
                try move(root.appendingPathComponent(name), dir.appendingPathComponent(name))
            }
            for (name, data) in files {
                let temp = dir.appendingPathComponent(name)
                try data.write(to: temp, options: .withoutOverwriting)
                try move(temp, root.appendingPathComponent(name))
            }
        } catch {
            try recover(root)
            throw error
        }
    }

    static func recover(_ root: URL) throws {
        try recover(root, journal: coreJournal, payload: [])
        try recover(root, journal: oldJournal, payload: oldPayload)
        try recover(root, journal: journal, payload: payload)
    }

    private static func recover(_ root: URL, journal: String, payload: [(String, String)]) throws {
        let dir = root.appendingPathComponent(journal)
        var s = stat()
        if lstat(dir.path, &s) != 0 && errno == ENOENT { return }
        guard lstat(dir.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.EINVAL) }
        var conflict = false
        for (name, hash) in payload.reversed() {
            let file = root.appendingPathComponent(name)
            if try GameLaunchDLLReplacement.stamp(at: file) != nil {
                // Preserve edited files, even if OptiScaler itself saved the INI.
                if (try? checked(file, hash)) != nil {
                    try FileManager.default.removeItem(at: file)
                } else { conflict = true }
            }
            let temp = dir.appendingPathComponent(name)
            if try GameLaunchDLLReplacement.stamp(at: temp) != nil {
                try FileManager.default.removeItem(at: temp)
            }
        }
        for name in cores {
            let backup = dir.appendingPathComponent(name)
            if try GameLaunchDLLReplacement.stamp(at: backup) != nil {
                _ = try checked(backup, legacy)
                try move(backup, root.appendingPathComponent(name))
            }
        }
        guard !conflict, rmdir(dir.path) == 0 else { throw POSIXError(.EEXIST) }
    }
}
