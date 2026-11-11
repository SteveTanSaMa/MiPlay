import Foundation
import CryptoKit
import Darwin

/// Filesystem transactions for private Wine environments. Every regular file is
/// cloned (APFS copy-on-write) or copied; no hard links are ever introduced.
nonisolated enum WineGameEnvironmentStorage {
    static let preparedMarkerName = ".miplay-game-runtime-ready"
    struct Selection: Codable { let generation: String }
    struct Manifest: Codable {
        let schema: Int
        let gameID: String
        let tag: String
        let sourceFingerprint: String
        // Older manifests stored a metadata fingerprint and lack this stamp.
        let sourceStamp: String?
        let wineSHA256: String
    }
    struct Stored {
        let snapshot: ManagedGameWineEnvironmentSnapshot
        let manifest: Manifest
        let generationURL: URL
    }
    struct Roots {
        let support: URL
        let game: URL
        let generations: URL
        let lock: URL
    }

    static func key(_ gameID: String) -> String {
        SHA256.hash(data: Data(gameID.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func roots(support: URL, gameID: String) throws -> Roots {
        guard !gameID.isEmpty, gameID.utf8.count <= 256 else { throw invalid("无效游戏标识") }
        let support = support.resolvingSymlinksInPath().standardizedFileURL
        let environments = support.appendingPathComponent("WineEnvironments", isDirectory: true)
        let game = environments.appendingPathComponent(key(gameID), isDirectory: true)
        try requireUnaliased(environments, beneath: support)
        try requireUnaliased(game, beneath: support)
        let generations = game.appendingPathComponent("generations", isDirectory: true)
        try requireUnaliased(generations, beneath: support)
        return Roots(support: support, game: game, generations: generations,
                     lock: game.appendingPathComponent(".environment.lock"))
    }
    static func snapshot(support: URL, gameID: String) throws -> Stored? {
        let roots = try roots(support: support, gameID: gameID)
        let selectionURL = roots.game.appendingPathComponent("current.json")
        guard exists(selectionURL) else {
            if exists(roots.generations), !(try FileManager.default.contentsOfDirectory(atPath: roots.generations.path)).isEmpty {
                throw invalid("独立 Wine 环境选择记录缺失，请先恢复环境")
            }
            return nil
        }
        try requireRegular(selectionURL)
        let selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionURL))
        guard selection.generation.count <= 120,
              selection.generation.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "-") }) else {
            throw invalid("独立环境版本标识无效")
        }
        let generation = roots.generations.appendingPathComponent(selection.generation, isDirectory: true)
        try requireUnaliased(generation, beneath: roots.support)
        let manifestURL = generation.appendingPathComponent("environment.json")
        try requireRegular(manifestURL)
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.schema == 1, manifest.gameID == gameID,
              manifest.tag == WineVersionManager.fixedRuntimeTag else { throw invalid("独立环境身份不匹配") }
        let runtime = generation.appendingPathComponent("runtime", isDirectory: true)
        let prefix = generation.appendingPathComponent("prefix", isDirectory: true)
        for root in [runtime, prefix] {
            try requireUnaliased(root, beneath: generation)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw invalid("独立 Wine 环境不完整")
            }
        }
        let binary = runtime.appendingPathComponent("bin/wine")
        try requireContained(binary.resolvingSymlinksInPath(), beneath: runtime)
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              try digest(binary) == manifest.wineSHA256 else { throw invalid("独立 Wine binary 校验失败") }
        return Stored(snapshot: .init(gameID: gameID,
            runtime: ManagedWineRuntime(tagName: manifest.tag, rootURL: runtime, gameID: gameID),
            prefix: SharedWinePrefix(identity: "game:\(key(gameID))", url: prefix, runtimeIdentity: manifest.tag)),
            manifest: manifest, generationURL: generation)
    }
    static func validate(runtime: ManagedWineRuntime, support: URL) throws {
        guard let gameID = runtime.gameID,
              let stored = try snapshot(support: support, gameID: gameID),
              stored.snapshot.runtime == runtime else { throw invalid("Wine runtime 不属于当前游戏环境") }
    }

    /// Caller owns this game's lock. Only our unpublished UUID staging entries
    /// are removed; selected/old generations and all user files are retained.
    static func removeAbandonedStaging(support: URL, gameID: String) throws {
        let roots = try roots(support: support, gameID: gameID)
        for name in try FileManager.default.contentsOfDirectory(atPath: roots.game.path) {
            guard name.hasPrefix(".staging-"), UUID(uuidString: String(name.dropFirst(9))) != nil else { continue }
            let url = roots.game.appendingPathComponent(name)
            // removeItem removes a symlink itself, never its external target.
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Compare filesystem metadata first so unchanged runtimes need no data reads.
    static func stamp(runtime: URL) throws -> String {
        try treeFingerprint(runtime: runtime, readContents: false)
    }

    static func fingerprint(runtime: URL) throws -> String {
        try treeFingerprint(runtime: runtime, readContents: true)
    }

    private static func treeFingerprint(runtime: URL, readContents: Bool) throws -> String {
        let root = runtime.resolvingSymlinksInPath().standardizedFileURL
        var hash = SHA256()
        func add(_ value: String) { hash.update(data: Data((value + "\u{0}").utf8)) }
        func visit(_ url: URL, relative: String) throws {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw invalid("无法读取 Wine 源文件: \(relative)") }
            let kind = info.st_mode & S_IFMT
            add(relative)
            add("\(kind)")
            // Recreating a link can change its mode without changing access to its target.
            if kind != S_IFLNK { add("\(info.st_mode & 0o777)") }
            switch kind {
            case S_IFLNK:
                let link = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                if readContents {
                    // copyTree rebases internal absolute links to the new root.
                    let target = url.resolvingSymlinksInPath().standardizedFileURL
                    if target.path == url.standardizedFileURL.path {
                        add("unresolved")
                        add(link)
                    } else if contained(target, in: root) {
                        add("internal")
                        add(relativePath(target, root: root))
                    } else {
                        add("external")
                        add(target.path)
                    }
                } else {
                    add(link)
                }
            case S_IFDIR:
                // Finder changes parent directory metadata when it adds or removes .DS_Store.
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() where name != ".DS_Store" {
                    try visit(url.appendingPathComponent(name), relative: relative.isEmpty ? name : "\(relative)/\(name)")
                }
            case S_IFREG:
                if readContents {
                    add(try digest(url))
                } else {
                    add("\(info.st_dev):\(info.st_ino):\(info.st_size)")
                    add("\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)")
                    add("\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)")
                }
            default:
                throw invalid("Wine 源目录包含特殊文件: \(relative)")
            }
        }
        try visit(root, relative: "")
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func updateSourceIdentity(_ stored: Stored, sourceRuntime: ManagedWineRuntime,
                                     stamp sourceStamp: String, fingerprint: String) throws {
        try requireSourceStamp(sourceStamp, runtime: sourceRuntime.rootURL)
        let url = stored.generationURL.appendingPathComponent("environment.json")
        try requireRegular(url)
        let manifest = stored.manifest
        try JSONEncoder().encode(Manifest(schema: manifest.schema, gameID: manifest.gameID, tag: manifest.tag,
                                          sourceFingerprint: fingerprint, sourceStamp: sourceStamp,
                                          wineSHA256: manifest.wineSHA256)).write(to: url, options: .atomic)
    }

    private static func requireSourceStamp(_ expected: String, runtime: URL) throws {
        guard try stamp(runtime: runtime) == expected else { throw invalid("Wine 迁移源在读取期间发生变化，请重试") }
    }

    static func publish(support: URL, gameID: String, sourceRuntime: ManagedWineRuntime,
                        fingerprint: String, sourceStamp: String, previous: Stored?, sharedPrefix: URL) throws -> Stored {
        let roots = try roots(support: support, gameID: gameID)
        let selectionURL = roots.game.appendingPathComponent("current.json")
        if exists(selectionURL) { try requireRegular(selectionURL) }
        try FileManager.default.createDirectory(at: roots.generations, withIntermediateDirectories: true)
        // Wine's PE-to-Unix initialization still encounters MAX_PATH buffers.
        // Keep the host runtime path short; the full source identity belongs in
        // the manifest, not in every loader/font path stored in the registry.
        let generationID = UUID().uuidString.lowercased()
        let final = roots.generations.appendingPathComponent(generationID, isDirectory: true)
        let staging = roots.game.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        // The caller's support root may use macOS's /var or /tmp alias. Rebase
        // that known ancestor only; aliases inside managed trees remain errors.
        let sourceRuntimeRoot = try managedPath(sourceRuntime.rootURL, support: support)
        let sourcePrefix = try managedPath(previous?.snapshot.prefix.url ?? sharedPrefix, support: support)
        let oldRuntime = try managedPath(previous?.snapshot.runtime.rootURL ?? sourceRuntime.rootURL, support: support)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        var published = false
        defer {
            try? FileManager.default.removeItem(at: staging)
            if !published { try? FileManager.default.removeItem(at: final) }
        }
        let newRuntime = final.appendingPathComponent("runtime", isDirectory: true)
        let newPrefix = final.appendingPathComponent("prefix", isDirectory: true)
        try copyTree(sourceRuntimeRoot, to: staging.appendingPathComponent("runtime"),
                     finalRoot: newRuntime, sourcePrefix: nil, oldRuntime: sourceRuntimeRoot,
                     newRuntime: newRuntime, support: roots.support)
        if exists(sourcePrefix) {
            try copyTree(sourcePrefix, to: staging.appendingPathComponent("prefix"),
                         finalRoot: newPrefix, sourcePrefix: sourcePrefix, oldRuntime: oldRuntime,
                         newRuntime: newRuntime, support: roots.support)
            // Wine registry values can contain Unix font/drive paths. Rebase
            // exact old managed paths without touching language/game settings.
            for name in ["user.reg", "userdef.reg", "system.reg"] {
                let registry = staging.appendingPathComponent("prefix/\(name)")
                guard exists(registry) else { continue }
                try requireRegular(registry)
                var text = try String(contentsOf: registry, encoding: .utf8)
                var replacements: [String: String] = [:]
                let oldPaths = [
                    (sourcePrefix.path, newPrefix.path),
                    ((previous?.snapshot.prefix.url ?? sharedPrefix).path, newPrefix.path),
                    (oldRuntime.path, newRuntime.path),
                    ((previous?.snapshot.runtime.rootURL ?? sourceRuntime.rootURL).path, newRuntime.path)
                ]
                for (old, new) in oldPaths {
                    replacements[old] = new
                    // Wine persists host font/Mono paths both as Unix strings
                    // and Z: drive strings escaped by the registry serializer.
                    // Account for both aliases of the known support ancestor.
                    for drive in ["Z:", "z:"] {
                        let windowsOld = drive + old.replacingOccurrences(of: "/", with: "\\")
                        let windowsNew = drive + new.replacingOccurrences(of: "/", with: "\\")
                        replacements[windowsOld] = windowsNew
                        replacements[windowsOld.replacingOccurrences(of: "\\", with: "\\\\")] =
                            windowsNew.replacingOccurrences(of: "\\", with: "\\\\")
                    }
                }
                for old in replacements.keys.sorted(by: { $0.count > $1.count }) {
                    text = text.replacingOccurrences(of: old, with: replacements[old]!)
                }
                try Data(text.utf8).write(to: registry, options: .atomic)
            }
        } else {
            try FileManager.default.createDirectory(at: staging.appendingPathComponent("prefix"), withIntermediateDirectories: false)
        }
        let manifest = Manifest(schema: 1, gameID: gameID, tag: sourceRuntime.tagName,
                                sourceFingerprint: fingerprint, sourceStamp: sourceStamp,
                                wineSHA256: try digest(staging.appendingPathComponent("runtime/bin/wine")))
        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("environment.json"), options: .atomic)
        try requireSourceStamp(sourceStamp, runtime: sourceRuntime.rootURL)
        // Both runtime and prefix become visible together. The selection is the
        // only commit point; failure leaves any existing selected generation.
        try FileManager.default.moveItem(at: staging, to: final)
        try JSONEncoder().encode(Selection(generation: generationID))
            .write(to: selectionURL, options: .atomic)
        published = true
        guard let stored = try snapshot(support: support, gameID: gameID) else { throw invalid("独立 Wine 环境发布失败") }
        return stored
    }

    private static func copyTree(_ source: URL, to destination: URL, finalRoot: URL,
                                 sourcePrefix: URL?, oldRuntime: URL, newRuntime: URL, support: URL) throws {
        let sourceRoot = source.resolvingSymlinksInPath().standardizedFileURL
        try requireUnaliased(source, beneath: support)
        func copy(_ from: URL, _ to: URL, _ relative: String) throws {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(from.path, &info) == 0 else { throw invalid("Wine 迁移源文件消失: \(relative)") }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try FileManager.default.createDirectory(at: to, withIntermediateDirectories: false)
                for name in try FileManager.default.contentsOfDirectory(atPath: from.path).sorted() {
                    if sourcePrefix == nil, name == ".DS_Store" { continue }
                    guard name != ".miplay-graphics-deployment" else { throw invalid("请先恢复旧图形部署事务") }
                    if name.hasPrefix(".miplay-graphics-deployment.retired-") { continue }
                    if sourcePrefix != nil, relative.isEmpty, name == preparedMarkerName { continue }
                    try copy(from.appendingPathComponent(name), to.appendingPathComponent(name), relative.isEmpty ? name : "\(relative)/\(name)")
                }
                try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: info.st_mode & 0o777)], ofItemAtPath: to.path)
            case S_IFREG:
                // clonefile is atomic, preserves extended attributes and gives
                // independent inodes. Copying is the safe cross-volume fallback.
                if clonefile(from.path, to.path, 0) != 0 { try FileManager.default.copyItem(at: from, to: to) }
            case S_IFLNK:
                let originalTarget = try FileManager.default.destinationOfSymbolicLink(atPath: from.path)
                let resolved = from.resolvingSymlinksInPath().standardizedFileURL
                let target: String
                if contained(resolved, in: sourceRoot) {
                    let lexical = URL(fileURLWithPath: originalTarget, relativeTo: from.deletingLastPathComponent()).standardizedFileURL
                    // Preserve relative links in signed frameworks byte-for-byte.
                    // Rewriting Versions/Current links would invalidate signatures.
                    if !originalTarget.hasPrefix("/"), contained(lexical, in: sourceRoot) {
                        target = originalTarget
                    } else {
                        target = finalRoot.appendingPathComponent(relativePath(resolved, root: sourceRoot)).path
                    }
                } else if sourcePrefix != nil, contained(resolved, in: oldRuntime) {
                    target = newRuntime.appendingPathComponent(relativePath(resolved, root: oldRuntime)).path
                } else if sourcePrefix != nil,
                          (relative.hasPrefix("dosdevices/") || relative.hasPrefix("drive_c/users/")),
                          !contained(resolved, in: support) {
                    // Explicit host drives and user folders are Wine's intended
                    // external mappings; retain them without traversing them.
                    target = try FileManager.default.destinationOfSymbolicLink(atPath: from.path)
                } else if sourcePrefix == nil,
                          (resolved.path.hasPrefix("/System/Library/") || resolved.path.hasPrefix("/usr/lib/")) {
                    target = resolved.path
                } else { throw invalid("Wine 迁移拒绝共享可写符号链接: \(relative)") }
                try FileManager.default.createSymbolicLink(atPath: to.path, withDestinationPath: target)
            default: throw invalid("Wine 迁移不支持特殊文件: \(relative)")
            }
        }
        try copy(source, destination, "")
    }
    static func requireUnaliased(_ url: URL, beneath root: URL) throws {
        let normalized = url.standardizedFileURL
        try requireContained(normalized, beneath: root)
        // URL equality also compares the directory hint/trailing slash. The
        // resolver can drop that hint for a not-yet-created directory; compare
        // canonical filesystem paths, while still rejecting real aliases.
        guard normalized.resolvingSymlinksInPath().standardizedFileURL.path == normalized.path else {
            throw invalid("Wine 管理路径不能使用符号链接: \(url.lastPathComponent)")
        }
    }
    private static func managedPath(_ url: URL, support: URL) throws -> URL {
        let supplied = support.standardizedFileURL
        let canonical = supplied.resolvingSymlinksInPath().standardizedFileURL
        let normalized = url.standardizedFileURL
        if contained(normalized, in: supplied) {
            return canonical.appendingPathComponent(relativePath(normalized, root: supplied))
        }
        try requireContained(normalized, beneath: canonical)
        return normalized
    }
    static func requireContained(_ url: URL, beneath root: URL) throws {
        guard contained(url.standardizedFileURL, in: root.standardizedFileURL) else { throw invalid("Wine 路径越过管理目录") }
    }
    private static func contained(_ url: URL, in root: URL) -> Bool {
        url.path == root.path || url.path.hasPrefix(root.path + "/")
    }
    private static func relativePath(_ url: URL, root: URL) -> String {
        String(url.path.dropFirst(root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    static func exists(_ url: URL) -> Bool { var value = stat(); return lstat(url.path, &value) == 0 }
    private static func requireRegular(_ url: URL) throws {
        var value = stat()
        guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { throw invalid("Wine 环境元数据不是普通文件") }
    }
    private static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func invalid(_ detail: String) -> WineRuntimeProvider.WineError { .recoveryRequired(detail) }
}
