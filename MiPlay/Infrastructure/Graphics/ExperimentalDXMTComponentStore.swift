import CryptoKit
import Darwin
import Foundation

/// The ARM64 experiment has its own immutable store and one pinned YAAGL build.
/// It deliberately does not read or write the stable graphics selection.
actor ExperimentalDXMTComponentStore {
    nonisolated struct Component: Sendable, Equatable {
        let id: String
        let displayName: String
        let directoryURL: URL
        fileprivate init(directoryURL: URL) {
            id = ExperimentalDXMTComponentStore.commit
            displayName = "DXMT ARM64X · \(id.prefix(7))"
            self.directoryURL = directoryURL
        }
    }

    nonisolated enum Failure: Error, LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let reason): return "ARM64 DXMT：\(reason)" }
        }
    }

    nonisolated struct Entry: Codable, Equatable, Sendable {
        let path: String
        let sha256: String
        let size: Int
    }
    nonisolated struct Manifest: Codable, Equatable, Sendable {
        let schema: Int
        let sourceURL: String
        let archiveSHA256: String
        let commit: String
        let layout: String
        let entries: [Entry]
    }

    nonisolated static let commit = "654f547ffab4e0c395ee368aad52bb4586b04576"
    nonisolated static let archiveSHA256 = "fbc0721fb72ebafd2bad0dbdd3d13a52056fd10c4a9a699cee2689363823255b"
    nonisolated static let archiveSize = 32_603_639
    nonisolated static let sourceURL = URL(string: "https://github.com/yaagl/anime-game-wine/releases/download/dxmt-654f547/dxmt-654f547ffab4e0c395ee368aad52bb4586b04576.zip")!
    nonisolated static let entries: [Entry] = [
        Entry(path: "aarch64-windows/d3d10core.dll", sha256: "bd0e09ef3e103d7c09f23f4472612e212652bacb51ec5a25a1532e8cf6671b67", size: 1_101_824),
        Entry(path: "aarch64-windows/d3d11.dll", sha256: "6e1aa3f801eb669d0406a69f3dfef7d8b480c3cb84b82e6e970f7dec7138ffdf", size: 5_009_408),
        Entry(path: "aarch64-windows/dxgi.dll", sha256: "86150d17a9143218239efb46a44d77c550a44420f50be60fe2df1972b20b5787", size: 1_392_640),
        Entry(path: "aarch64-windows/winemetal.dll", sha256: "a564e9f98b26d4aa3fd810a862573e7466d8a416ea4bccc1ed8da699c6ebb6a2", size: 106_496),
        Entry(path: "aarch64-windows/nvapi64.dll", sha256: "4895cdc9a8e5ba679b7db5091467af13980eb1bf24085afa1476e7b93e159ec7", size: 1_409_024),
        Entry(path: "aarch64-windows/nvngx.dll", sha256: "e87dc6f2263d743fff9a328c24f10eacc652130ccd2e592235f4f3cca281238d", size: 1_179_648),
        Entry(path: "aarch64-unix/winemetal.so", sha256: "50cdbe0365e701b5b62e0b997516bb568b69b9565408085445b7cb0b6a6fcfff", size: 29_433_040),
    ]
    nonisolated static var manifest: Manifest {
        Manifest(schema: 1, sourceURL: sourceURL.absoluteString, archiveSHA256: archiveSHA256,
                 commit: commit, layout: "aarch64-windows-arm64x+aarch64-unix-arm64", entries: entries)
    }
    nonisolated let rootURL: URL

    init(supportDirectory: URL) {
        rootURL = supportDirectory.resolvingSymlinksInPath().appendingPathComponent("Experimental/Wine1122ARM64/Graphics/DXMT", isDirectory: true)
    }

    /// A local source is useful for offline verification; exact publisher-pinned
    /// file hashes are still mandatory. No arbitrary ARM64 import is accepted.
    func prepareDXMT(sourceDirectory: URL? = nil, archiveURL: URL? = nil) async throws -> Component {
        guard sourceDirectory == nil || archiveURL == nil else { throw Failure.invalid("只能选择一个离线来源") }
        let fm = FileManager.default
        let final = rootURL.appendingPathComponent(Self.commit, isDirectory: true)
        if Self.exists(final) { return try Self.validatedComponent(at: final) }
        let work = fm.temporaryDirectory.appendingPathComponent("MiPlay-ARM64-DXMT-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        let source: URL
        if let sourceDirectory { source = sourceDirectory }
        else { source = try await downloadAndExtract(in: work, archiveURL: archiveURL) }
        try Self.validateFiles(in: source)
        let staging = work.appendingPathComponent("component", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        for entry in Self.entries {
            try Task.checkCancellation()
            let output = staging.appendingPathComponent(entry.path)
            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source.appendingPathComponent(entry.path), to: output)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Self.manifest).write(to: staging.appendingPathComponent("component.json"), options: .atomic)
        // Preserve the upstream linker signature. Never re-sign or strip it.
        _ = try await ProcessManager().launchAndWait(executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--strict", staging.appendingPathComponent("aarch64-unix/winemetal.so").path], timeout: 30)
        try Self.createRealDirectory(rootURL)
        try Task.checkCancellation()
        if !Self.exists(final) {
            do { try fm.moveItem(at: staging, to: final) }
            catch { if !Self.exists(final) { throw error } }
        }
        return try Self.validatedComponent(at: final)
    }

    private func downloadAndExtract(in work: URL, archiveURL: URL?) async throws -> URL {
        let download: URL
        if let archiveURL { download = archiveURL }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 600
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (file, response) = try await session.download(from: Self.sourceURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let final = response.url, final.scheme == "https",
                  ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(final.host ?? "") else {
                try? FileManager.default.removeItem(at: file)
                throw Failure.invalid("上游下载响应无效")
            }
            download = file
        }
        defer { if archiveURL == nil { try? FileManager.default.removeItem(at: download) } }
        let data = try Self.regularData(download, maximumSize: Self.archiveSize)
        guard data.count == Self.archiveSize, Self.digest(data) == Self.archiveSHA256 else {
            throw Failure.invalid("发布包大小或 SHA-256 不符")
        }
        let archive = work.appendingPathComponent("dxmt.zip")
        try FileManager.default.copyItem(at: download, to: archive)
        let process = ProcessManager()
        let tarName = "dxmt-\(Self.commit).tar.gz"
        let listing = try await process.launchAndWait(executablePath: "/usr/bin/unzip", arguments: ["-Z1", archive.path], timeout: 30)
        guard listing.trimmingCharacters(in: .whitespacesAndNewlines) == tarName else { throw Failure.invalid("ZIP 内容不符合固定构建") }
        _ = try await process.launchAndWait(executablePath: "/usr/bin/unzip", arguments: ["-j", archive.path, tarName, "-d", work.path], timeout: 60)
        let tar = work.appendingPathComponent(tarName)
        let tarListing = try await process.launchAndWait(executablePath: "/usr/bin/tar", arguments: ["--numeric-owner", "-tvf", tar.path], timeout: 60)
        let contents = try DXMTReleaseArchive.entries(from: tarListing)
        let members = Self.entries.map { Self.commit + "/" + $0.path }
        guard zip(Self.entries, members).allSatisfy({ entry, path in
            contents.contains { $0.path == path && $0.regular && $0.size == Int64(entry.size) }
        }) else { throw Failure.invalid("归档缺少完整 ARM64X 组件") }
        let extracted = work.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
        _ = try await process.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--no-same-owner", "--no-same-permissions", "-xf", tar.path, "-C", extracted.path, "--"] + members, timeout: 120)
        return extracted.appendingPathComponent(Self.commit, isDirectory: true)
    }

    nonisolated static func validate(_ component: Component) throws {
        guard component.id == commit else { throw Failure.invalid("组件构建不受支持") }
        _ = try validatedComponent(at: component.directoryURL)
    }

    nonisolated private static func validatedComponent(at directory: URL) throws -> Component {
        let data = try regularData(directory.appendingPathComponent("component.json"), maximumSize: 32_768)
        guard try JSONDecoder().decode(Manifest.self, from: data) == manifest else { throw Failure.invalid("组件清单不符") }
        try validateFiles(in: directory)
        return Component(directoryURL: directory)
    }

    nonisolated private static func validateFiles(in root: URL) throws {
        for directory in [root, root.appendingPathComponent("aarch64-windows"), root.appendingPathComponent("aarch64-unix")] { try requireRealDirectory(directory) }
        for entry in entries {
            let data = try regularData(root.appendingPathComponent(entry.path), maximumSize: entry.size)
            guard data.count == entry.size, digest(data) == entry.sha256 else { throw Failure.invalid("\(entry.path) 校验失败；不能使用稳定版 x64 组件") }
            if entry.path.hasSuffix(".dll") { try requireARM64X(data) }
            else {
                guard data.count >= 32, read(data, at: 0, count: 4) == 0xfeedfacf,
                      read(data, at: 4, count: 4) == 0x0100000c, read(data, at: 12, count: 4) == 6 else {
                    throw Failure.invalid("winemetal 必须是 ARM64 Mach-O 动态库")
                }
            }
        }
    }

    /// LLVM's ARM64X build uses AMD64 in the outer PE header. The CHPE metadata
    /// and ARM64X sections distinguish it from an ordinary x86_64 frontend.
    nonisolated private static func requireARM64X(_ data: Data) throws {
        guard data.count >= 64, data.starts(with: [0x4d, 0x5a]) else { throw Failure.invalid("PE 头无效") }
        let pe = Int(read(data, at: 60, count: 4))
        guard pe >= 64, pe <= data.count - 264, read(data, at: pe, count: 4) == 0x4550,
              read(data, at: pe + 4, count: 2) == 0x8664, read(data, at: pe + 24, count: 2) == 0x20b else { throw Failure.invalid("ARM64X PE 头无效") }
        let count = Int(read(data, at: pe + 6, count: 2)), optionalSize = Int(read(data, at: pe + 20, count: 2))
        let sections = pe + 24 + optionalSize
        guard count > 0, count <= 96, sections <= data.count - count * 40 else { throw Failure.invalid("PE 节表无效") }
        let loadRVA = read(data, at: pe + 24 + 112 + 80, count: 4)
        var hasARM64X = false, hasThunks = false, metadata = false
        for index in 0..<count {
            let offset = sections + index * 40
            let name = String(bytes: data[offset..<offset + 8].prefix(while: { $0 != 0 }), encoding: .utf8)
            hasARM64X = hasARM64X || name == ".a64xrm"
            hasThunks = hasThunks || name == ".hexpthk"
            let rva = read(data, at: offset + 12, count: 4), size = read(data, at: offset + 16, count: 4)
            let raw = read(data, at: offset + 20, count: 4)
            if loadRVA >= rva, loadRVA - rva < size {
                let config = raw + loadRVA - rva
                if config <= UInt64(data.count - 208) {
                    metadata = read(data, at: Int(config), count: 4) >= 208 && read(data, at: Int(config) + 200, count: 8) != 0
                }
            }
        }
        guard hasARM64X, hasThunks, metadata else { throw Failure.invalid("普通 x64 DLL 不能用于 ARM64X runtime") }
    }

    nonisolated static func regularData(_ url: URL, maximumSize: Int) throws -> Data {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= maximumSize else { throw Failure.invalid("\(url.lastPathComponent) 缺失、链接或体积异常") }
        return try Data(contentsOf: url)
    }
    nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    nonisolated static func exists(_ url: URL) -> Bool { var info = stat(); return lstat(url.path, &info) == 0 }
    nonisolated static func requireRealDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalid("\(url.lastPathComponent) 不是普通目录") }
    }
    nonisolated static func createRealDirectory(_ url: URL) throws {
        if !exists(url) {
            let parent = url.deletingLastPathComponent()
            if parent != url { try createRealDirectory(parent) }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        try requireRealDirectory(url)
    }
    nonisolated private static func read(_ data: Data, at offset: Int, count: Int) -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<count { result |= UInt64(data[offset + index]) << (index * 8) }
        return result
    }
}
