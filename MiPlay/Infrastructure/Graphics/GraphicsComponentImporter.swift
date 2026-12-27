import Darwin
import Foundation

/// Mounts only for the duration of a GPTK import. All file discovery/copying
/// runs off MainActor; an already-open user volume is read but never detached.
actor GraphicsComponentImporter {
    typealias ToolRunner = @Sendable ([String], TimeInterval) async throws -> String
    typealias MountProbe = @Sendable (URL) -> Bool

    nonisolated struct Result: Sendable {
        let component: GraphicsComponentStore.Component
        let cleanupWarning: String?
    }

    nonisolated enum Failure: Error, LocalizedError, Sendable {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let detail): return L10n.text("图形组件导入失败：%@", String(describing: detail)) }
        }
    }

    private let runner: ToolRunner
    private let isMounted: MountProbe
    private let temporaryDirectory: URL

    init(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        runner: ToolRunner? = nil,
        isMounted: @escaping MountProbe = GraphicsComponentImporter.isMountPoint
    ) {
        let process = ProcessManager()
        self.runner = runner ?? { arguments, timeout in
            try await process.launchAndWait(executablePath: "/usr/bin/hdiutil", arguments: arguments, timeout: timeout)
        }
        self.isMounted = isMounted
        self.temporaryDirectory = temporaryDirectory
    }

    func importComponent(
        from source: URL,
        backend: GraphicsBackend,
        store: GraphicsComponentStore
    ) async throws -> Result {
        try Task.checkCancellation()
        guard source.isFileURL else { throw Failure.invalid(L10n.text("请选择本地文件夹或磁盘镜像")) }
        guard let sourceAccess = SecurityScopedURLAccess(url: source) else {
            throw Failure.invalid(L10n.text("无法取得所选组件的文件访问权限"))
        }
        defer { sourceAccess.stop() }
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        if values.isDirectory == true {
            return Result(component: try await store.importComponent(from: source, backend: backend), cleanupWarning: nil)
        }
        guard backend == .gptk, source.pathExtension.lowercased() == "dmg", values.isRegularFile == true else {
            throw Failure.invalid(backend == .dxmt ? L10n.text("DXMT 请选择组件文件夹") : L10n.text("GPTK 请选择组件文件夹或 .dmg 镜像"))
        }

        let workspace = temporaryDirectory.appendingPathComponent("MiPlay-GraphicsImport-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var ownedMounts: [URL] = []
        do {
            var image = source
            var imported: GraphicsComponentStore.Component?
            for depth in 0..<2 {
                try Task.checkCancellation()
                let mount = workspace.appendingPathComponent("mount-\(depth)", isDirectory: true)
                // Record the unique path before attach, including failure after
                // the disk mounted but before hdiutil returned valid output.
                ownedMounts.append(mount)
                let volume = try await attach(image: image, at: mount)
                let nested = try Self.nestedEvaluationImages(in: volume)
                if !nested.isEmpty {
                    guard depth == 0, nested.count == 1 else {
                        throw Failure.invalid(L10n.text("镜像嵌套过多或包含多个评估环境，请直接选择需要的组件目录"))
                    }
                    image = nested[0]
                    continue
                }
                imported = try await store.importComponent(from: volume, backend: backend)
                break
            }
            guard let imported else { throw Failure.invalid(L10n.text("镜像中未找到 GPTK 组件")) }
            let warning = await cleanup(mounts: ownedMounts, workspace: workspace)
            return Result(component: imported, cleanupWarning: warning)
        } catch {
            let warning = await cleanup(mounts: ownedMounts, workspace: workspace)
            if let warning { throw Failure.invalid("\(error.localizedDescription)；\(warning)") }
            throw error
        }
    }

    private func attach(image: URL, at mount: URL) async throws -> URL {
        // hdiutil may reuse an existing attachment. Prefer reading that volume
        // explicitly, without acquiring any right to detach the user's mount.
        let existing = try? await existingMount(for: image)
        try Task.checkCancellation()
        if let existing { return existing }
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        let output = try await runner([
            "attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", mount.path
        ], 120)
        let volumes = try Self.mountPaths(in: Self.propertyList(from: output))
        if volumes.contains(where: { Self.samePath($0, mount) }), isMounted(mount) { return mount }
        let returnedMounts = volumes.filter(isMounted)
        guard returnedMounts.count == 1 else { throw Failure.invalid(L10n.text("无法确认镜像挂载目录")) }
        // The returned path may belong to an already mounted volume. It is not
        // added to ownedMounts and will never be passed to hdiutil detach.
        return returnedMounts[0]
    }

    /// The archive remains mounted only while the caller copies its assets.
    func withReadOnlyDiskImage<T: Sendable>(_ image: URL, perform: @Sendable (URL) async throws -> T) async throws -> T {
        let workspace = temporaryDirectory.appendingPathComponent("MiPlay-Image-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let mount = workspace.appendingPathComponent("volume", isDirectory: true)
        let result: T
        do {
            let volume = try await attach(image: image, at: mount)
            var metadata = statfs()
            guard statfs(volume.path, &metadata) == 0, metadata.f_flags & UInt32(MNT_RDONLY) != 0 else {
                throw Failure.invalid(L10n.text("无法确认镜像挂载目录"))
            }
            try Task.checkCancellation()
            result = try await perform(volume)
        } catch {
            if let warning = await cleanup(mounts: [mount], workspace: workspace) {
                throw Failure.invalid("\(error.localizedDescription)；\(warning)")
            }
            throw error
        }
        if let warning = await cleanup(mounts: [mount], workspace: workspace) { throw Failure.invalid(warning) }
        return result
    }

    private func existingMount(for image: URL) async throws -> URL? {
        let output = try await runner(["info", "-plist"], 15)
        let plist = try Self.propertyList(from: output)
        guard let images = plist["images"] as? [[String: Any]] else { return nil }
        var candidates: [URL] = []
        for entry in images {
            guard let path = entry["image-path"] as? String,
                  Self.samePath(URL(fileURLWithPath: path), image) else { continue }
            candidates += try Self.mountPaths(in: entry).filter(isMounted)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Cleanup must run even if the importing task was cancelled. It detaches
    /// by our random mount path only, after statfs confirms an exact mount.
    private func cleanup(mounts: [URL], workspace: URL) async -> String? {
        let runner = runner, isMounted = isMounted
        return await Task.detached {
            var failures: [String] = []
            for mount in mounts.reversed() where isMounted(mount) {
                do { _ = try await runner(["detach", mount.path], 15) }
                catch { failures.append(mount.path) }
            }
            if mounts.contains(where: isMounted) {
                return L10n.text("临时镜像尚未卸载，请稍后在访达中推出；临时目录：%@", String(describing: workspace.path))
            }
            try? FileManager.default.removeItem(at: workspace)
            return failures.isEmpty ? nil : L10n.text("临时镜像已退出，但卸载命令报告异常。")
        }.value
    }

    /// New macOS versions may print hdiutil deprecation warnings alongside the
    /// XML. Parse the plist document, not the entire merged stdout/stderr text.
    nonisolated static func propertyList(from output: String) throws -> [String: Any] {
        guard let start = output.range(of: "<?xml")?.lowerBound ?? output.range(of: "<plist")?.lowerBound,
              let end = output.range(of: "</plist>", range: start..<output.endIndex)?.upperBound,
              let plist = try PropertyListSerialization.propertyList(from: Data(output[start..<end].utf8), format: nil) as? [String: Any] else {
            throw Failure.invalid(L10n.text("磁盘工具未返回有效的挂载信息"))
        }
        return plist
    }

    nonisolated private static func mountPaths(in plist: [String: Any]) throws -> [URL] {
        guard let entities = plist["system-entities"] as? [[String: Any]] else { return [] }
        return entities.compactMap { entry in
            guard let path = entry["mount-point"] as? String, path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    nonisolated private static func nestedEvaluationImages(in root: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var candidates = children
        for child in children.prefix(128) {
            let values = try child.resourceValues(forKeys: keys)
            if values.isDirectory == true, values.isSymbolicLink != true {
                candidates += try FileManager.default.contentsOfDirectory(at: child, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            }
        }
        return try candidates.filter { candidate in
            guard candidate.pathExtension.lowercased() == "dmg",
                  candidate.lastPathComponent.lowercased().hasPrefix("evaluation environment for windows games") else { return false }
            let values = try candidate.resourceValues(forKeys: keys)
            return values.isRegularFile == true && values.isSymbolicLink != true
        }.sorted { $0.path < $1.path }
    }

    nonisolated private static func samePath(_ left: URL, _ right: URL) -> Bool {
        left.standardizedFileURL.resolvingSymlinksInPath() == right.standardizedFileURL.resolvingSymlinksInPath()
    }

    nonisolated static func isMountPoint(_ url: URL) -> Bool {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return false }
        let actualPath = withUnsafeBytes(of: info.f_mntonname) { bytes in
            String(cString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
        return samePath(URL(fileURLWithPath: actualPath, isDirectory: true), url)
    }
}
