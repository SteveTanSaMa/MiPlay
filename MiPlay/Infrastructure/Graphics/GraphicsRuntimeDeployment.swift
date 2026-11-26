import CryptoKit
import Darwin
import Foundation

/// Installs one renderer while the caller owns this game's prefix/runtime lease.
/// Every overwritten file has a durable original; recovery is idempotent and
/// must run only after the previous Wine session has stopped.
nonisolated enum GraphicsRuntimeDeployment {
    struct Result: Sendable {
        let stagedFileCount: Int
        let vendorExtensionsReady: Bool
        let wineAudioDriverApplied: Bool
        let wineWindowDriverApplied: Bool
        let wineWindowLoaderApplied: Bool
        let wineExitModuleApplied: Bool
        let wineExitCleanupBuiltIn: Bool
        let wineInputModuleApplied: Bool
        let winePasswordFallbackApplied: Bool
        let nativeDualSenseApplied: Bool
        let dualSenseDeviceLookupApplied: Bool
    }

    enum Failure: Error, LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): return L10n.text("图形组件部署失败：%@", String(describing: reason)) }
        }
    }

    private enum Area: String, Codable { case windows, unix, prefix }
    private struct Entry: Codable {
        let area: Area
        let name: String
        let hadOriginal: Bool
    }
    private struct Journal: Codable {
        let schema: Int
        let runtime: String
        let prefix: String
        let entries: [Entry]
    }
    private struct Operation {
        let area: Area
        let name: String
        let source: URL?
        let link: Bool
    }
    private static let journalName = ".miplay-graphics-deployment"
    private static let moduleNames: Set<String> = [
        "d3d10", "d3d10core", "d3d11", "d3d12", "d3d12core", "dxgi",
        "winemetal", "nvapi64", "nvngx", "nvngx-on-metalfx", "atidxx64"
    ]
    typealias WinePatch = WineCompatibilityCatalog.Role

    static func stage(component: GraphicsComponentStore.Component, runtimeRootURL: URL,
                      prefixURL: URL, enableVendorExtensions: Bool,
                      wineRuntimeTag: String = WineRuntimeVariant.stable.runtimeTag,
                      wineArtifacts: [WinePatch: URL] = [:],
                      enableWineInputCompatibility: Bool = false,
                      enableNativeDualSense: Bool = true,
                      enableDualSenseDeviceLookup: Bool = false,
                      acquireNativeDualSenseBridge: () -> Bool = { false }) throws -> Result {
        try recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        let fm = FileManager.default
        let windows = runtimeRootURL.appendingPathComponent("lib/wine/x86_64-windows")
        let unix = runtimeRootURL.appendingPathComponent("lib/wine/x86_64-unix")
        var operations: [Operation] = []
        func put(_ area: Area, _ name: String, _ source: URL?, link: Bool = false) {
            operations.append(Operation(area: area, name: name, source: source, link: link))
        }
        func pristine(_ directory: URL, _ name: String) -> URL? {
            let backup = directory.appendingPathComponent(name + ".bak")
            return fm.fileExists(atPath: backup.path) ? backup : nil
        }
        var vendorReady = false
        switch component.backend {
        case .dxmt:
            for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll"] {
                // Wine's prefix retains its builtin stub; the runtime owns the
                // selected frontend. Desired files are snapshotted before writes.
                let original = pristine(windows, name) ?? windows.appendingPathComponent(name)
                put(.prefix, name, original)
                put(.windows, name, component.directoryURL.appendingPathComponent(name))
            }
            let bridge = component.directoryURL.appendingPathComponent("winemetal.dll")
            put(.windows, "winemetal.dll", bridge)
            put(.prefix, "winemetal.dll", bridge)
            put(.unix, "winemetal.so", component.directoryURL.appendingPathComponent("winemetal.so"))
            if enableVendorExtensions {
                for name in ["nvapi64.dll", "nvngx.dll"] {
                    let source = component.directoryURL.appendingPathComponent(name)
                    guard fm.fileExists(atPath: source.path) else { throw Failure.invalid(L10n.text("DXMT 缺少 %@", name)) }
                    put(.windows, name, source)
                    put(.prefix, name, source)
                }
                vendorReady = true
            } else {
                // Older MiPlay versions left opt-in NV modules installed. When
                // a pristine backup exists, restore it for this disabled session.
                for name in ["nvapi64.dll", "nvngx.dll"] {
                    if let original = pristine(windows, name) {
                        put(.windows, name, original)
                        put(.prefix, name, original)
                    }
                }
            }
        case .gptk:
            let pe = component.directoryURL.appendingPathComponent("wine/x86_64-windows")
            let bridge = component.directoryURL.appendingPathComponent("external/libd3dshared.dylib")
            let names = try fm.contentsOfDirectory(atPath: pe.path).filter { $0.hasSuffix(".dll") }.sorted()
            for name in names where !name.hasPrefix("nvapi") && !name.hasPrefix("nvngx") {
                guard moduleNames.contains(String(name.dropLast(4))) else { throw Failure.invalid(L10n.text("不支持的 GPTK 模块 %@", name)) }
                put(.windows, name, pe.appendingPathComponent(name))
                let builtin = pristine(windows, name) ?? windows.appendingPathComponent(name)
                put(.prefix, name, fm.fileExists(atPath: builtin.path) ? builtin : pe.appendingPathComponent(name))
                put(.unix, String(name.dropLast(4)) + ".so", bridge, link: true)
            }
            // Do not leave DXMT's bridge or D3D10 frontend in a GPTK session.
            for name in ["d3d10core.dll", "winemetal.dll"] {
                let source = pristine(windows, name)
                put(.windows, name, source)
                put(.prefix, name, source)
            }
            put(.unix, "winemetal.so", pristine(unix, "winemetal.so"))
            let ngxName = fm.fileExists(atPath: pe.appendingPathComponent("nvngx-on-metalfx.dll").path)
                ? "nvngx-on-metalfx.dll" : "nvngx.dll"
            for name in ["nvapi64.dll", "nvngx.dll"] {
                let source = enableVendorExtensions ? pe.appendingPathComponent(name == "nvngx.dll" ? ngxName : name) : nil
                if let source, !fm.fileExists(atPath: source.path) { throw Failure.invalid(L10n.text("GPTK 缺少 %@", source.lastPathComponent)) }
                put(.windows, name, source)
                put(.prefix, name, source)
                put(.unix, String(name.dropLast(4)) + ".so", enableVendorExtensions ? bridge : nil, link: true)
            }
            vendorReady = enableVendorExtensions
        }
        let profile = WineCompatibilityCatalog.profile(for: wineRuntimeTag)
        var stockChecks: [String: Bool] = [:]
        func matchesStock(for role: WinePatch) -> Bool {
            guard let profile else { return false }
            return profile.requiredStock(for: role).allSatisfy { path in
                if let matches = stockChecks[path] { return matches }
                let original = runtimeRootURL.appendingPathComponent(path)
                let matches = profile.stock[path].map { matchesSHA256(original, expected: $0) } ?? false
                stockChecks[path] = matches
                return matches
            }
        }
        func compatibleArtifact(_ role: WinePatch) -> URL? {
            guard let artifact = wineArtifacts[role], profile?.artifacts[role.rawValue] != nil else { return nil }
            var info = stat()
            guard lstat(artifact.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, matchesStock(for: role) else {
                return nil
            }
            return artifact
        }
        func putWinePatch(_ role: WinePatch, _ artifact: URL) {
            let (unix, name) = role.target
            put(unix ? .unix : .windows, name, artifact)
        }
        func stageWinePatch(_ role: WinePatch) -> Bool {
            guard let artifact = compatibleArtifact(role) else { return false }
            putWinePatch(role, artifact)
            return true
        }

        // WineBus, CoreAudio and MMDevice must all match before reserving the
        // physical Bluetooth writer. The audio-only variant is the fallback.
        let haptics = enableNativeDualSense ? WinePatch.haptics.compactMap { role in
            compatibleArtifact(role).map { (role, $0) }
        } : []
        let nativeDualSenseApplied = haptics.count == WinePatch.haptics.count && acquireNativeDualSenseBridge()
        if nativeDualSenseApplied {
            for (role, artifact) in haptics { putWinePatch(role, artifact) }
        }
        let wineAudioDriverApplied = nativeDualSenseApplied || stageWinePatch(.audio)
        let wantsLookup = nativeDualSenseApplied && enableDualSenseDeviceLookup
        let wineInputModuleApplied = (wantsLookup || enableWineInputCompatibility) && stageWinePatch(.input)
        let wineWindowDriverApplied = stageWinePatch(.windowDriver)
        let wineWindowLoaderApplied = stageWinePatch(.windowLoader)
        let wineExitCleanupBuiltIn = profile?.exitCleanupBuiltIn == true && matchesStock(for: .exit)
        let wineExitModuleApplied = profile?.exitCleanupBuiltIn == false && stageWinePatch(.exit)
        let winePasswordFallbackApplied = stageWinePatch(.passwordFallback)

        try install(operations, runtime: runtimeRootURL, prefix: prefixURL)
        return Result(stagedFileCount: operations.count, vendorExtensionsReady: vendorReady,
                      wineAudioDriverApplied: wineAudioDriverApplied,
                      wineWindowDriverApplied: wineWindowDriverApplied,
                      wineWindowLoaderApplied: wineWindowLoaderApplied,
                      wineExitModuleApplied: wineExitModuleApplied,
                      wineExitCleanupBuiltIn: wineExitCleanupBuiltIn,
                      wineInputModuleApplied: wineInputModuleApplied,
                      winePasswordFallbackApplied: winePasswordFallbackApplied,
                      nativeDualSenseApplied: nativeDualSenseApplied,
                      dualSenseDeviceLookupApplied: wantsLookup && wineInputModuleApplied)
    }

    private static func matchesSHA256(_ file: URL, expected: String) -> Bool {
        guard let reader = try? StreamingFileHasher<SHA256>(path: file.path) else { return false }
        defer { reader.close() }
        return (try? reader.hash().digest) == expected
    }

    /// Presence, including a broken symlink, requires the normal recovery
    /// path. A startup readiness check must never consume or ignore it.
    static func hasPendingRecovery(prefixURL: URL) -> Bool {
        exists(prefixURL.appendingPathComponent(journalName))
    }

    static func recoverPending(runtimeRootURL: URL, prefixURL: URL) throws {
        if ExperimentalDXMTDeployment.hasPendingRecovery(prefixURL: prefixURL) {
            guard !hasPendingRecovery(prefixURL: prefixURL) else {
                throw Failure.invalid(L10n.text("图形部署恢复记录与当前 Wine 不一致"))
            }
            try ExperimentalDXMTDeployment.recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        } else {
            try recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        }
    }

    static func recover(runtimeRootURL: URL, prefixURL: URL) throws {
        let fm = FileManager.default
        let directory = prefixURL.appendingPathComponent(journalName)
        guard exists(directory) else { return }
        try requireContained(directory, in: prefixURL)
        let metadata = directory.appendingPathComponent("journal.json")
        try requireContained(metadata, in: directory)
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: metadata))
        guard journal.schema == 1, journal.runtime == canonical(runtimeRootURL),
              journal.prefix == canonical(prefixURL) else { throw Failure.invalid(L10n.text("图形部署恢复记录与当前 Wine 不一致")) }
        for entry in journal.entries {
            let destination = try destination(entry.area, entry.name, runtime: runtimeRootURL, prefix: prefixURL)
            let original = directory.appendingPathComponent("original/\(entry.area.rawValue)/\(entry.name)")
            if entry.hadOriginal {
                // Original symlinks are intentionally preserved, never followed
                // by replacement or deletion of the live destination.
                guard exists(original) else { throw Failure.invalid(L10n.text("图形部署备份缺失：%@", entry.name)) }
                try requireContained(original.deletingLastPathComponent(), in: directory)
                try replace(destination, from: original)
            } else if exists(destination) { try fm.removeItem(at: destination) }
        }
        // Retire the recovery fact atomically before deleting any backup. A
        // crash during recursive cleanup must not leave an active journal
        // whose originals have already been partly removed.
        let retired = prefixURL.appendingPathComponent(journalName + ".retired-" + UUID().uuidString)
        try fm.moveItem(at: directory, to: retired)
        try? fm.removeItem(at: retired)
    }

    private static func install(_ operations: [Operation], runtime: URL, prefix: URL) throws {
        let fm = FileManager.default
        let published = prefix.appendingPathComponent(journalName)
        let temporary = prefix.appendingPathComponent(journalName + "." + UUID().uuidString)
        try requireContained(temporary, in: prefix)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temporary) }
        var entries: [Entry] = []
        var keys = Set<String>()
        for operation in operations {
            let key = "\(operation.area.rawValue)/\(operation.name)"
            guard keys.insert(key).inserted else { throw Failure.invalid(L10n.text("重复部署模块：%@", key)) }
            let target = try destination(operation.area, operation.name, runtime: runtime, prefix: prefix)
            let hadOriginal = exists(target)
            if hadOriginal {
                let backup = temporary.appendingPathComponent("original/" + key)
                try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: target, to: backup)
            }
            if let source = operation.source {
                guard fm.fileExists(atPath: source.path) else { throw Failure.invalid(L10n.text("源文件缺失：%@", source.lastPathComponent)) }
                let desired = temporary.appendingPathComponent("desired/" + key)
                try fm.createDirectory(at: desired.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Freeze bytes before any runtime path is replaced. Following
                // a component's already-validated bridge link is intentional.
                if operation.link {
                    try fm.createSymbolicLink(at: desired, withDestinationURL: source.resolvingSymlinksInPath())
                } else {
                    try fm.copyItem(at: source.resolvingSymlinksInPath(), to: desired)
                }
            }
            entries.append(Entry(area: operation.area, name: operation.name, hadOriginal: hadOriginal))
        }
        let journal = Journal(schema: 1, runtime: canonical(runtime), prefix: canonical(prefix), entries: entries)
        try JSONEncoder().encode(journal).write(to: temporary.appendingPathComponent("journal.json"), options: .atomic)
        try fm.moveItem(at: temporary, to: published)
        do {
            for operation in operations {
                let target = try destination(operation.area, operation.name, runtime: runtime, prefix: prefix)
                if operation.source != nil {
                    let desired = published.appendingPathComponent("desired/\(operation.area.rawValue)/\(operation.name)")
                    try replace(target, from: desired)
                } else if exists(target) { try fm.removeItem(at: target) }
            }
        } catch {
            do { try recover(runtimeRootURL: runtime, prefixURL: prefix) }
            catch { throw Failure.invalid(L10n.text("恢复未完成，请保留部署记录：%@", error.localizedDescription)) }
            throw error
        }
    }

    private static func destination(_ area: Area, _ name: String, runtime: URL, prefix: URL) throws -> URL {
        let suffix = area == .unix ? ".so" : ".dll"
        // The rollback allowlist is independent of the current catalog so a
        // later release can still recover journals from an older launch.
        let isWineDriver = WinePatch.allCases.contains { role in
            let target = role.target
            return (target.unix ? area == .unix : area == .windows) && target.name == name
        }
        guard isWineDriver || (name.hasSuffix(suffix) && moduleNames.contains(String(name.dropLast(suffix.count)))) else {
            throw Failure.invalid(L10n.text("无效的图形部署路径"))
        }
        let root = area == .prefix ? prefix : runtime
        let relative: String
        switch area {
        case .windows: relative = "lib/wine/x86_64-windows"
        case .unix: relative = "lib/wine/x86_64-unix"
        case .prefix: relative = "drive_c/windows/system32"
        }
        let parent = root.appendingPathComponent(relative)
        try requireContained(parent, in: root)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        return parent.appendingPathComponent(name)
    }

    private static func replace(_ destination: URL, from source: URL) throws {
        let fm = FileManager.default
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".miplay-graphics-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temporary) }
        try fm.copyItem(at: source, to: temporary)
        guard rename(temporary.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
    private static func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
    private static func requireContained(_ url: URL, in root: URL) throws {
        guard canonical(url).hasPrefix(canonical(root) + "/") else { throw Failure.invalid(L10n.text("图形部署目录越界")) }
    }
}
