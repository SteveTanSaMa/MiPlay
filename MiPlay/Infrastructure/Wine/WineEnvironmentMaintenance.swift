import Darwin
import Foundation

/// Best-effort, non-authoritative reclamation of Wine environment storage.
///
/// Every entry is re-validated against its own environment manifest before any
/// removal, and callers must hold the game OS lease (or prove that no managed
/// process is running) before deleting anything. Nothing here is ever the only
/// copy of authoritative state: an evicted runtime can be re-cloned from its
/// retained source, and a prefix only ever holds regenerable Wine data.
nonisolated enum WineEnvironmentMaintenance {
    /// A generation discovered on disk. `isCurrent` reflects `current.json`;
    /// `runtimePresent` is false when the runtime was evicted to cold storage.
    struct GameEnvironment: Sendable, Equatable {
        let gameID: String
        let tag: String
        let variant: WineRuntimeVariant
        let keyDirectory: URL
        let generationsDirectory: URL
        let generationURL: URL
        let isCurrent: Bool
        let runtimePresent: Bool
    }

    /// Cache directories that Wine and its guests recreate on demand. Removing
    /// them only costs a warm-up, never user data or configuration.
    static let disposableCacheRelativePaths: [String] = [
        // TEMP and TMP point here. Streamline requires the directory to exist.
        "fex-emu",
        "D3DSCache",
    ]

    // MARK: - Discovery

    /// Approved tags with an on-disk experimental tree.
    static func experimentalTags(support: URL) -> [String] {
        let root = support.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("WineExperiments", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter { name in
            guard !name.hasPrefix("."), WineRuntimeDescriptor.approved(tag: name) != nil else { return false }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path,
                                                  isDirectory: &isDirectory) && isDirectory.boolValue
        }.sorted()
    }

    /// Every managed generation across the stable and experimental layouts.
    static func enumerate(support: URL) -> [GameEnvironment] {
        let root = support.resolvingSymlinksInPath().standardizedFileURL
        var result = enumerateStable(support: root)
        for tag in experimentalTags(support: root) {
            result.append(contentsOf: enumerateExperimental(tag: tag, support: root))
        }
        return result
    }

    private static func enumerateStable(support: URL) -> [GameEnvironment] {
        let root = support.appendingPathComponent("WineEnvironments", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var result: [GameEnvironment] = []
        for name in names where isSHA256Key(name) {
            result.append(contentsOf: generations(in: root.appendingPathComponent(name, isDirectory: true),
                                                   generationsName: "generations", expectedTag: nil,
                                                   requireExperimental: false))
        }
        return result
    }

    private static func enumerateExperimental(tag: String, support: URL) -> [GameEnvironment] {
        let root = support.appendingPathComponent("WineExperiments/\(tag)/e", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var result: [GameEnvironment] = []
        for name in names where isShortKey(name) {
            result.append(contentsOf: generations(in: root.appendingPathComponent(name, isDirectory: true),
                                                   generationsName: "g", expectedTag: tag,
                                                   requireExperimental: true))
        }
        return result
    }

    private static func generations(in gameDirectory: URL, generationsName: String,
                                    expectedTag: String?, requireExperimental: Bool) -> [GameEnvironment] {
        guard let values = try? gameDirectory.resourceValues(forKeys: [.isDirectoryKey]),
              values.isDirectory == true else { return [] }
        let generationsDirectory = gameDirectory.appendingPathComponent(generationsName, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: generationsDirectory.path) else { return [] }
        let current = readSelection(gameDirectory)
        var result: [GameEnvironment] = []
        for name in names where isGenerationID(name) {
            let generation = generationsDirectory.appendingPathComponent(name, isDirectory: true)
            guard let manifest = readManifest(generation),
                  expectedTag.map({ $0 == manifest.tag }) ?? true,
                  let descriptor = WineRuntimeDescriptor.approved(tag: manifest.tag),
                  descriptor.variant.isExperimental == requireExperimental else { continue }
            result.append(GameEnvironment(
                gameID: manifest.gameID, tag: manifest.tag, variant: descriptor.variant,
                keyDirectory: gameDirectory, generationsDirectory: generationsDirectory,
                generationURL: generation, isCurrent: current == name,
                runtimePresent: WineGameEnvironmentStorage.exists(
                    generation.appendingPathComponent("runtime", isDirectory: true))))
        }
        return result
    }

    private static func readSelection(_ gameDirectory: URL) -> String? {
        let url = gameDirectory.appendingPathComponent("current.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(WineGameEnvironmentStorage.Selection.self, from: data))?.generation
    }

    private static func readManifest(_ generation: URL) -> WineGameEnvironmentStorage.Manifest? {
        let url = generation.appendingPathComponent("environment.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WineGameEnvironmentStorage.Manifest.self, from: data)
    }

    static func isSHA256Key(_ name: String) -> Bool {
        name.count == 64 && name.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func isShortKey(_ name: String) -> Bool {
        name.count == 16 && name.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    static func isGenerationID(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 120 && name.allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == "-") }
    }

    // MARK: - Disposable caches

    /// Repair prefixes previously cleaned by MiPlay. Do not follow links outside the prefix.
    static func ensureCXTemp(inPrefix prefix: URL) throws {
        var path = prefix
        for name in ["drive_c", "users", "crossover", "AppData", "Local", "Temp"] {
            path.appendPathComponent(name)
            var info = stat()
            if lstat(path.path, &info) != 0 {
                guard errno == ENOENT else { throw POSIXError(.EACCES) }
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            } else if info.st_mode & S_IFMT != S_IFDIR {
                throw POSIXError(.ENOTDIR)
            }
        }
        guard access(path.path, W_OK | X_OK) == 0 else { throw POSIXError(.EACCES) }
    }

    /// Existing disposable cache directories inside a prefix, if any.
    static func disposableCaches(inPrefix prefix: URL) -> [URL] {
        let users = prefix.appendingPathComponent("drive_c/users", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: users.path) else { return [] }
        var result: [URL] = []
        for user in names where !user.hasPrefix(".") {
            let local = users.appendingPathComponent(user)
                .appendingPathComponent("AppData/Local", isDirectory: true)
            for relative in disposableCacheRelativePaths {
                let candidate = local.appendingPathComponent(relative, isDirectory: true)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else { continue }
                result.append(candidate)
            }
        }
        return result
    }

    static func removeDisposableCaches(inPrefix prefix: URL) {
        for cache in disposableCaches(inPrefix: prefix) {
            try? FileManager.default.removeItem(at: cache)
        }
    }

    /// True when a managed executable still runs below `directory`. Errors are
    /// treated as busy so an unreadable process table never authorizes a delete.
    static func hasLiveProcess(in directory: URL) -> Bool {
        (try? hasLiveExecutable(in: directory)) ?? true
    }

    /// Cover named launchers and a surviving loader even after an orphan's
    /// wineserver has exited. Only query processes belonging to this user;
    /// libproc reports kernel paths (/private/tmp, /private/var).
    private static func hasLiveExecutable(in directory: URL) throws -> Bool {
        let count = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard count > 0 else { throw processListError() }
        let capacity = Int(count) / MemoryLayout<pid_t>.stride + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let written = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32($0.count))
        }
        guard written > 0, written < capacity * MemoryLayout<pid_t>.stride else { throw processListError() }
        guard let canonical = realpath(directory.path, nil) else { throw processListError() }
        defer { free(canonical) }
        let prefix = String(cString: canonical) + "/"
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(written) / MemoryLayout<pid_t>.stride) where pid > 1 {
            let length = path.withUnsafeMutableBufferPointer {
                proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
            }
            guard length > 0 else { continue }
            let executable = path.withUnsafeBytes {
                String(decoding: $0.prefix(Int(length)).prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            if executable.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func processListError() -> Error {
        WineRuntimeProvider.WineError.environmentNotReady(L10n.text("无法枚举 Wine 进程"))
    }

    /// Legacy stable-layout generations whose runtime tag is not the fixed tag
    /// (for example CrossOver clones after the default moved to WineForge).
    /// They are unusable once the app no longer selects their runtime.
    struct LegacyStableGeneration: Sendable {
        let keyDirectory: URL
        let gameID: String
        let tag: String
    }

    static func legacyStableGenerations(support: URL, retainedTags: Set<String>) -> [LegacyStableGeneration] {
        let root = support.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("WineEnvironments", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var result: [LegacyStableGeneration] = []
        for name in names where isSHA256Key(name) {
            let gameDirectory = root.appendingPathComponent(name, isDirectory: true)
            let generations = gameDirectory.appendingPathComponent("generations", isDirectory: true)
            guard let generationNames = try? FileManager.default.contentsOfDirectory(atPath: generations.path) else { continue }
            for generationName in generationNames where isGenerationID(generationName) {
                let generation = generations.appendingPathComponent(generationName, isDirectory: true)
                guard let manifest = readManifest(generation), !retainedTags.contains(manifest.tag) else { continue }
                result.append(LegacyStableGeneration(
                    keyDirectory: gameDirectory, gameID: manifest.gameID, tag: manifest.tag))
            }
        }
        return result
    }

    /// Direct child directories of `WineVersions` other than `.staging` and the
    /// current fixed tag (for example a retired CrossOver runtime).
    static func legacyRuntimeDirectories(support: URL, retainedTags: Set<String>) -> [URL] {
        let root = support.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("WineVersions", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var result: [URL] = []
        for name in names where name != ".staging" && !retainedTags.contains(name) && !name.hasPrefix(".") {
            let url = root.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                result.append(url)
            }
        }
        return result
    }
}
