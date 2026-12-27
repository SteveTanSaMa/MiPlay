import Darwin
import Foundation

nonisolated public enum GameClientRegion: String, Codable, Sendable, CaseIterable {
    case cn
    case global
    case channel
    case unknown
}

nonisolated struct GameLogContext: Sendable, Equatable {
    @TaskLocal static var current: GameLogContext?

    let gameID: String
    let gameType: GameType
    let region: GameClientRegion

    func directory(in logs: URL) -> URL {
        logs.appendingPathComponent(gameType.rawValue, isDirectory: true)
            .appendingPathComponent(region.rawValue, isDirectory: true)
    }

    static func resolve(for game: Game, using repository: GameFileSystemRepository) -> Self {
        guard let location = game.location, location.gameID == game.id,
              let access = try? repository.acquireSecurityScopedAccess(location) else {
            return Self(gameID: game.id, gameType: game.type, region: .unknown)
        }
        defer { access.stop() }
        return Self(gameID: game.id, gameType: game.type,
                    region: GameClientRegion.resolve(game.type, at: access.url))
    }
}

extension GameClientRegion {
    private nonisolated struct IdentityFields {
        let uapc: String?
        let gameBiz: String?
        let version: String?
        let channel: String?
        let subChannel: String?
        let publisher: String?

        var officialMainland: Bool { channel == "1" && subChannel == "1" && publisher == "mihoyo" }
        var globalPublisher: Bool { publisher == "hoyoverse" || publisher == "hoyoverse_pc" }
        var bilibili: Bool { channel == "14" && subChannel == "0" && publisher == "bilibili" }

        init?(_ data: Data) {
            guard var text = String(data: data, encoding: .utf8) else { return nil }
            if text.hasPrefix("\u{feff}") { text.removeFirst() }
            var inGeneral = false
            var values: [String: String] = [:]
            let keys: Set<String> = ["uapc", "game_biz", "game_version", "channel", "sub_channel", "cps"]
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix(";") || line.hasPrefix("#") { continue }
                if line.hasPrefix("[") && line.hasSuffix("]") {
                    inGeneral = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                        .caseInsensitiveCompare("General") == .orderedSame
                    continue
                }
                guard inGeneral, let equal = line.firstIndex(of: "=") else { continue }
                let key = line[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
                guard keys.contains(key) else { continue }
                guard values[key] == nil else { return nil }
                let value = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces)
                values[key] = key == "uapc" ? value : value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            uapc = values["uapc"].flatMap { $0.isEmpty ? nil : $0 }
            gameBiz = values["game_biz"].flatMap { $0.isEmpty ? nil : $0.lowercased() }
            version = values["game_version"].flatMap {
                (try? SophonMetadataClient.compareVersions($0, $0)) == .orderedSame ? $0 : nil
            }
            channel = values["channel"].flatMap { $0.isEmpty ? nil : $0 }
            subChannel = values["sub_channel"].flatMap { $0.isEmpty ? nil : $0 }
            publisher = values["cps"].flatMap { $0.isEmpty ? nil : $0.lowercased() }
        }

        func explicitRegion(for gameType: GameType) -> GameClientRegion? {
            let definition = gameType.definition
            let declared: GameClientRegion?
            if let gameBiz {
                if gameBiz == definition.mainlandBiz { declared = .cn }
                else if gameBiz == definition.globalBiz { declared = .global }
                else { return .unknown }
            } else {
                declared = nil
            }
            guard let uapc else { return declared }
            guard let object = try? JSONSerialization.jsonObject(with: Data(uapc.utf8)) as? [String: Any] else {
                return .unknown
            }
            let mainland = object[definition.mainlandBiz] != nil
            let global = definition.globalBiz.map { object[$0] != nil } ?? false
            guard mainland != global else { return .unknown }
            let otherGameKeys = GameType.allCases.filter { $0 != gameType }.flatMap {
                [$0.definition.mainlandBiz, $0.definition.globalBiz].compactMap { $0 }
            }
            guard otherGameKeys.allSatisfy({ object[$0] == nil }) else { return .unknown }
            let embedded: GameClientRegion = mainland ? .cn : .global
            return declared == nil || declared == embedded ? embedded : .unknown
        }
    }

    private nonisolated enum LocalFile {
        case missing, invalid, data(Data)
    }

    private nonisolated struct InstallMarker: Decodable {
        let game: GameType
        let region: GameClientRegion
    }

    /// A caller must already hold authorization for the installation directory.
    nonisolated static func resolve(_ gameType: GameType, at root: URL) -> Self {
        inspect(gameType, at: root).region
    }

    nonisolated struct InstallationEvidence {
        let region: GameClientRegion
        let allowsMainlandConfirmation: Bool
        let installedVersion: String?

        init(_ region: GameClientRegion, allowsMainlandConfirmation: Bool = false, installedVersion: String? = nil) {
            self.region = region
            self.allowsMainlandConfirmation = allowsMainlandConfirmation
            self.installedVersion = installedVersion
        }
    }

    nonisolated static func inspect(_ gameType: GameType, at root: URL) -> InstallationEvidence {
        let unknown = InstallationEvidence(.unknown)
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { return unknown }
        defer { close(directory) }

        let fields: IdentityFields?
        switch read(gameType.versionFileRelativePath, in: directory, limit: 1_048_576) {
        case .missing: fields = nil
        case .data(let data):
            guard let identity = IdentityFields(data) else { return unknown }
            fields = identity
        case .invalid: return unknown
        }

        // Only Genshin has different executable names for these regions.
        let mainlandExecutable = gameType == .genshinImpact && containsExecutable(gameType.definition.mainlandExecutableName, in: directory)
        let globalExecutable = gameType == .genshinImpact && containsExecutable("GenshinImpact.exe", in: directory)
        guard !(mainlandExecutable && globalExecutable) else { return unknown }
        let marker: GameClientRegion?
        switch read(".miplay-sophon-install.json", in: directory, limit: 4_096) {
        case .missing: marker = nil
        case .data(let data):
            guard let installation = try? JSONDecoder().decode(InstallMarker.self, from: data),
                  installation.game == gameType, installation.region != .unknown else { return unknown }
            marker = installation.region
        case .invalid: return unknown
        }

        let explicit = fields?.explicitRegion(for: gameType)
        guard explicit != .unknown else { return unknown }
        if fields?.bilibili == true {
            guard explicit != .global, !globalExecutable, marker == nil || marker == .channel,
                  gameType.bilibiliLauncherID != nil else { return unknown }
            return InstallationEvidence(.channel, installedVersion: fields?.version)
        }
        guard marker != .channel, explicit == nil || marker == nil || explicit == marker else { return unknown }
        if let publisher = fields?.publisher, fields?.globalPublisher != true, !["mihoyo", "gw_pc"].contains(publisher) {
            return unknown
        }

        if explicit == .global || globalExecutable || marker == .global || fields?.globalPublisher == true {
            guard !mainlandExecutable, marker != .cn, explicit != .cn,
                  fields?.channel.map({ $0 == "1" }) ?? true else { return unknown }
            return InstallationEvidence(.global, installedVersion: fields?.version)
        }
        if explicit == .cn || marker == .cn || (mainlandExecutable && fields?.officialMainland == true) {
            guard fields?.channel.map({ $0 == "1" }) ?? true,
                  fields?.subChannel.map({ $0 == "1" }) ?? true,
                  fields?.publisher.map({ ["mihoyo", "gw_pc"].contains($0) }) ?? true else { return unknown }
            return InstallationEvidence(.cn, installedVersion: fields?.version)
        }
        if fields?.officialMainland == true {
            return InstallationEvidence(.unknown, allowsMainlandConfirmation: true, installedVersion: fields?.version)
        }
        return unknown
    }

    private nonisolated static func read(_ name: String, in directory: Int32, limit: Int) -> LocalFile {
        let descriptor = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return errno == ENOENT ? .missing : .invalid }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= off_t(limit),
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return .invalid }
        return .data(data)
    }

    private nonisolated static func containsExecutable(_ name: String, in directory: Int32) -> Bool {
        var executable = stat()
        return fstatat(directory, name, &executable, AT_SYMLINK_NOFOLLOW) == 0
            && (executable.st_mode & S_IFMT) == S_IFREG
    }
}
