import Foundation
import CryptoKit
import Darwin

/// Filesystem transactions for private Wine environments. Every regular file is
/// cloned (APFS copy-on-write) or copied; no hard links are ever introduced.
nonisolated enum WineGameEnvironmentStorage {
    /// Game execution and the live-file installation phase share this kernel
    /// lock. Download-only tasks neither prepare Wine nor acquire this lease.
    final class GameLease: Sendable {
        private let descriptor: Int32
        private init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }

        static func acquireIfAvailable(gameID: String, support: URL) throws -> GameLease? {
            let roots = try WineGameEnvironmentStorage.roots(support: support, gameID: gameID)
            try FileManager.default.createDirectory(at: roots.game, withIntermediateDirectories: true)
            let fd = open(roots.lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw WineRuntimeProvider.WineError.environmentNotReady(L10n.text("无法打开游戏 Wine 环境锁")) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let error = errno
                close(fd)
                if error == EWOULDBLOCK { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
            }
            return GameLease(fd)
        }
    }

    static let preparedMarkerName = ".miplay-game-runtime-ready"
    static let experimentalMarkerName = ".miplay-experimental-prefix.json"
    struct ExperimentalPrefixOwner: Codable {
        let schema: Int
        let tag: String
        let gameID: String
        let runtimePath: String
    }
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
    private static let coldRuntimeMarker = ".cold-runtime.json"
    private static let retiredRuntimeName = ".retired-runtime"

    private struct ColdRuntime: Codable, Equatable {
        let schema: Int
        let wineSHA256: String
        let fingerprint: String

        init(_ manifest: Manifest) {
            schema = 1
            wineSHA256 = manifest.wineSHA256
            fingerprint = manifest.sourceFingerprint
        }
    }

    struct Stored {
        let snapshot: ManagedGameWineEnvironmentSnapshot
        let manifest: Manifest
        let generationURL: URL
        let runtimePresent: Bool
        var hasRetainedRuntimeBytes: Bool {
            runtimePresent || WineGameEnvironmentStorage.exists(generationURL.appendingPathComponent(WineGameEnvironmentStorage.retiredRuntimeName))
        }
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
    static func roots(support: URL, gameID: String, variant: WineRuntimeVariant = .stable) throws -> Roots {
        guard !gameID.isEmpty, gameID.utf8.count <= 256 else { throw invalid(L10n.text("无效游戏标识")) }
        let support = support.resolvingSymlinksInPath().standardizedFileURL
        let gameKey = key(gameID)
        // The ARM64 loader lives inside an app bundle. Keep this experimental
        // generation short enough for Wine's fixed-size bootstrap paths.
        let environments = variant.isExperimental
            ? variant.descriptor.experimentRoot(support: support).appendingPathComponent("e", isDirectory: true)
            : support.appendingPathComponent("WineEnvironments", isDirectory: true)
        let game = environments.appendingPathComponent(variant.isExperimental ? String(gameKey.prefix(16)) : gameKey, isDirectory: true)
        try requireUnaliased(environments, beneath: support)
        try requireUnaliased(game, beneath: support)
        let generations = game.appendingPathComponent(variant.isExperimental ? "g" : "generations", isDirectory: true)
        try requireUnaliased(generations, beneath: support)
        // All variants share the original game lock, including scheduler updates.
        let lock = support.appendingPathComponent("WineEnvironments/\(key(gameID))/.environment.lock")
        return Roots(support: support, game: game, generations: generations, lock: lock)
    }
    static func snapshot(support: URL, gameID: String, variant: WineRuntimeVariant = .stable,
                         includeCold: Bool = false) throws -> Stored? {
        let roots = try roots(support: support, gameID: gameID, variant: variant)
        let selectionURL = roots.game.appendingPathComponent("current.json")
        guard exists(selectionURL) else {
            if exists(roots.generations), !(try FileManager.default.contentsOfDirectory(atPath: roots.generations.path)).isEmpty {
                throw invalid(L10n.text("独立 Wine 环境选择记录缺失，请先恢复环境"))
            }
            return nil
        }
        try requireRegular(selectionURL)
        let selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionURL))
        guard isGenerationID(selection.generation) else { throw invalid(L10n.text("独立环境版本标识无效")) }
        let generation = roots.generations.appendingPathComponent(selection.generation, isDirectory: true)
        let stored: Stored
        do {
            stored = try readGeneration(generation, support: roots.support, gameID: gameID, variant: variant)
        } catch is DifferentManagedGeneration {
            return nil
        }
        return stored.runtimePresent || includeCold ? stored : nil
    }

    private static func isGenerationID(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 120 && name.allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == "-") }
    }

    /// A generation published by another managed (non-experimental) tag in the
    /// shared game directory. Callers treat it as "no environment for this
    /// variant" instead of an identity error.
    private struct DifferentManagedGeneration: Error {}

    private static func readManifest(_ generation: URL, support: URL) throws -> Manifest {
        try requireDirectory(generation, beneath: support)
        let manifestURL = generation.appendingPathComponent("environment.json")
        try requireRegular(manifestURL)
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
    }

    private static func readGeneration(_ generation: URL, support: URL, gameID: String,
                                       variant: WineRuntimeVariant) throws -> Stored {
        let manifest = try readManifest(generation, support: support)
        guard manifest.schema == 1, manifest.gameID == gameID else { throw invalid(L10n.text("独立环境身份不匹配")) }
        if manifest.tag != variant.runtimeTag {
            // Managed versions share one game directory; a generation from a
            // different managed tag simply is not this variant's environment.
            if !variant.isExperimental,
               let other = WineRuntimeDescriptor.approved(tag: manifest.tag),
               !other.variant.isExperimental {
                throw DifferentManagedGeneration()
            }
            throw invalid(L10n.text("独立环境身份不匹配"))
        }
        let runtime = generation.appendingPathComponent("runtime", isDirectory: true)
        let prefix = generation.appendingPathComponent("prefix", isDirectory: true)
        try requireDirectory(prefix, beneath: generation)
        try requireUnaliased(runtime, beneath: generation)
        let runtimePresent = exists(runtime)
        if runtimePresent {
            try requireDirectory(runtime, beneath: generation)
        } else {
            let marker = generation.appendingPathComponent(coldRuntimeMarker)
            guard variant.descriptor.supportsColdStorage, exists(marker) else {
                throw invalid(L10n.text("独立 Wine 环境不完整"))
            }
            try requireRegular(marker)
            guard try JSONDecoder().decode(ColdRuntime.self, from: Data(contentsOf: marker)) == ColdRuntime(manifest),
                  !GraphicsRuntimeDeployment.hasPendingRecovery(prefixURL: prefix),
                  !ExperimentalDXMTDeployment.hasPendingRecovery(prefixURL: prefix) else {
                throw invalid(L10n.text("独立 Wine 环境不完整"))
            }
        }
        if variant.isExperimental {
            let marker = prefix.appendingPathComponent(experimentalMarkerName)
            try requireRegular(marker)
            let owner = try JSONDecoder().decode(ExperimentalPrefixOwner.self, from: Data(contentsOf: marker))
            guard owner.schema == 1, owner.gameID == gameID, owner.tag == manifest.tag,
                  owner.runtimePath == runtime.path else { throw invalid(L10n.text("实验 Wine prefix 身份不匹配")) }
        }
        if runtimePresent {
            let binary = runtime.appendingPathComponent("bin/wine")
            try requireContained(binary.resolvingSymlinksInPath(), beneath: runtime)
            guard FileManager.default.isExecutableFile(atPath: binary.path),
                  try digest(binary) == manifest.wineSHA256 else { throw invalid(L10n.text("独立 Wine binary 校验失败")) }
        }
        return Stored(snapshot: .init(gameID: gameID,
            runtime: ManagedWineRuntime(tagName: manifest.tag, rootURL: runtime, gameID: gameID),
            prefix: SharedWinePrefix(identity: variant.isExperimental ? "game:\(key(gameID)):\(manifest.tag)" : "game:\(key(gameID))",
                                     url: prefix, runtimeIdentity: manifest.tag)),
            manifest: manifest, generationURL: generation, runtimePresent: runtimePresent)
    }

    /// Keep one installed seed per tag. The caller holds the game lease, has
    /// excluded active/recovering sessions and must never mutate the seed.
    static func reclaimIdleRuntime(support: URL, gameID: String, variant: WineRuntimeVariant,
                                   expectedGeneration: URL) throws -> Bool {
        let descriptor = variant.descriptor
        guard descriptor.supportsColdStorage,
              let current = try snapshot(support: support, gameID: gameID, variant: variant, includeCold: true),
              current.generationURL.path == expectedGeneration.path, current.hasRetainedRuntimeBytes else { return false }
        let source = descriptor.sourceRoot(support: support)
        try requireDirectory(source, beneath: support)
        let sourceStamp = try stamp(runtime: source)
        if current.manifest.sourceStamp != sourceStamp {
            guard try fingerprint(runtime: source) == current.manifest.sourceFingerprint else { return false }
        }
        let prefix = current.snapshot.prefix.url
        guard ![".miplay-cx-dualsense", ".miplay-arm-dualsense", ".miplay-arm-browser"].contains(where: {
            exists(prefix.appendingPathComponent($0))
        }) else { return false }
        if current.runtimePresent {
            guard try fingerprint(runtime: current.snapshot.runtime.rootURL) == current.manifest.sourceFingerprint
            else { return false }
        }
        try requireSourceStamp(sourceStamp, runtime: source)
        guard !WineEnvironmentMaintenance.hasLiveProcess(in: current.generationURL) else { return false }
        try evictRuntime(current, for: descriptor)
        return true
    }

    /// Caller owns the game's exclusive lease and has observed its Wine
    /// session end. Renaming a runtime preserves the prefix and its exact path.
    private static func evictRuntime(_ stored: Stored, for runtimeDescriptor: WineRuntimeDescriptor) throws {
        guard runtimeDescriptor.supportsColdStorage, stored.manifest.tag == runtimeDescriptor.tag else {
            throw invalid(L10n.text("独立环境身份不匹配"))
        }
        let retired = stored.generationURL.appendingPathComponent(retiredRuntimeName, isDirectory: true)
        try requireUnaliased(retired, beneath: stored.generationURL)
        if exists(retired) { try FileManager.default.removeItem(at: retired) }
        guard stored.runtimePresent else { return }
        let runtime = stored.snapshot.runtime.rootURL
        let prefix = stored.snapshot.prefix.url
        guard !GraphicsRuntimeDeployment.hasPendingRecovery(prefixURL: prefix),
              !ExperimentalDXMTDeployment.hasPendingRecovery(prefixURL: prefix) else {
            throw invalid(L10n.text("独立 Wine 环境包含未恢复的改动"))
        }
        let marker = stored.generationURL.appendingPathComponent(coldRuntimeMarker)
        try requireUnaliased(marker, beneath: stored.generationURL)
        try JSONEncoder().encode(ColdRuntime(stored.manifest)).write(to: marker, options: .atomic)
        try FileManager.default.moveItem(at: runtime, to: retired)
        try FileManager.default.removeItem(at: retired)
    }

    /// The old path matters to prefix registry entries and symbolic links.
    /// Publish a private runtime in its original generation without cloning or
    /// rewriting the prefix. A crash before publication leaves it marked cold.
    static func restoreColdRuntime(for runtime: WineRuntimeDescriptor, support: URL, gameID: String,
                                   source: ManagedWineRuntime, sourceStamp: String) throws -> Stored? {
        guard runtime.supportsColdStorage, source.tagName == runtime.tag, source.gameID == nil,
              let stored = try snapshot(support: support, gameID: gameID, variant: runtime.variant, includeCold: true),
              !stored.runtimePresent else { return nil }
        let roots = try roots(support: support, gameID: gameID, variant: runtime.variant)
        let sourceRoot = try managedPath(source.rootURL, support: support)
        guard sourceRoot.path == runtime.sourceRoot(support: roots.support).path else {
            throw invalid(L10n.text("Wine 还原源与已安装版本不一致"))
        }
        try requireDirectory(sourceRoot, beneath: roots.support)
        // An unchanged inode/ctime stamp avoids rehashing gigabytes on every launch.
        let fingerprint = try stored.manifest.sourceStamp == sourceStamp
            ? stored.manifest.sourceFingerprint : fingerprint(runtime: sourceRoot)
        let target = stored.snapshot.runtime.rootURL
        let staging = roots.game.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        if fingerprint != stored.manifest.sourceFingerprint {
            // A replacement seed cannot be paired with the old cold marker.
            // Publish a new generation with the existing game's prefix rebased.
            return try publish(support: support, gameID: gameID, sourceRuntime: source,
                               fingerprint: fingerprint, sourceStamp: sourceStamp, previous: stored,
                               sharedPrefix: stored.snapshot.prefix.url)
        }
        guard try digest(sourceRoot.appendingPathComponent("bin/wine")) == stored.manifest.wineSHA256 else {
            throw invalid(L10n.text("独立 Wine 环境与还原的运行时不一致"))
        }
        defer { try? FileManager.default.removeItem(at: staging) }
        try copyTree(sourceRoot, to: staging, finalRoot: target, sourcePrefix: nil,
                     oldRuntime: sourceRoot, newRuntime: target, support: roots.support)
        try requireSourceStamp(sourceStamp, runtime: sourceRoot)
        try FileManager.default.moveItem(at: staging, to: target)
        // The snapshot checks runtime presence first. A stale marker after a
        // crash or interruption therefore cannot hide a published runtime.
        if stored.manifest.sourceStamp != sourceStamp {
            try updateSourceIdentity(stored, sourceRuntime: source, stamp: sourceStamp, fingerprint: fingerprint)
        }
        try? FileManager.default.removeItem(at: stored.generationURL.appendingPathComponent(coldRuntimeMarker))
        let retired = stored.generationURL.appendingPathComponent(retiredRuntimeName)
        if exists(retired) { try? FileManager.default.removeItem(at: retired) }
        return try snapshot(support: support, gameID: gameID, variant: runtime.variant)
    }

    static func validate(runtime: ManagedWineRuntime, support: URL) throws {
        guard let gameID = runtime.gameID,
              let variant = WineRuntimeDescriptor.approved(tag: runtime.tagName)?.variant,
              let stored = try snapshot(support: support, gameID: gameID, variant: variant),
              stored.snapshot.runtime == runtime else { throw invalid(L10n.text("Wine runtime 不属于当前游戏环境")) }
    }

    /// Caller owns this game's lock. Only our unpublished UUID staging entries
    /// are removed; selected/old generations and all user files are retained.
    static func removeAbandonedStaging(support: URL, gameID: String, variant: WineRuntimeVariant = .stable) throws {
        let roots = try roots(support: support, gameID: gameID, variant: variant)
        guard exists(roots.game) else { return }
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
            guard lstat(url.path, &info) == 0 else { throw invalid(L10n.text("无法读取 Wine 源文件: %@", String(describing: relative))) }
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
                throw invalid(L10n.text("Wine 源目录包含特殊文件: %@", String(describing: relative)))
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
        guard try stamp(runtime: runtime) == expected else { throw invalid(L10n.text("Wine 迁移源在读取期间发生变化，请重试")) }
    }

    static func publish(support: URL, gameID: String, sourceRuntime: ManagedWineRuntime,
                        fingerprint: String, sourceStamp: String, previous: Stored?, sharedPrefix: URL) throws -> Stored {
        guard let variant = WineRuntimeDescriptor.approved(tag: sourceRuntime.tagName)?.variant,
              previous == nil || previous?.manifest.gameID == gameID else {
            throw invalid(L10n.text("未批准的游戏 Wine 环境身份"))
        }
        let roots = try roots(support: support, gameID: gameID, variant: variant)
        // WineForge versions share the game namespace. Carry its prefix across
        // tag changes, but never seed an ARM tree from a different runtime.
        if let previous, previous.manifest.tag != sourceRuntime.tagName {
            guard !variant.isExperimental,
                  WineRuntimeDescriptor.approved(tag: previous.manifest.tag)?.variant.isExperimental == false,
                  previous.generationURL.deletingLastPathComponent().path == roots.generations.path else {
                throw invalid(L10n.text("独立环境身份不匹配"))
            }
        }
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
        // A stable environment always seeds from the shared prefix. An
        // experimental environment may clone only its runtime's own pristine
        // seed: a stable shared prefix must never leak into an experimental
        // environment, even when a caller accidentally supplies one.
        let canSeedPrefix: Bool
        if !variant.isExperimental {
            canSeedPrefix = true
        } else {
            let seed = variant.descriptor.experimentRoot(support: roots.support)
                .appendingPathComponent("fresh-prefix-seed", isDirectory: true)
                .standardizedFileURL
            canSeedPrefix = previous != nil || sourcePrefix.standardizedFileURL == seed
        }
        if canSeedPrefix, exists(sourcePrefix) {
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
        if variant.isExperimental {
            let owner = ExperimentalPrefixOwner(schema: 1, tag: sourceRuntime.tagName,
                                                gameID: gameID, runtimePath: newRuntime.path)
            try JSONEncoder().encode(owner).write(
                to: staging.appendingPathComponent("prefix/\(experimentalMarkerName)"), options: .atomic)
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
        guard let stored = try snapshot(support: support, gameID: gameID, variant: variant) else { throw invalid(L10n.text("独立 Wine 环境发布失败")) }
        return stored
    }

    private static func copyTree(_ source: URL, to destination: URL, finalRoot: URL,
                                 sourcePrefix: URL?, oldRuntime: URL, newRuntime: URL, support: URL) throws {
        let sourceRoot = source.resolvingSymlinksInPath().standardizedFileURL
        try requireUnaliased(source, beneath: support)
        func copy(_ from: URL, _ to: URL, _ relative: String) throws {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(from.path, &info) == 0 else { throw invalid(L10n.text("Wine 迁移源文件消失: %@", String(describing: relative))) }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try FileManager.default.createDirectory(at: to, withIntermediateDirectories: false)
                for name in try FileManager.default.contentsOfDirectory(atPath: from.path).sorted() {
                    if sourcePrefix == nil, name == ".DS_Store" { continue }
                    guard name != ".miplay-graphics-deployment", name != ".miplay-arm64-dxmt-deployment" else {
                        throw invalid(L10n.text("请先恢复旧图形部署事务"))
                    }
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
                } else { throw invalid(L10n.text("Wine 迁移拒绝共享可写符号链接: %@", String(describing: relative))) }
                try FileManager.default.createSymbolicLink(atPath: to.path, withDestinationPath: target)
            default: throw invalid(L10n.text("Wine 迁移不支持特殊文件: %@", String(describing: relative)))
            }
        }
        try copy(source, destination, "")
    }
    private static func requireDirectory(_ url: URL, beneath root: URL) throws {
        try requireUnaliased(url, beneath: root)
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw invalid(L10n.text("独立 Wine 环境不完整"))
        }
    }

    static func requireUnaliased(_ url: URL, beneath root: URL) throws {
        let normalized = url.standardizedFileURL
        try requireContained(normalized, beneath: root)
        // URL equality also compares the directory hint/trailing slash. The
        // resolver can drop that hint for a not-yet-created directory; compare
        // canonical filesystem paths, while still rejecting real aliases.
        guard normalized.resolvingSymlinksInPath().standardizedFileURL.path == normalized.path else {
            throw invalid(L10n.text("Wine 管理路径不能使用符号链接: %@", String(describing: url.lastPathComponent)))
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
        guard contained(url.standardizedFileURL, in: root.standardizedFileURL) else { throw invalid(L10n.text("Wine 路径越过管理目录")) }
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
        guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { throw invalid(L10n.text("Wine 环境元数据不是普通文件")) }
    }
    static func digest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func invalid(_ detail: String) -> WineRuntimeProvider.WineError { .recoveryRequired(detail) }
}
