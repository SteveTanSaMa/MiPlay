import Darwin
import Foundation

/// The marked, private Wine 11.22 generation owns a single graphics transaction
/// across DXMT and VKD3D launches.
nonisolated enum ExperimentalDXMTDeployment {
    struct Result: Sendable { let stagedFileCount: Int }
    private enum Area: String, Codable { case windows, unix, prefix }
    private enum Schema: Int {
        case dxmt = 1
        case vkd3d = 2

        var destinations: Set<String> {
            switch self {
            case .dxmt: return dxmtDestinations
            case .vkd3d: return vkd3dDestinations
            }
        }
    }
    private struct Entry: Codable {
        let area: Area
        let name: String
        let originalFingerprint: String?

        var key: String { area.rawValue + "/" + name }
    }
    private struct Journal: Codable {
        let schema: Int
        let runtime: String
        let prefix: String
        let entries: [Entry]
    }
    private struct PrefixMarker: Decodable {
        let schema: Int
        let tag: String
        let runtimePath: String
    }
    private enum Failure: Error, LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self { case .invalid(let message): return "ARM64 图形部署失败（\(message)）" }
        }
    }
    private struct Operation { let area: Area; let name: String; let source: URL }
    static let journalName = ".miplay-arm64-dxmt-deployment"
    private static let windowsNames = ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"]
    private static let dxmtDestinations = Set(windowsNames.flatMap { ["windows/" + $0, "prefix/" + $0] } + ["unix/winemetal.so"])
    private static let vkd3dSources = [
        "aarch64-windows/d3d12.dll", "aarch64-windows/d3d12core.dll",
        "x86_64-windows/dxgi.dll", "x86_64-windows/d3d10core.dll", "x86_64-windows/d3d11.dll",
    ]
    private static let vkd3dDestinations = Set(vkd3dSources.compactMap { $0.split(separator: "/").last }.map { "prefix/" + $0 })
    private typealias Store = ExperimentalDXMTComponentStore

    static func stage(component: ExperimentalDXMTComponentStore.Component, runtimeRootURL: URL, prefixURL: URL) throws -> Result {
        try validateGeneration(runtime: runtimeRootURL, prefix: prefixURL)
        try Store.validate(component)
        try recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        let windows = runtimeRootURL.appendingPathComponent("lib/wine/aarch64-windows")
        var operations: [Operation] = []
        for name in windowsNames {
            if name != "winemetal.dll" {
                // Keep Wine's builtin prefix stubs from this exact generation.
                operations.append(Operation(area: .prefix, name: name, source: windows.appendingPathComponent(name)))
            }
            operations.append(Operation(area: .windows, name: name,
                source: component.directoryURL.appendingPathComponent("aarch64-windows/" + name)))
        }
        operations.append(Operation(area: .prefix, name: "winemetal.dll",
            source: component.directoryURL.appendingPathComponent("aarch64-windows/winemetal.dll")))
        operations.append(Operation(area: .unix, name: "winemetal.so",
            source: component.directoryURL.appendingPathComponent("aarch64-unix/winemetal.so")))
        try install(operations, schema: .dxmt, runtime: runtimeRootURL, prefix: prefixURL)
        return Result(stagedFileCount: operations.count)
    }

    static func stage(component: ExperimentalD3D12ComponentStore.Component, runtimeRootURL: URL, prefixURL: URL) throws -> Result {
        try validateGeneration(runtime: runtimeRootURL, prefix: prefixURL)
        try recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        try ExperimentalD3D12ComponentStore.validate(component)
        let operations = vkd3dSources.map { path in
            let source = component.directoryURL.appendingPathComponent(path)
            return Operation(area: .prefix, name: source.lastPathComponent, source: source)
        }
        try install(operations, schema: .vkd3d, runtime: runtimeRootURL, prefix: prefixURL)
        return Result(stagedFileCount: operations.count)
    }

    static func hasPendingRecovery(prefixURL: URL) -> Bool {
        Store.exists(prefixURL.appendingPathComponent(journalName))
    }

    static func recover(runtimeRootURL: URL, prefixURL: URL) throws {
        let directory = prefixURL.appendingPathComponent(journalName)
        guard Store.exists(directory) else { return }
        try validateGeneration(runtime: runtimeRootURL, prefix: prefixURL)
        try Store.requireRealDirectory(directory)
        let journal = try JSONDecoder().decode(Journal.self,
            from: Store.regularData(directory.appendingPathComponent("journal.json"), maximumSize: 32_768))
        guard let schema = Schema(rawValue: journal.schema),
              journal.runtime == canonical(runtimeRootURL), journal.prefix == canonical(prefixURL),
              journal.entries.count == schema.destinations.count,
              Set(journal.entries.map(\.key)) == schema.destinations else {
            throw Failure.invalid("恢复记录不属于此实验环境")
        }
        // Validate every backup before restoring any destination.
        for entry in journal.entries {
            _ = try destination(entry.area, entry.name, schema: schema, runtime: runtimeRootURL, prefix: prefixURL)
            if let expected = entry.originalFingerprint {
                let backup = directory.appendingPathComponent("original/" + entry.key)
                try requireRealParents(backup, below: directory)
                guard try fingerprint(backup) == expected else { throw Failure.invalid("原始文件备份损坏") }
            }
        }
        let fm = FileManager.default
        for entry in journal.entries {
            let target = try destination(entry.area, entry.name, schema: schema, runtime: runtimeRootURL, prefix: prefixURL)
            if entry.originalFingerprint != nil {
                try replace(target, from: directory.appendingPathComponent("original/" + entry.key))
            } else if Store.exists(target) { try fm.removeItem(at: target) }
        }
        let retired = prefixURL.appendingPathComponent(journalName + ".retired-" + UUID().uuidString)
        try fm.moveItem(at: directory, to: retired)
        try? fm.removeItem(at: retired)
    }

    private static func install(_ operations: [Operation], schema: Schema, runtime: URL, prefix: URL) throws {
        let fm = FileManager.default
        let staging = prefix.appendingPathComponent(journalName + "." + UUID().uuidString)
        let published = prefix.appendingPathComponent(journalName)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        var entries: [Entry] = []
        for operation in operations {
            let key = operation.area.rawValue + "/" + operation.name
            let target = try destination(operation.area, operation.name, schema: schema, runtime: runtime, prefix: prefix)
            var originalFingerprint: String?
            if Store.exists(target) {
                originalFingerprint = try fingerprint(target)
                let backup = staging.appendingPathComponent("original/" + key)
                try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: target, to: backup)
            }
            let desired = staging.appendingPathComponent("desired/" + key)
            try fm.createDirectory(at: desired.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try Store.regularData(operation.source, maximumSize: 64 * 1024 * 1024)
            try fm.copyItem(at: operation.source, to: desired)
            entries.append(Entry(area: operation.area, name: operation.name, originalFingerprint: originalFingerprint))
        }
        try JSONEncoder().encode(Journal(schema: schema.rawValue, runtime: canonical(runtime), prefix: canonical(prefix), entries: entries))
            .write(to: staging.appendingPathComponent("journal.json"), options: .atomic)
        try fm.moveItem(at: staging, to: published)
        do {
            for operation in operations {
                let target = try destination(operation.area, operation.name, schema: schema, runtime: runtime, prefix: prefix)
                try replace(target, from: published.appendingPathComponent("desired/\(operation.area.rawValue)/\(operation.name)"))
            }
        } catch {
            do { try recover(runtimeRootURL: runtime, prefixURL: prefix) }
            catch { throw Failure.invalid("实验组件恢复未完成，请保留恢复记录：\(error.localizedDescription)") }
            throw error
        }
    }

    private static func validateGeneration(runtime: URL, prefix: URL) throws {
        try Store.requireRealDirectory(runtime)
        try Store.requireRealDirectory(prefix)
        guard runtime.lastPathComponent == "runtime", prefix.lastPathComponent == "prefix",
              canonical(runtime.deletingLastPathComponent()) == canonical(prefix.deletingLastPathComponent()) else {
            throw Failure.invalid("实验 runtime 与 prefix 必须位于同一独立代目录")
        }
        let marker = try JSONDecoder().decode(PrefixMarker.self,
            from: Store.regularData(prefix.appendingPathComponent(".miplay-experimental-prefix.json"), maximumSize: 32_768))
        guard marker.schema == 1, marker.tag == "wine-11-22-alpha1", marker.runtimePath == canonical(runtime) else {
            throw Failure.invalid("prefix 缺少匹配的 ARM64 实验标记")
        }
        for suffix in ["lib", "lib/wine", "lib/wine/aarch64-windows", "lib/wine/aarch64-unix"] {
            try requireRealParents(runtime.appendingPathComponent(suffix + "/placeholder"), below: runtime)
        }
        for suffix in ["lib/wine/x86_64-unix", "lib/wine/x86_64-windows"] where Store.exists(runtime.appendingPathComponent(suffix)) {
            throw Failure.invalid("不能向混合或稳定 x64 runtime 部署 ARM64 组件")
        }
        // These two bridge dependencies must be the paired Wine release bytes.
        // Replacing drivers or mixing a newer Wine ABI is deliberately rejected.
        for (name, expected) in [
            ("ntdll.so", "3da4d7d15c5b58287a0b4e279607ac8b6952525ce346a1168d152bf79cc7596e"),
            ("winemac.so", "eec72148b1e783494712774d9a3692b3ca9c4751b5392ad1bd47f7e8d67abdb9"),
        ] {
            let data = try Store.regularData(runtime.appendingPathComponent("lib/wine/aarch64-unix/" + name), maximumSize: 64 * 1024 * 1024)
            guard Store.digest(data) == expected else { throw Failure.invalid("\(name) 不属于已验证 Wine 11.22 ARM64 ABI") }
        }
    }

    private static func destination(_ area: Area, _ name: String, schema: Schema, runtime: URL, prefix: URL) throws -> URL {
        guard schema.destinations.contains(area.rawValue + "/" + name) else { throw Failure.invalid("无效的 ARM64 部署路径") }
        let root = area == .prefix ? prefix : runtime
        let suffix = area == .windows ? "lib/wine/aarch64-windows" : area == .unix ? "lib/wine/aarch64-unix" : "drive_c/windows/system32"
        let parent = root.appendingPathComponent(suffix)
        try requireRealParents(parent.appendingPathComponent(name), below: root)
        return parent.appendingPathComponent(name)
    }
    private static func requireRealParents(_ file: URL, below root: URL) throws {
        var cursor = file.deletingLastPathComponent()
        guard cursor.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") else { throw Failure.invalid("目录越界") }
        while cursor.standardizedFileURL.path != root.standardizedFileURL.path {
            try Store.requireRealDirectory(cursor)
            cursor.deleteLastPathComponent()
        }
        try Store.requireRealDirectory(root)
    }
    private static func fingerprint(_ file: URL) throws -> String {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw Failure.invalid("无法读取原始模块") }
        if info.st_mode & S_IFMT == S_IFLNK {
            return "link:" + (try FileManager.default.destinationOfSymbolicLink(atPath: file.path))
        }
        return "file:" + Store.digest(try Store.regularData(file, maximumSize: 64 * 1024 * 1024))
    }
    private static func replace(_ destination: URL, from source: URL) throws {
        let fm = FileManager.default
        // The journal and both destinations live in the same game generation.
        // Keeping interrupted replacements in the journal makes recovery clean them up.
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".replacement-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        try fm.copyItem(at: source, to: temporary)
        guard rename(temporary.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    private static func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
}
