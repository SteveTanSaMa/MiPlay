import Foundation
import CryptoKit
import Darwin

@_silgen_name("flock")
nonisolated private func graphicsComponentFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Imports are immutable, content-addressed snapshots. Updating the selection
/// never overwrites files that an existing launch may still be using.
actor GraphicsComponentStore {
    nonisolated struct Component: Sendable, Equatable {
        let backend: GraphicsBackend
        let id: String
        let displayName: String
        let directoryURL: URL
    }

    nonisolated enum Failure: Error, LocalizedError, Sendable {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let detail): return L10n.text("图形组件无效：%@", String(describing: detail)) }
        }
    }

    nonisolated private struct Entry: Codable, Sendable, Equatable {
        let path: String
        let kind: String
        let value: String
    }
    nonisolated private struct Manifest: Codable, Sendable {
        let schema: Int
        let backend: GraphicsBackend
        let id: String
        let displayName: String
        let entries: [Entry]
    }
    nonisolated private struct Selection: Codable, Sendable {
        let schema: Int
        let id: String
    }

    nonisolated let rootURL: URL
    private let fileManager = FileManager.default
    private static let manifestName = "component.json"

    init(supportDirectory: URL = GraphicsComponentStore.defaultSupportDirectory()) {
        rootURL = supportDirectory.appendingPathComponent("Graphics", isDirectory: true)
    }

    nonisolated static func defaultSupportDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiPlay", isDirectory: true)
    }

    func selected(backend: GraphicsBackend) throws -> Component? {
        let directory = backendDirectory(backend)
        let selectionURL = directory.appendingPathComponent("current.json")
        guard exists(selectionURL) else { return nil }
        try requireRealDirectory(directory)
        try requireRegularFile(selectionURL)
        let selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionURL))
        guard selection.schema == 1, isIdentifier(selection.id) else { throw Failure.invalid(L10n.text("当前版本记录损坏")) }
        return try validatedComponent(id: selection.id, backend: backend)
    }

    /// A user's imported selection always wins over the bundled seed, even when
    /// corrupt: corruption must be reported rather than silently changing engines.
    func prepareDXMT(bundledDirectory: URL) throws -> Component {
        let lock = try acquireMutationLock(backend: .dxmt)
        defer { Darwin.close(lock) }
        if let current = try selected(backend: .dxmt) { return current }
        return try importLocked(from: bundledDirectory, backend: .dxmt)
    }

    /// Keep the app's known-good snapshot available for an explicit rollback,
    /// including when another version was imported before the bundled seed.
    /// This does not read or replace current.json: a broken current selection
    /// remains an error until the user deliberately selects a valid version.
    func ensureBundledDXMTAvailable(bundledDirectory: URL) throws -> Component {
        try Task.checkCancellation()
        let lock = try acquireMutationLock(backend: .dxmt)
        defer { Darwin.close(lock) }
        return try importLocked(from: bundledDirectory, backend: .dxmt, selectImported: false)
    }

    func importComponent(from directory: URL, backend: GraphicsBackend) throws -> Component {
        let lock = try acquireMutationLock(backend: backend)
        defer { Darwin.close(lock) }
        return try importLocked(from: directory, backend: backend)
    }

    private func importLocked(from directory: URL, backend: GraphicsBackend, selectImported: Bool = true) throws -> Component {
        try Task.checkCancellation()
        let source = try findSource(in: directory, backend: backend)
        let destinationRoot = backendDirectory(backend)
        try createRealDirectory(rootURL)
        try createRealDirectory(destinationRoot)
        let staging = destinationRoot.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: staging) }
        if backend == .dxmt { try copyDXMT(from: source, into: staging) }
        else {
            try copyGPTK(from: source, into: staging)
            try copyGPTKDocumentation(from: directory, source: source, into: staging)
        }
        try validateBinaries(in: staging, backend: backend)
        let entries = try inventory(in: staging)
        let id = try identifier(backend: backend, entries: entries)
        let name = displayName(backend: backend, directory: staging, id: id)
        let manifest = Manifest(schema: 1, backend: backend, id: id, displayName: name, entries: entries)
        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent(Self.manifestName), options: .atomic)
        try Task.checkCancellation()
        let final = destinationRoot.appendingPathComponent(id, isDirectory: true)
        if exists(final) {
            // Never repair/replace a content-addressed directory in place.
            _ = try validatedComponent(id: id, backend: backend)
        } else {
            try fileManager.moveItem(at: staging, to: final)
        }
        let component = try validatedComponent(id: id, backend: backend)
        try Task.checkCancellation()
        if selectImported { try writeSelection(id: id, backend: backend) }
        return component
    }

    func installedVersions(backend: GraphicsBackend) throws -> [Component] {
        let directory = backendDirectory(backend)
        guard exists(directory) else { return [] }
        try requireRealDirectory(directory)
        return try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { isIdentifier($0.lastPathComponent) }
            .map { try validatedComponent(id: $0.lastPathComponent, backend: backend) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    @discardableResult
    func select(id: String, backend: GraphicsBackend) throws -> Component {
        let lock = try acquireMutationLock(backend: backend)
        defer { Darwin.close(lock) }
        let component = try validatedComponent(id: id, backend: backend)
        try writeSelection(id: id, backend: backend)
        return component
    }

    /// Coordinate separate store actors and separate MiPlay instances. The lock
    /// protects seed/read/select as one mutation so a late bundled seed cannot
    /// overwrite a concurrently imported user selection.
    private func acquireMutationLock(backend: GraphicsBackend) throws -> Int32 {
        try createRealDirectory(rootURL)
        let directory = backendDirectory(backend)
        try createRealDirectory(directory)
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.invalid(L10n.text("无法打开组件目录")) }
        guard graphicsComponentFlock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw Failure.invalid(L10n.text("组件正在被另一个操作更新，请稍后重试"))
        }
        return descriptor
    }

    private func backendDirectory(_ backend: GraphicsBackend) -> URL {
        rootURL.appendingPathComponent(backend.rawValue, isDirectory: true)
    }

    private func writeSelection(id: String, backend: GraphicsBackend) throws {
        let directory = backendDirectory(backend)
        try requireRealDirectory(rootURL)
        try requireRealDirectory(directory)
        let destination = directory.appendingPathComponent("current.json")
        if exists(destination) { try requireRegularFile(destination) }
        try JSONEncoder().encode(Selection(schema: 1, id: id)).write(to: destination, options: .atomic)
    }

    private func validatedComponent(id: String, backend: GraphicsBackend) throws -> Component {
        guard isIdentifier(id) else { throw Failure.invalid(L10n.text("版本标识无效")) }
        try requireRealDirectory(rootURL)
        try requireRealDirectory(backendDirectory(backend))
        let directory = backendDirectory(backend).appendingPathComponent(id, isDirectory: true)
        try requireRealDirectory(directory)
        let manifestURL = directory.appendingPathComponent(Self.manifestName)
        try requireRegularFile(manifestURL)
        let data = try Data(contentsOf: manifestURL)
        guard data.count <= 4 * 1024 * 1024 else { throw Failure.invalid(L10n.text("组件清单过大")) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.schema == 1, manifest.backend == backend, manifest.id == id,
              try identifier(backend: backend, entries: manifest.entries) == id,
              try inventory(in: directory) == manifest.entries else {
            throw Failure.invalid(L10n.text("组件清单或文件校验不一致，请重新导入"))
        }
        try validateBinaries(in: directory, backend: backend)
        return Component(backend: backend, id: id, displayName: manifest.displayName, directoryURL: directory)
    }

    private func isIdentifier(_ text: String) -> Bool {
        text.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func identifier(backend: GraphicsBackend, entries: [Entry]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data(("MiPlay graphics v1\n" + backend.rawValue + "\n").utf8)
        data.append(try encoder.encode(entries))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func displayName(backend: GraphicsBackend, directory: URL, id: String) -> String {
        var version: String?
        if backend == .dxmt {
            version = try? String(contentsOf: directory.appendingPathComponent("VERSION"), encoding: .utf8)
        } else {
            let plist = directory.appendingPathComponent("external/D3DMetal.framework/Resources/Info.plist")
            if let data = try? Data(contentsOf: plist),
               let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                version = (info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String)
            }
        }
        let label = backend == .dxmt ? "DXMT" : "GPTK / D3DMetal"
        let safeVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let safeVersion, !safeVersion.isEmpty, safeVersion.count <= 80,
           !safeVersion.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "\(label) \(safeVersion) · \(id.prefix(8))"
        }
        return "\(label) · \(id.prefix(8))"
    }

    // Only known package roots plus one outer wrapper level are inspected.
    // Selecting a parent folder never starts an unrestricted recursive search.
    private func findSource(in requested: URL, backend: GraphicsBackend) throws -> URL {
        guard requested.isFileURL else { throw Failure.invalid(L10n.text("请选择本地图形组件目录")) }
        let root = requested.standardizedFileURL
        try requireRealDirectory(root)
        let suffixes = ["", "redist/lib", "lib", "apple_gptk", "lib64/apple_gptk",
                        "Contents/SharedSupport/CrossOver/lib64/apple_gptk"]
        let children = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(128)
        let wrappers = [root] + children.filter { isRealDirectory($0) }
        for wrapper in wrappers {
            for suffix in suffixes {
                let candidate = suffix.isEmpty ? wrapper : wrapper.appendingPathComponent(suffix, isDirectory: true)
                guard isRealDescendant(candidate, of: root) else { continue }
                if backend == .dxmt {
                    if exists(candidate.appendingPathComponent("d3d11.dll")) ||
                        exists(candidate.appendingPathComponent("x86_64-windows/d3d11.dll")) { return candidate }
                } else if exists(candidate.appendingPathComponent("external/D3DMetal.framework")),
                          exists(candidate.appendingPathComponent("wine/x86_64-windows/d3d11.dll")) {
                    return candidate
                }
            }
        }
        throw Failure.invalid(backend == .dxmt ? L10n.text("未找到 DXMT 的 DLL 和 winemetal 组件") : L10n.text("未找到 GPTK 的 redist/lib 或 apple_gptk 目录"))
    }

    private func copyDXMT(from source: URL, into destination: URL) throws {
        let flat = exists(source.appendingPathComponent("d3d11.dll"))
        let windows = flat ? source : source.appendingPathComponent("x86_64-windows", isDirectory: true)
        let unix = flat ? source : source.appendingPathComponent("x86_64-unix", isDirectory: true)
        try requireRealDirectory(windows)
        try requireRealDirectory(unix)
        for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"] {
            try copyRegularFile(windows.appendingPathComponent(name), to: destination.appendingPathComponent(name))
        }
        try copyRegularFile(unix.appendingPathComponent("winemetal.so"), to: destination.appendingPathComponent("winemetal.so"))
        let vendorNames = ["nvapi64.dll", "nvngx.dll"]
        let vendorPresent = vendorNames.filter { exists(windows.appendingPathComponent($0)) }
        guard vendorPresent.isEmpty || vendorPresent.count == vendorNames.count else {
            throw Failure.invalid(L10n.text("DXMT 的 nvapi64.dll 与 nvngx.dll 必须成对提供"))
        }
        for name in vendorPresent { try copyRegularFile(windows.appendingPathComponent(name), to: destination.appendingPathComponent(name)) }
        for name in ["VERSION", "LICENSE", "LICENSE.txt", "ASSET_MANIFEST.json"] where exists(source.appendingPathComponent(name)) {
            try copyRegularFile(source.appendingPathComponent(name), to: destination.appendingPathComponent(name))
        }
    }

    private func copyGPTK(from source: URL, into destination: URL) throws {
        let external = source.appendingPathComponent("external", isDirectory: true)
        let wine = source.appendingPathComponent("wine", isDirectory: true)
        let windows = wine.appendingPathComponent("x86_64-windows", isDirectory: true)
        let unix = wine.appendingPathComponent("x86_64-unix", isDirectory: true)
        for directory in [external, wine, windows, unix] { try requireRealDirectory(directory) }
        let outputExternal = destination.appendingPathComponent("external", isDirectory: true)
        let outputWindows = destination.appendingPathComponent("wine/x86_64-windows", isDirectory: true)
        try fileManager.createDirectory(at: outputExternal, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outputWindows, withIntermediateDirectories: true)
        let framework = external.appendingPathComponent("D3DMetal.framework", isDirectory: true)
        try requireRealDirectory(framework)
        _ = try inventory(in: framework, frameworkOnly: true)
        try fileManager.copyItem(at: framework, to: outputExternal.appendingPathComponent("D3DMetal.framework", isDirectory: true))
        try copyRegularFile(external.appendingPathComponent("libd3dshared.dylib"), to: outputExternal.appendingPathComponent("libd3dshared.dylib"))
        for name in ["d3d11.dll", "d3d12.dll", "dxgi.dll"] { try requireRegularFile(windows.appendingPathComponent(name)) }
        let outputUnix = destination.appendingPathComponent("wine/x86_64-unix", isDirectory: true)
        try fileManager.createDirectory(at: outputUnix, withIntermediateDirectories: true)
        for file in try fileManager.contentsOfDirectory(at: windows, includingPropertiesForKeys: nil) where file.pathExtension.lowercased() == "dll" {
            try copyRegularFile(file, to: outputWindows.appendingPathComponent(file.lastPathComponent))
            let bridgeName = file.deletingPathExtension().lastPathComponent + ".so"
            let bridge = unix.appendingPathComponent(bridgeName)
            let target = try fileManager.destinationOfSymbolicLink(atPath: bridge.path)
            guard !target.hasPrefix("/"), bridge.resolvingSymlinksInPath() == external.appendingPathComponent("libd3dshared.dylib").resolvingSymlinksInPath() else {
                throw Failure.invalid(L10n.text("%@ 必须链接到组件内 libd3dshared.dylib", bridgeName))
            }
            try fileManager.createSymbolicLink(atPath: outputUnix.appendingPathComponent(bridgeName).path, withDestinationPath: target)
        }
    }

    private func copyGPTKDocumentation(from requested: URL, source: URL, into destination: URL) throws {
        var candidates = [requested.standardizedFileURL, source]
        if source.lastPathComponent == "lib", source.deletingLastPathComponent().lastPathComponent == "redist" {
            candidates.append(source.deletingLastPathComponent().deletingLastPathComponent())
        }
        for name in ["Read Me.rtf", "License.rtf", "Acknowledgements.rtf"] {
            if let parent = candidates.first(where: { exists($0.appendingPathComponent(name)) }) {
                try copyRegularFile(parent.appendingPathComponent(name), to: destination.appendingPathComponent(name))
            }
        }
    }

    private func copyRegularFile(_ source: URL, to destination: URL) throws {
        try Task.checkCancellation()
        try requireRegularFile(source)
        try fileManager.copyItem(at: source, to: destination)
    }

    private func validateBinaries(in directory: URL, backend: GraphicsBackend) throws {
        if backend == .dxmt {
            for name in ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"] {
                try requirePE64(directory.appendingPathComponent(name))
            }
            try requireMachO64(directory.appendingPathComponent("winemetal.so"))
            let optional = ["nvapi64.dll", "nvngx.dll"]
            let present = optional.filter { exists(directory.appendingPathComponent($0)) }
            guard present.isEmpty || present.count == 2 else { throw Failure.invalid(L10n.text("DXMT NV 组件不完整")) }
            for name in present { try requirePE64(directory.appendingPathComponent(name)) }
        } else {
            let windows = directory.appendingPathComponent("wine/x86_64-windows", isDirectory: true)
            try requireRealDirectory(windows)
            for name in ["d3d11.dll", "d3d12.dll", "dxgi.dll"] { try requirePE64(windows.appendingPathComponent(name)) }
            let unix = directory.appendingPathComponent("wine/x86_64-unix", isDirectory: true)
            try requireRealDirectory(unix)
            for file in try fileManager.contentsOfDirectory(at: windows, includingPropertiesForKeys: nil) where file.pathExtension.lowercased() == "dll" {
                try requirePE64(file)
                let bridge = unix.appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".so")
                let target = try fileManager.destinationOfSymbolicLink(atPath: bridge.path)
                guard !target.hasPrefix("/"), bridge.resolvingSymlinksInPath() == directory.appendingPathComponent("external/libd3dshared.dylib").resolvingSymlinksInPath() else {
                    throw Failure.invalid(L10n.text("GPTK 的 Unix 桥链接缺失或越界"))
                }
            }
            let framework = directory.appendingPathComponent("external/D3DMetal.framework", isDirectory: true)
            try requireRealDirectory(framework)
            let binary = framework.appendingPathComponent("D3DMetal").resolvingSymlinksInPath()
            guard isContained(binary, in: framework.resolvingSymlinksInPath()) else { throw Failure.invalid(L10n.text("D3DMetal 框架链接越界")) }
            try requireMachO64(binary)
            try requireMachO64(directory.appendingPathComponent("external/libd3dshared.dylib"))
        }
    }

    private func inventory(in root: URL, frameworkOnly: Bool = false) throws -> [Entry] {
        try requireRealDirectory(root)
        var entries: [Entry] = []
        var visited = 0
        let framework = frameworkOnly ? root : root.appendingPathComponent("external/D3DMetal.framework", isDirectory: true)
        let canonicalFramework = framework.resolvingSymlinksInPath().standardizedFileURL
        func visit(_ directory: URL, relative: String) throws {
            for item in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                visited += 1
                guard visited <= 20_000, relative.split(separator: "/").count < 64 else { throw Failure.invalid(L10n.text("组件目录数量或层级过多")) }
                let path = relative.isEmpty ? item.lastPathComponent : relative + "/" + item.lastPathComponent
                if relative.isEmpty, item.lastPathComponent == Self.manifestName, !frameworkOnly { continue }
                var metadata = stat()
                guard lstat(item.path, &metadata) == 0 else { throw Failure.invalid(L10n.text("无法读取 %@", path)) }
                switch metadata.st_mode & S_IFMT {
                case S_IFDIR: try visit(item, relative: path)
                case S_IFREG: entries.append(Entry(path: path, kind: "file", value: try fileDigest(item)))
                case S_IFLNK:
                    let target = try fileManager.destinationOfSymbolicLink(atPath: item.path)
                    let resolved = item.resolvingSymlinksInPath().standardizedFileURL
                    let frameworkLink = isContained(item.standardizedFileURL, in: framework.standardizedFileURL)
                        && isContained(resolved, in: canonicalFramework)
                    let bridgeLink = !frameworkOnly && path.hasPrefix("wine/x86_64-unix/")
                        && item.pathExtension == "so"
                        && resolved == root.appendingPathComponent("external/libd3dshared.dylib").resolvingSymlinksInPath()
                    guard (frameworkLink || bridgeLink), !target.hasPrefix("/"), !target.isEmpty,
                          fileManager.fileExists(atPath: resolved.path) else {
                        throw Failure.invalid(L10n.text("%@ 的符号链接超出组件目录或已失效", path))
                    }
                    entries.append(Entry(path: path, kind: "link", value: target))
                default: throw Failure.invalid(L10n.text("%@ 不是普通文件或框架内链接", path))
                }
                guard entries.count < 20_000 else { throw Failure.invalid(L10n.text("组件文件数量过多")) }
            }
        }
        try visit(root, relative: "")
        return entries.sorted { $0.path < $1.path }
    }

    private func fileDigest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: bytes)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func exists(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0
    }

    private func requireRegularFile(_ url: URL) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw Failure.invalid(L10n.text("%@ 缺失或不是普通文件", url.lastPathComponent))
        }
    }

    private func isRealDirectory(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFDIR
    }

    private func requireRealDirectory(_ url: URL) throws {
        guard isRealDirectory(url) else { throw Failure.invalid(L10n.text("%@ 缺失或不是普通目录", url.lastPathComponent)) }
    }

    private func createRealDirectory(_ url: URL) throws {
        if !exists(url) { try fileManager.createDirectory(at: url, withIntermediateDirectories: true) }
        try requireRealDirectory(url)
    }

    private func isContained(_ url: URL, in root: URL) -> Bool {
        url.path == root.path || url.path.hasPrefix(root.path + "/")
    }

    private func isRealDescendant(_ url: URL, of root: URL) -> Bool {
        guard isContained(url.standardizedFileURL, in: root) else { return false }
        var cursor = url.standardizedFileURL
        while true {
            guard isRealDirectory(cursor) else { return false }
            if cursor == root { return true }
            cursor.deleteLastPathComponent()
        }
    }

    private func requirePE64(_ url: URL) throws {
        try requireRegularFile(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let dos = try handle.read(upToCount: 64) ?? Data()
        guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { throw Failure.invalid(L10n.text("%@ 不是 PE DLL", url.lastPathComponent)) }
        let offset = readInteger(dos, at: 60, count: 4, little: true)
        guard offset >= 64, offset <= size, size - offset >= 26 else { throw Failure.invalid(L10n.text("PE 头无效")) }
        try handle.seek(toOffset: offset)
        let pe = try handle.read(upToCount: 26) ?? Data()
        guard pe.count == 26, Array(pe.prefix(4)) == [0x50, 0x45, 0, 0],
              readInteger(pe, at: 4, count: 2, little: true) == 0x8664,
              readInteger(pe, at: 20, count: 2, little: true) >= 2,
              readInteger(pe, at: 24, count: 2, little: true) == 0x20b else {
            throw Failure.invalid(L10n.text("%@ 必须为 x86_64 PE32+ DLL", url.lastPathComponent))
        }
    }

    private func requireMachO64(_ url: URL) throws {
        try requireRegularFile(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let header = try handle.read(upToCount: 32) ?? Data()
        func validThin(_ data: Data) -> Bool {
            data.count >= 32 && Array(data.prefix(4)) == [0xcf, 0xfa, 0xed, 0xfe] &&
            readInteger(data, at: 4, count: 4, little: true) == 0x01000007 &&
            readInteger(data, at: 12, count: 4, little: true) == 6
        }
        if validThin(header) { return }
        guard header.count >= 8 else { throw Failure.invalid(L10n.text("Mach-O 文件过短")) }
        let magic = Array(header.prefix(4))
        let little = magic == [0xbe, 0xba, 0xfe, 0xca] || magic == [0xbf, 0xba, 0xfe, 0xca]
        let wide = magic == [0xca, 0xfe, 0xba, 0xbf] || magic == [0xbf, 0xba, 0xfe, 0xca]
        guard little || magic == [0xca, 0xfe, 0xba, 0xbe] || wide else { throw Failure.invalid(L10n.text("%@ 需要 x86_64 Mach-O 动态库", url.lastPathComponent)) }
        let count = readInteger(header, at: 4, count: 4, little: little)
        guard count > 0, count <= 64 else { throw Failure.invalid(L10n.text("Mach-O 架构表无效")) }
        let stride = wide ? 32 : 20
        try handle.seek(toOffset: 8)
        let table = try handle.read(upToCount: Int(count) * stride) ?? Data()
        guard table.count == Int(count) * stride else { throw Failure.invalid(L10n.text("Mach-O 架构表不完整")) }
        for index in 0..<Int(count) {
            let start = index * stride
            guard readInteger(table, at: start, count: 4, little: little) == 0x01000007 else { continue }
            let offset = readInteger(table, at: start + 8, count: wide ? 8 : 4, little: little)
            let sliceSize = readInteger(table, at: start + (wide ? 16 : 12), count: wide ? 8 : 4, little: little)
            guard offset >= UInt64(8 + table.count), offset <= size, sliceSize >= 32, sliceSize <= size - offset else { continue }
            try handle.seek(toOffset: offset)
            if validThin(try handle.read(upToCount: 32) ?? Data()) { return }
        }
        throw Failure.invalid(L10n.text("%@ 未包含有效 x86_64 动态库", url.lastPathComponent))
    }

    private func readInteger(_ data: Data, at offset: Int, count: Int, little: Bool) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<count {
            let byte = UInt64(data[offset + index])
            value |= byte << UInt64((little ? index : count - 1 - index) * 8)
        }
        return value
    }
}
