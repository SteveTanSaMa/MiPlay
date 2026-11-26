import Darwin
import Foundation

/// Private, bounded evidence and guarded process-local memory relief. Only
/// the game worker evaluates automatic triggers; preparing never trims memory.
nonisolated enum GameMemoryDiagnostics {
    static let retainedInactiveSessions = 4

    struct Session: Sendable {
        let directoryURL: URL
        let sessionID: UUID
        let gameType: GameType
        let graphics: GraphicsLaunchSettings
        let automaticRelief: Bool

        var environment: [String: String] {
            [
                "MIPLAY_MEMORY_DIRECTORY": directoryURL.path,
                "MIPLAY_MEMORY_SESSION": sessionID.uuidString,
                "MIPLAY_MEMORY_GAME_ID": gameType.rawValue,
                "MIPLAY_MEMORY_BACKEND": graphics.renderer.rawValue,
                "MIPLAY_MEMORY_DX12": graphics.useDirectX12 ? "1" : "0",
                "MIPLAY_MEMORY_AUTOMATIC": automaticRelief ? "1" : "0"
            ]
        }
    }

    private struct Manifest: Codable {
        let schemaVersion: Int
        let sessionID: UUID
        let gameID: String
        let graphicsBackend: String
        let useDirectX12: Bool
        let createdAt: Date
        // Older observation-only sessions remain readable for history pruning.
        let automaticMemoryRelief: Bool?
    }

    enum PreparationError: Error {
        case unsafeDirectory
        case invalidFile
        case writeFailed
    }

    static func prepare(
        supportDirectory: URL,
        gameType: GameType,
        sessionID: UUID,
        graphics: GraphicsLaunchSettings,
        automaticRelief: Bool = true,
        now: Date = Date()
    ) throws -> Session {
        let fm = FileManager.default
        try fm.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        // Application Support itself may use a legitimate volume alias. Below
        // that authorized root every directory is opened without following links.
        let root = supportDirectory.resolvingSymlinksInPath().standardizedFileURL
        let baseFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard baseFD >= 0 else { throw PreparationError.unsafeDirectory }
        defer { close(baseFD) }
        let diagnostics = try childDirectory("Diagnostics", parent: baseFD)
        defer { close(diagnostics) }
        let memory = try childDirectory("GameMemory", parent: diagnostics)
        defer { close(memory) }
        let game = try childDirectory(gameType.rawValue, parent: memory)
        defer { close(game) }
        let name = sessionID.uuidString
        // A launch never reuses another session's evidence or request file.
        guard mkdirat(game, name, 0o700) == 0 else { throw PreparationError.unsafeDirectory }
        let session = openat(game, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard session >= 0 else {
            unlinkat(game, name, AT_REMOVEDIR)
            throw PreparationError.unsafeDirectory
        }
        defer { close(session) }
        var prepared = false
        defer {
            if !prepared {
                unlinkat(session, "launch.json", 0)
                unlinkat(game, name, AT_REMOVEDIR)
            }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Manifest(
            schemaVersion: 1, sessionID: sessionID, gameID: gameType.rawValue,
            graphicsBackend: graphics.renderer.rawValue, useDirectX12: graphics.useDirectX12,
            createdAt: now, automaticMemoryRelief: automaticRelief
        ))
        try writeNewFile(data, named: "launch.json", directory: session)
        let gameURL = root.appendingPathComponent("Diagnostics/GameMemory/" + gameType.rawValue, isDirectory: true)
        pruneInactiveSessions(in: gameURL, descriptor: game, gameType: gameType, excluding: sessionID)
        prepared = true
        return Session(directoryURL: gameURL.appendingPathComponent(name, isDirectory: true),
                       sessionID: sessionID, gameType: gameType, graphics: graphics, automaticRelief: automaticRelief)
    }

    private static func childDirectory(_ name: String, parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw PreparationError.unsafeDirectory }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw PreparationError.unsafeDirectory }
        var value = stat()
        guard fstat(fd, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o077 == 0 else {
            close(fd)
            throw PreparationError.unsafeDirectory
        }
        return fd
    }

    private static func writeNewFile(_ data: Data, named name: String, directory: Int32) throws {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw PreparationError.writeFailed }
        defer { close(fd) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw PreparationError.writeFailed }
                offset += count
            }
        }
    }

    private static func readManifest(directory: Int32) -> Manifest? {
        let fd = openat(directory, "launch.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var value = stat()
        guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_uid == getuid(), value.st_nlink == 1, value.st_mode & 0o077 == 0,
              value.st_size > 0, value.st_size <= 4096 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4097)
        let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == value.st_size else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Manifest.self, from: Data(bytes.prefix(count)))
    }

    private static func pruneInactiveSessions(in gameURL: URL, descriptor: Int32, gameType: GameType, excluding current: UUID) {
        struct Candidate {
            let name: String
            let date: Date
            let directory: Int32
            let lock: Int32
        }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: gameURL.path)) ?? []
        var inactive: [Candidate] = []
        defer {
            for item in inactive {
                flock(item.lock, LOCK_UN)
                close(item.lock)
                close(item.directory)
            }
        }
        for name in names {
            guard let id = UUID(uuidString: name), id != current else { continue }
            let directory = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard directory >= 0 else { continue }
            var metadata = stat()
            guard fstat(directory, &metadata) == 0, metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0,
                  let manifest = readManifest(directory: directory), manifest.schemaVersion == 1,
                  manifest.sessionID == id, manifest.gameID == gameType.rawValue else {
                close(directory)
                continue
            }
            let lock = openat(directory, "session.lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            var lockMetadata = stat()
            guard lock >= 0, fstat(lock, &lockMetadata) == 0, lockMetadata.st_mode & S_IFMT == S_IFREG,
                  lockMetadata.st_uid == getuid(), lockMetadata.st_nlink == 1, lockMetadata.st_mode & 0o077 == 0,
                  flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                if lock >= 0 { close(lock) }
                close(directory)
                continue
            }
            inactive.append(Candidate(name: name, date: manifest.createdAt, directory: directory, lock: lock))
        }
        for item in inactive.sorted(by: { $0.date > $1.date }).dropFirst(retainedInactiveSessions) {
            let url = gameURL.appendingPathComponent(item.name, isDirectory: true)
            var opened = stat(), current = stat()
            guard fstat(item.directory, &opened) == 0, lstat(url.path, &current) == 0,
                  opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
