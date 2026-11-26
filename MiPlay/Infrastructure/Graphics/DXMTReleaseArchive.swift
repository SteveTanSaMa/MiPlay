import Foundation

/// The official builtin archive contains both Windows architectures. Extract
/// only the known x86_64 component files; never execute its scripts or install
/// the archive directly into a runtime. Reject links and special files before
/// extraction, in addition to the component store's binary/manifest checks.
nonisolated enum DXMTReleaseArchive {
    struct Entry: Equatable, Sendable {
        let path: String
        let regular: Bool
        let size: Int64
    }

    static func entries(from listing: String) throws -> [Entry] {
        let lines = listing.split(whereSeparator: \.isNewline)
        guard !lines.isEmpty, lines.count <= 2_000 else { throw DXMTReleaseFailure.invalid(L10n.text("组件归档为空或条目过多")) }
        var result: [Entry] = []
        var paths = Set<String>()
        var total: Int64 = 0
        for line in lines {
            let fields = line.split(maxSplits: 8, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 9, let kind = fields[0].first, kind == "-" || kind == "d",
                  let size = Int64(fields[4]), size >= 0, size <= 256 * 1024 * 1024 else {
                throw DXMTReleaseFailure.invalid(L10n.text("组件归档包含链接、特殊文件或无效条目"))
            }
            let original = String(fields[8])
            var path = original.hasPrefix("./") ? String(original.dropFirst(2)) : original
            if path.hasSuffix("/") { path.removeLast() }
            if path.isEmpty, kind == "d" { continue }
            guard !path.isEmpty, !path.hasPrefix("/"), path.count <= 240,
                  path.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 47, 95].contains($0) }),
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  paths.insert(path).inserted else { throw DXMTReleaseFailure.invalid(L10n.text("组件归档路径无效或重复")) }
            total += size
            guard total <= 512 * 1024 * 1024 else { throw DXMTReleaseFailure.invalid(L10n.text("组件归档展开体积过大")) }
            result.append(Entry(path: original, regular: kind == "-", size: size))
        }
        return result
    }

    /// Match one coherent package root, not unrelated files scattered through
    /// an archive. The returned map retains the exact tar member name.
    static func componentMembers(in entries: [Entry]) throws -> [String: String] {
        let files = entries.filter(\.regular)
        let requiredWindows = ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "winemetal.dll"]
        let optionalWindows = ["nvapi64.dll", "nvngx.dll"]
        var packages: [[String: String]] = []
        for entry in files where entry.path.hasSuffix("/x86_64-windows/d3d11.dll") || entry.path == "x86_64-windows/d3d11.dll" {
            let root = String(entry.path.dropLast("x86_64-windows/d3d11.dll".count))
            var members: [String: String] = [:]
            for name in requiredWindows + optionalWindows {
                let path = root + "x86_64-windows/" + name
                if files.contains(where: { $0.path == path }) { members[name] = path }
            }
            let unix = root + "x86_64-unix/winemetal.so"
            if files.contains(where: { $0.path == unix }) { members["winemetal.so"] = unix }
            guard requiredWindows.allSatisfy({ members[$0] != nil }), members["winemetal.so"] != nil else { continue }
            let nvCount = optionalWindows.filter { members[$0] != nil }.count
            guard nvCount == 0 || nvCount == 2 else { throw DXMTReleaseFailure.invalid(L10n.text("发布包中的 NV 扩展不完整")) }
            for name in ["LICENSE", "LICENSE.txt", "LICENSE.md", "COPYING"] {
                let path = root + name
                if files.contains(where: { $0.path == path }) { members[name] = path }
            }
            packages.append(members)
        }
        guard packages.count == 1, let package = packages.first else {
            throw DXMTReleaseFailure.invalid(L10n.text("发布包中未找到唯一且完整的 x86_64 DXMT 组件"))
        }
        return package
    }

    static func prepare(archive: URL, in work: URL, tag: String) async throws -> URL {
        try Task.checkCancellation()
        let process = ProcessManager()
        let listing = try await process.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--numeric-owner", "-tvf", archive.path], timeout: 60)
        let members = try componentMembers(in: entries(from: listing))
        try Task.checkCancellation()
        let extracted = work.appendingPathComponent("unpacked", isDirectory: true)
        let flat = work.appendingPathComponent("component", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false)
        try fm.createDirectory(at: flat, withIntermediateDirectories: false)
        _ = try await process.launchAndWait(executablePath: "/usr/bin/tar",
            arguments: ["--no-same-owner", "--no-same-permissions", "-xf", archive.path, "-C", extracted.path, "--"] + members.values.sorted(),
            timeout: 120)
        try Task.checkCancellation()
        for (name, member) in members {
            let source = extracted.appendingPathComponent(member)
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  source.resolvingSymlinksInPath().path.hasPrefix(extracted.resolvingSymlinksInPath().path + "/") else {
                throw DXMTReleaseFailure.invalid(L10n.text("解压后的组件文件越界或不是普通文件"))
            }
            try fm.copyItem(at: source, to: flat.appendingPathComponent(name))
        }
        // The upstream builtin archive currently has no VERSION file. This
        // metadata is generated only in staging, and is hashed by the store.
        try Data(tag.utf8).write(to: flat.appendingPathComponent("VERSION"), options: .atomic)
        return flat
    }
}
