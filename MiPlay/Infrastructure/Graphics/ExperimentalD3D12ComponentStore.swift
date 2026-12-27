import CryptoKit
import Darwin
import Foundation

/// The experimental Wine runtime uses an immutable pair from one VKD3D release.
/// A damaged snapshot must never become the source of a DX12 deployment.
actor ExperimentalD3D12ComponentStore {
    nonisolated struct Component: Equatable, Sendable {
        let id = ExperimentalD3D12ComponentStore.componentID
        let displayName = "VKD3D-Proton 6.0 · MoltenVK"
        let directoryURL: URL

        fileprivate init(directoryURL: URL) { self.directoryURL = directoryURL }
    }

    nonisolated enum Failure: Error, LocalizedError, Sendable {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let detail): return L10n.text("VKD3D 实验组件无效：%@", detail)
            }
        }
    }

    nonisolated private struct Entry: Codable, Equatable, Sendable {
        let member: String
        let path: String
        let size: Int
        let sha256: String

        init(_ member: String, _ path: String, _ size: Int, _ sha256: String) {
            self.member = member
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    nonisolated private struct Asset: Codable, Equatable, Sendable {
        let name: String
        let sourceURL: URL
        let archiveRoot: String
        let size: Int
        let tarSize: Int
        let sha256: String
        let entries: [Entry]

        init(root: String, size: Int, tarSize: Int, sha256: String, entries: [Entry]) {
            name = root + ".tar.zst"
            sourceURL = URL(string: "https://github.com/metalsharp/VKD3D-Proton-MacOS/releases/download/v6.0/" + name)!
            archiveRoot = root
            self.size = size
            self.tarSize = tarSize
            self.sha256 = sha256
            self.entries = entries
        }
    }

    nonisolated private struct Manifest: Codable, Equatable, Sendable {
        let schema: Int
        let id: String
        let assets: [Asset]
        let aliases: [String: String]
    }

    nonisolated static let componentID = "vkd3d-proton-v6.0-arm64-moltenvk-v6.0"
    nonisolated private static let vkd3d = Asset(
        root: "vkd3d-proton-v6.0-arm64", size: 5_512_171, tarSize: 28_160_000,
        sha256: "ba78fe200fd800ba9385b11b9d7c403a515429625d8278b19eaa7457d1326311", entries: [
            Entry("aarch64-windows/d3d12.dll", "aarch64-windows/d3d12.dll", 847_872, "b3f2a4ef81aaf77f383aae0dbfb0aa93b43ae2bef35f99781d002e701cb4e4d9"),
            Entry("aarch64-windows/d3d12core.dll", "aarch64-windows/d3d12core.dll", 12_193_792, "0f634217720af397c1daf76fe00b5ff8ea61ef7908fb94f7ba5e103e4f2a65f2"),
            Entry("x86_64-windows/dxgi.dll", "x86_64-windows/dxgi.dll", 4_833_280, "df103dff6cd219477e6d60c39a3c1fa32110697c687497ad463443af124d4f95"),
            Entry("x86_64-windows/d3d11.dll", "x86_64-windows/d3d11.dll", 7_561_216, "5d51439b7c1a44efd55eb11bc1cc6d2a76ef12e34c21590474f099067de0a4b0"),
            Entry("x86_64-windows/d3d10core.dll", "x86_64-windows/d3d10core.dll", 503_808, "6068259a179567c38326aedea200475a3b709b1a5cda6b621bd96ee1c17872d4"),
            Entry("vkd3d.conf", "config/vkd3d.conf", 589, "5c8a70c4dc71d3faed658df8df97f83526339bef41a95ee72c485f1b7d547395"),
            Entry("dxvk.conf", "config/dxvk.conf", 626, "606935a6880bffa98920c88a3c5406f01a0109babb9e618c2156cf9a61c3750d"),
        ])
    nonisolated private static let moltenVK = Asset(
        root: "moltenvk-v6.0-universal", size: 17_863_743, tarSize: 78_909_440,
        sha256: "b9b1fe1bcea6f1005e9856473ee755afca2c343d8148cb1bf6e06006bccfc5eb", entries: [
            Entry("libMoltenVK.dylib", "moltenvk/libMoltenVK.dylib", 15_392_368, "522d88a8e0c6983a7404f8ec75669c16685cee0c0329620bb64d3547e56e4847"),
            Entry("libmetalirconverter.dylib", "moltenvk/libmetalirconverter.dylib", 60_073_520, "a41296b0da21704678511a6e7fdf8aeae1cb732391eaa001e7433cfebee79f8a"),
            Entry("libdxbcconverter.dylib", "moltenvk/libdxbcconverter.dylib", 3_297_376, "09d4ffd7d65b365a19293635ec07de9d715d170ff10ecf4ad1516a2f3d27b6ad"),
            Entry("MoltenVK_icd.json", "moltenvk/MoltenVK_icd.json", 179, "578ff08cd0d8734619357541771a5abc9c3470ca300030219a971a9e9dbbe466"),
        ])
    nonisolated private static let manifestName = "component.json"
    nonisolated private static let manifest = Manifest(schema: 1, id: componentID, assets: [vkd3d, moltenVK], aliases: [
        "moltenvk/libvulkan.dylib": "libMoltenVK.dylib",
        "moltenvk/libvulkan.1.dylib": "libMoltenVK.dylib",
    ])

    nonisolated let rootURL: URL

    init(supportDirectory: URL) {
        rootURL = Self.canonicalSupport(supportDirectory.standardizedFileURL)
            .appendingPathComponent("Experimental/Wine1122ARM64/Graphics/VKD3D", isDirectory: true)
    }

    private var finalDirectory: URL { rootURL.appendingPathComponent(Self.componentID, isDirectory: true) }

    func installedComponent() throws -> Component? {
        try Task.checkCancellation()
        guard try Self.directoryPresent(finalDirectory) else { return nil }
        let component = Component(directoryURL: finalDirectory)
        try Self.validate(component)
        return component
    }

    /// An optional pair of local archives supports offline provisioning of exactly
    /// the same build. A canceled or failed install has no published snapshot.
    func prepareVKD3D(vkd3dArchiveURL: URL? = nil, moltenVKArchiveURL: URL? = nil) async throws -> Component {
        guard (vkd3dArchiveURL == nil) == (moltenVKArchiveURL == nil) else {
            throw Failure.invalid(L10n.text("请同时提供 VKD3D-Proton 和 MoltenVK 发布包"))
        }
        if let installed = try installedComponent() { return installed }

        try Self.requireDirectory(rootURL, create: true)
        let lock = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Failure.invalid(L10n.text("无法访问组件目录")) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.invalid(L10n.text("组件正在准备，请稍后重试")) }
        if let installed = try installedComponent() { return installed }

        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: rootURL.path) where name.hasPrefix(".staging-") {
            if UUID(uuidString: String(name.dropFirst(".staging-".count))) != nil {
                try fm.removeItem(at: rootURL.appendingPathComponent(name))
            }
        }
        let work = rootURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let snapshot = work.appendingPathComponent("component", isDirectory: true)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for (asset, archive) in [(Self.vkd3d, vkd3dArchiveURL), (Self.moltenVK, moltenVKArchiveURL)] {
            try await stage(asset, offlineArchive: archive, in: work, snapshot: snapshot)
        }

        for (path, target) in Self.manifest.aliases {
            try fm.createSymbolicLink(atPath: snapshot.appendingPathComponent(path).path, withDestinationPath: target)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Self.manifest).write(to: snapshot.appendingPathComponent(Self.manifestName), options: .atomic)
        try Self.verifySnapshot(snapshot)
        let libraries = Self.moltenVK.entries.filter { $0.path.hasSuffix(".dylib") }
        _ = try await ProcessManager().launchAndWait(executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--strict"] + libraries.map { snapshot.appendingPathComponent($0.path).path }, timeout: 30)

        try Task.checkCancellation()
        // Staging is on the same volume as the final directory. The lock covers
        // recheck, extraction and the single publication rename.
        try fm.moveItem(at: snapshot, to: finalDirectory)
        return Component(directoryURL: finalDirectory)
    }

    private func stage(_ asset: Asset, offlineArchive: URL?, in work: URL, snapshot: URL) async throws {
        try Task.checkCancellation()
        let archive = work.appendingPathComponent(asset.archiveRoot + ".tar")
        let compressed: Data
        if let offlineArchive { compressed = try Self.verifiedArchive(offlineArchive, asset: asset) }
        else { compressed = try await download(asset) }
        try Self.expandArchive(compressed, asset: asset, to: archive)
        let processor = ProcessManager()
        let listing = try await processor.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--numeric-owner", "-tvf", archive.path], timeout: 30)
        let contents = try DXMTReleaseArchive.entries(from: listing)
        let members = asset.entries.map { asset.archiveRoot + "/" + $0.member }
        guard zip(asset.entries, members).allSatisfy({ entry, name in
            contents.contains { $0.regular && $0.path == name && $0.size == Int64(entry.size) }
        }) else { throw Failure.invalid(L10n.text("发布包内容与固定版本不符")) }

        let fm = FileManager.default
        let extracted = work.appendingPathComponent(asset.archiveRoot, isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Task.checkCancellation()
        _ = try await processor.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--no-same-owner", "--no-same-permissions", "-xf", archive.path,
                        "-C", extracted.path, "--strip-components", "1", "--"] + members, timeout: 60)
        for entry in asset.entries {
            try Task.checkCancellation()
            let destination = snapshot.appendingPathComponent(entry.path)
            try Self.requireDirectory(destination.deletingLastPathComponent(), create: true)
            try fm.moveItem(at: extracted.appendingPathComponent(entry.member), to: destination)
        }
        try fm.removeItem(at: extracted)
        try fm.removeItem(at: archive)
    }

    private func download(_ asset: Asset) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let delegate = DownloadDelegate(url: asset.sourceURL, maximumSize: Int64(asset.size))
        let result: (URL, URLResponse)
        do {
            result = try await session.download(for: URLRequest(url: asset.sourceURL), delegate: delegate)
        } catch {
            if delegate.limitExceeded { throw Failure.invalid(L10n.text("下载大小超过固定发布包的大小")) }
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
        let (file, response) = result
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let final = http.url, delegate.isAllowed(final),
              http.expectedContentLength < 0 || http.expectedContentLength == Int64(asset.size) else {
            throw Failure.invalid(L10n.text("发布包下载响应无效"))
        }
        return try Self.verifiedArchive(file, asset: asset)
    }

    nonisolated static func validate(_ component: Component) throws {
        guard component.id == componentID, component.directoryURL.lastPathComponent == componentID else {
            throw Failure.invalid(L10n.text("组件清单或目录内容不符"))
        }
        try verifySnapshot(component.directoryURL)
    }

    nonisolated private static func verifySnapshot(_ root: URL) throws {
        try Task.checkCancellation()
        try requireDirectory(root)
        let entries = manifest.assets.flatMap(\.entries)
        let paths = entries.map(\.path) + Array(manifest.aliases.keys)
        let groups = Dictionary(grouping: paths) { $0.split(separator: "/")[0] }
        let fm = FileManager.default
        let expectedRoot = Set(groups.keys.map(String.init) + [manifestName])
        guard Set(try fm.contentsOfDirectory(atPath: root.path)) == expectedRoot else {
            throw Failure.invalid(L10n.text("组件清单或目录内容不符"))
        }
        let maximumManifestSize = 16_384
        let data = try withRegularFile(root.appendingPathComponent(manifestName), exactSize: nil, maxSize: maximumManifestSize, privateFile: true) { reader in
            try reader.read(upToCount: maximumManifestSize + 1) ?? Data()
        }
        guard data.count <= maximumManifestSize,
              (try? JSONDecoder().decode(Manifest.self, from: data)) == manifest else {
            throw Failure.invalid(L10n.text("组件清单或目录内容不符"))
        }
        for (name, paths) in groups {
            let directory = root.appendingPathComponent(String(name))
            try requireDirectory(directory)
            let expected = Set(paths.map { String($0.split(separator: "/")[1]) })
            guard Set(try fm.contentsOfDirectory(atPath: directory.path)) == expected else {
                throw Failure.invalid(L10n.text("组件清单或目录内容不符"))
            }
        }
        for entry in entries {
            let file = root.appendingPathComponent(entry.path)
            let digest = try verifiedDigest(file, size: entry.size, privateFile: true)
            guard digest == entry.sha256 else { throw Failure.invalid(L10n.text("SHA-256 校验失败：%@", entry.path)) }
        }
        for (path, target) in manifest.aliases {
            guard (try? fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent(path).path)) == target else {
                throw Failure.invalid(L10n.text("Vulkan 动态库链接不符"))
            }
        }
    }

    nonisolated private static func verifiedArchive(_ source: URL, asset: Asset) throws -> Data {
        let data = try withRegularFile(source, exactSize: asset.size, maxSize: asset.size, privateFile: false) { reader in
            try reader.read(upToCount: asset.size + 1) ?? Data()
        }
        try Task.checkCancellation()
        guard data.count == asset.size, hexDigest(SHA256.hash(data: data)) == asset.sha256 else {
            throw Failure.invalid(L10n.text("SHA-256 校验失败：%@", asset.name))
        }
        return data
    }

    nonisolated private static func expandArchive(_ data: Data, asset: Asset, to archive: URL) throws {
        try Task.checkCancellation()
        // Apple's tar relies on an external zstd program. Use MiPlay's linked
        // decoder so this path also works from Finder with a system-only PATH.
        guard let decompressed = try? SophonZstd.decompress(data, expectedSize: asset.tarSize, limit: 80 * 1024 * 1024) else {
            throw Failure.invalid(L10n.text("发布包内容与固定版本不符"))
        }
        try Task.checkCancellation()
        try decompressed.write(to: archive)
    }

    nonisolated private static func verifiedDigest(_ file: URL, size: Int, privateFile: Bool) throws -> String {
        try withRegularFile(file, exactSize: size, maxSize: size, privateFile: privateFile) { reader in
            var digest = SHA256()
            var remaining = size
            while let chunk = try reader.read(upToCount: min(remaining + 1, 1_048_576)), !chunk.isEmpty {
                try Task.checkCancellation()
                remaining -= chunk.count
                guard remaining >= 0 else { throw invalidFileSize(file) }
                digest.update(data: chunk)
            }
            guard remaining == 0 else { throw invalidFileSize(file) }
            return hexDigest(digest.finalize())
        }
    }

    nonisolated private static func hexDigest(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func withRegularFile<T>(
        _ file: URL, exactSize: Int?, maxSize: Int, privateFile: Bool, _ read: (FileHandle) throws -> T
    ) throws -> T {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.invalid(L10n.text("文件缺失或无法安全打开：%@", file.lastPathComponent)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_size >= 0, value.st_size <= maxSize,
              exactSize.map({ $0 == value.st_size }) ?? true,
              !privateFile || (value.st_uid == getuid() && value.st_nlink == 1) else {
            throw invalidFileSize(file)
        }
        return try read(handle)
    }

    nonisolated private static func directoryPresent(_ url: URL) throws -> Bool {
        var value = stat()
        if lstat(url.path, &value) < 0 {
            guard errno == ENOENT else { throw Failure.invalid(L10n.text("无法访问组件目录")) }
            return false
        }
        guard value.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalid(L10n.text("组件路径指向链接或非目录文件")) }
        return true
    }

    /// Application Support may be on a volume alias. Resolve that authorized
    /// root even if the app's directory has not been created yet.
    nonisolated private static func canonicalSupport(_ url: URL) -> URL {
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        }
        guard errno == ENOENT else { return url }
        let parent = url.deletingLastPathComponent()
        guard parent.path != url.path else { return url }
        return canonicalSupport(parent).appendingPathComponent(url.lastPathComponent, isDirectory: true)
    }

    nonisolated private static func requireDirectory(_ url: URL, create: Bool = false) throws {
        let parent = url.deletingLastPathComponent()
        if parent.path != url.path { try requireDirectory(parent, create: create) }
        if try directoryPresent(url) { return }
        guard create, mkdir(url.path, 0o700) == 0 || errno == EEXIST,
              try directoryPresent(url) else { throw Failure.invalid(L10n.text("无法访问组件目录")) }
    }

    nonisolated private static func invalidFileSize(_ file: URL) -> Failure {
        .invalid(L10n.text("文件类型或大小不符：%@", file.lastPathComponent))
    }

    nonisolated private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let url: URL
        private let maximumSize: Int64
        private let limit = NSLock()
        private var exceeded = false

        var limitExceeded: Bool { limit.withLock { exceeded } }

        init(url: URL, maximumSize: Int64) {
            self.url = url
            self.maximumSize = maximumSize
        }

        func isAllowed(_ candidate: URL) -> Bool {
            guard candidate.scheme == "https", candidate.port == nil, candidate.user == nil, candidate.password == nil else { return false }
            return candidate == url || ["release-assets.githubusercontent.com", "objects.githubusercontent.com", "github-releases.githubusercontent.com"]
                .contains(candidate.host?.lowercased() ?? "")
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(isAllowed) == true ? request : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard totalBytesWritten > maximumSize || totalBytesExpectedToWrite > maximumSize else { return }
            limit.withLock { exceeded = true }
            downloadTask.cancel()
        }
    }
}

