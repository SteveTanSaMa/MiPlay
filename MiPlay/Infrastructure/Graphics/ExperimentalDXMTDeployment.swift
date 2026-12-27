import Darwin
import Foundation

/// The marked, private Wine 11.22 generation owns a single graphics transaction
/// across DXMT and VKD3D launches.
nonisolated enum ExperimentalDXMTDeployment {
    struct Result: Sendable { let stagedFileCount: Int }
    private enum Area: String, Codable { case windows, unix, prefix, external }
    private enum Schema: Int {
        case legacyDXMT = 1
        case vkd3d = 2
        case legacyGPTK = 3
        case dxmt = 4
        case gptk = 5
        case fexDXMT = 6
        case fexGPTK = 7

        var destinations: Set<String> {
            switch self {
            case .fexDXMT: return dxmtDestinations.union(emulatorDestinations)
            case .fexGPTK: return Schema.gptk.destinations.subtracting(crossArchitectureDestinations)
            case .legacyDXMT: return crossArchitectureDestinations.union(dxmtDestinations)
            case .legacyGPTK: return crossArchitectureDestinations.union(gptkDestinations)
            case .dxmt: return Schema.legacyDXMT.destinations.union(emulatorDestinations)
            case .vkd3d: return vkd3dDestinations
            case .gptk: return Schema.legacyGPTK.destinations.union(emulatorDestinations)
                .union(["external/libd3dshared.dylib", "external/D3DMetal.framework"])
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
    private struct Operation {
        let area: Area
        let name: String
        let source: URL
        let link: Bool

        init(area: Area, name: String, source: URL, link: Bool = false) {
            self.area = area
            self.name = name
            self.source = source
            self.link = link
        }
    }
    static let journalName = ".miplay-arm64-dxmt-deployment"
    private static let windowsNames = ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"]
    private static let dxmtDestinations = Set(windowsNames.flatMap { ["windows/" + $0, "prefix/" + $0] } + ["unix/winemetal.so"])
    private static let crossArchitectureDestinations: Set<String> = [
        "external/CrossArchitecture.framework", "windows/libcrossarchitecture.dll", "unix/libcrossarchitecture.so"
    ]
    private static let emulatorDestinations: Set<String> = ["windows/xtajit64.dll", "prefix/xtajit64.dll"]
    private static let gptkNames = ["d3d10.dll", "d3d11.dll", "d3d12.dll", "d3d12core.dll", "dxgi.dll"]
    private static let gptkDestinations = Set(
        gptkNames.flatMap { name in ["windows/" + name, "prefix/" + name, "unix/" + name.replacingOccurrences(of: ".dll", with: ".so")] }
    )
    private static let vkd3dSources = [
        "aarch64-windows/d3d12.dll", "aarch64-windows/d3d12core.dll",
        "x86_64-windows/dxgi.dll", "x86_64-windows/d3d10core.dll", "x86_64-windows/d3d11.dll",
    ]
    private static let vkd3dDestinations = Set(vkd3dSources.compactMap { $0.split(separator: "/").last }.map { "prefix/" + $0 })
    private typealias Store = ExperimentalDXMTComponentStore

    static func stage(component: ExperimentalDXMTComponentStore.Component,
                      crossArchitectureComponent: GraphicsComponentStore.Component,
                      runtimeRootURL: URL, prefixURL: URL, useFEX: Bool = false) throws -> Result {
        try validateGeneration(runtime: runtimeRootURL, prefix: prefixURL)
        try Store.validate(component)
        try recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        let windows = runtimeRootURL.appendingPathComponent("lib/wine/aarch64-windows")
        var operations: [Operation] = []
        operations.append(contentsOf: try translatorOperations(from: crossArchitectureComponent.directoryURL, runtime: runtimeRootURL, useFEX: useFEX))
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
        try install(operations, schema: useFEX ? .fexDXMT : .dxmt, runtime: runtimeRootURL, prefix: prefixURL)
        return Result(stagedFileCount: operations.count)
    }

    static func stage(component: GraphicsComponentStore.Component, runtimeRootURL: URL, prefixURL: URL, useFEX: Bool = false) throws -> Result {
        guard component.backend == .gptk else { throw Failure.invalid("GPTK ARM64 部署收到其他图形后端") }
        try validateGeneration(runtime: runtimeRootURL, prefix: prefixURL)
        try recover(runtimeRootURL: runtimeRootURL, prefixURL: prefixURL)
        let root = component.directoryURL
        let windows = root.appendingPathComponent("wine/aarch64-windows", isDirectory: true)
        let unix = root.appendingPathComponent("wine/aarch64-unix", isDirectory: true)
        let framework = root.appendingPathComponent("external/CrossArchitecture.framework", isDirectory: true)
        for url in [windows, unix, framework] { try Store.requireRealDirectory(url) }
        let operations = try translatorOperations(from: root, runtime: runtimeRootURL, useFEX: useFEX) + [
            Operation(area: .external, name: "libd3dshared.dylib", source: root.appendingPathComponent("external/libd3dshared.dylib")),
            Operation(area: .external, name: "D3DMetal.framework", source: root.appendingPathComponent("external/D3DMetal.framework")),
        ] + gptkNames.flatMap { name -> [Operation] in
            let stem = String(name.dropLast(4))
            return [
                Operation(area: .windows, name: name, source: windows.appendingPathComponent(name)),
                Operation(area: .prefix, name: name, source: runtimeRootURL.appendingPathComponent("lib/wine/aarch64-windows/" + name)),
                Operation(area: .unix, name: stem + ".so", source: unix.appendingPathComponent(stem + ".so"), link: true),
            ]
        }
        for name in gptkNames { _ = try Store.regularData(windows.appendingPathComponent(name), maximumSize: 16 * 1024 * 1024) }
        try install(operations, schema: useFEX ? .fexGPTK : .gptk, runtime: runtimeRootURL, prefix: prefixURL)
        return Result(stagedFileCount: operations.count)
    }

    private static func translatorOperations(from component: URL, runtime: URL, useFEX: Bool) throws -> [Operation] {
        if useFEX {
            let dll = runtime.appendingPathComponent("lib/wine/aarch64-windows/libarm64ecfex.dll")
            let bytes = try Store.regularData(dll, maximumSize: 8 * 1024 * 1024)
            guard Store.digest(bytes) == "e7ab1ec6f7eaf0d0f566a77cd2323047680816d4684937003c01676b699e0651" else {
                throw Failure.invalid("Wine 11.22 FEX DLL 校验失败")
            }
            let bridge = try Store.regularData(runtime.appendingPathComponent("lib/wine/aarch64-unix/libarm64ecfex.so"), maximumSize: 1024 * 1024)
            guard Store.digest(bridge) == "ecd0c2250298db0b52d7edeaafc8e141fba5802b31372251a8aa468efd2059d0" else {
                throw Failure.invalid("Wine 11.22 FEX 桥接库校验失败")
            }
            return [Operation(area: .windows, name: "xtajit64.dll", source: dll),
                    Operation(area: .prefix, name: "xtajit64.dll", source: dll)]
        }
        let source = component.appendingPathComponent("external/CrossArchitecture.framework", isDirectory: true)
        return [
            Operation(area: .external, name: "CrossArchitecture.framework", source: source),
            Operation(area: .windows, name: "libcrossarchitecture.dll",
                      source: component.appendingPathComponent("wine/aarch64-windows/libcrossarchitecture.dll")),
            // Wine 11.22 selects xtajit64.dll via Wow64/amd64. Stage both
            // copies transactionally so existing prefixes also use Apple's bridge.
            Operation(area: .windows, name: "xtajit64.dll",
                      source: component.appendingPathComponent("wine/aarch64-windows/libcrossarchitecture.dll")),
            Operation(area: .prefix, name: "xtajit64.dll",
                      source: component.appendingPathComponent("wine/aarch64-windows/libcrossarchitecture.dll")),
            Operation(area: .unix, name: "libcrossarchitecture.so",
                      source: component.appendingPathComponent("wine/aarch64-unix/libcrossarchitecture.so")),
        ]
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
                try copyItemPreservingType(target, to: backup)
            }
            let desired = staging.appendingPathComponent("desired/" + key)
            try fm.createDirectory(at: desired.deletingLastPathComponent(), withIntermediateDirectories: true)
            try copyOperationSource(operation, to: desired)
            entries.append(Entry(area: operation.area, name: operation.name, originalFingerprint: originalFingerprint))
        }
        guard entries.count == schema.destinations.count, Set(entries.map(\.key)) == schema.destinations else {
            throw Failure.invalid("部署文件与恢复清单不匹配")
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
        let suffix = switch area {
        case .windows: "lib/wine/aarch64-windows"
        case .unix: "lib/wine/aarch64-unix"
        case .prefix: "drive_c/windows/system32"
        case .external: "lib/external"
        }
        let parent = root.appendingPathComponent(suffix)
        if area == .external, !Store.exists(parent) {
            try requireRealParents(parent, below: root)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        }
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
        if info.st_mode & S_IFMT == S_IFDIR {
            var members: [String] = []
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(at: file, includingPropertiesForKeys: nil) else { throw Failure.invalid("无法枚举框架目录") }
            while let item = enumerator.nextObject() as? URL {
                guard members.count < 20_000 else { throw Failure.invalid("框架目录包含过多文件") }
                let relative = String(item.path.dropFirst(file.path.count + 1))
                var memberInfo = stat()
                guard lstat(item.path, &memberInfo) == 0 else { throw Failure.invalid("无法读取框架文件") }
                switch memberInfo.st_mode & S_IFMT {
                case S_IFDIR: members.append("directory:" + relative)
                case S_IFREG: members.append("file:" + relative + ":" + Store.digest(try Store.regularData(item, maximumSize: 64 * 1024 * 1024)))
                case S_IFLNK: members.append("link:" + relative + ":" + (try fm.destinationOfSymbolicLink(atPath: item.path)))
                default: throw Failure.invalid("框架内包含特殊文件")
                }
            }
            return "directory:" + Store.digest(Data(members.sorted().joined(separator: "\n").utf8))
        }
        return "file:" + Store.digest(try Store.regularData(file, maximumSize: 64 * 1024 * 1024))
    }
    private static func replace(_ destination: URL, from source: URL) throws {
        let fm = FileManager.default
        // The journal and both destinations live in the same game generation.
        // Keeping interrupted replacements in the journal makes recovery clean them up.
        let temporary = source.deletingLastPathComponent().appendingPathComponent(".replacement-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        try copyItemPreservingType(source, to: temporary)
        var destinationInfo = stat()
        var sourceInfo = stat()
        let destinationIsDirectory = lstat(destination.path, &destinationInfo) == 0 && destinationInfo.st_mode & S_IFMT == S_IFDIR
        let sourceIsDirectory = lstat(temporary.path, &sourceInfo) == 0 && sourceInfo.st_mode & S_IFMT == S_IFDIR
        if destinationIsDirectory || sourceIsDirectory {
            if exists(destination) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: temporary, to: destination)
            return
        }
        guard rename(temporary.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func copyOperationSource(_ operation: Operation, to destination: URL) throws {
        if operation.link {
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: operation.source.path)
            guard target == "../../external/libd3dshared.dylib",
                  operation.source.resolvingSymlinksInPath().lastPathComponent == "libd3dshared.dylib" else {
                throw Failure.invalid("GPTK Unix 桥接链接越界")
            }
            try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
            return
        }
        var info = stat()
        guard lstat(operation.source.path, &info) == 0 else { throw Failure.invalid("组件源文件缺失") }
        if info.st_mode & S_IFMT == S_IFDIR {
            try FileManager.default.copyItem(at: operation.source, to: destination)
        } else {
            _ = try Store.regularData(operation.source, maximumSize: 64 * 1024 * 1024)
            try FileManager.default.copyItem(at: operation.source, to: destination)
        }
    }

    private static func copyItemPreservingType(_ source: URL, to destination: URL) throws {
        var info = stat()
        guard lstat(source.path, &info) == 0 else { throw Failure.invalid("部署源文件缺失") }
        if info.st_mode & S_IFMT == S_IFLNK {
            try FileManager.default.createSymbolicLink(
                atPath: destination.path,
                withDestinationPath: FileManager.default.destinationOfSymbolicLink(atPath: source.path)
            )
        } else {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }
    private static func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
}
