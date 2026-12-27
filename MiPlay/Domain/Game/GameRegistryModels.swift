// GameRegistryModels.swift
// MiPlay

import Foundation
import CryptoKit

// Source: Architecture Design -> Domain Model -> Game
/// Domain values persisted by GameRegistry.
// MARK: - Domain values

nonisolated public enum LaunchRecoveryKind: String, Codable, Sendable {
    case directoryAuthorization
    case gameFiles
    case wineEnvironment
    case graphicsComponents
    case diskSpace
    case systemCompatibility
    case networkPreparation
    case pendingUpdate
    case cleanup
    case process
}

public struct Game: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let type: GameType
    public var location: GameLocation?
    public var clientRegion: GameClientRegion
    private var alternateClientLocations: [String: GameLocation]
    public var state: GameBusinessState
    public var version: String?
    public var lastIntegrity: IntegritySummary?
    public var lastMetadata: GameMetadata?
    public var metadataFailure: String?
    /// Last launch diagnostic retained for the UI and support logs.
    public var lastLaunchFailure: String?
    public var lastLaunchRecoveryKind: LaunchRecoveryKind?
    public var lastLaunchDate: Date?
    public var solutionApplications: [SolutionApplication]

    nonisolated public var installPath: String? {
        get { location?.lastKnownPath }
        set {
            location = newValue.map { GameLocation.migrationRequired(gameID: id, path: $0) }
            clientRegion = .unknown
        }
    }

    /// The active authorization also lives in `location` so existing launch
    /// and download operations continue to have a single directory binding.
    nonisolated public var savedClientLocations: [GameClientRegion: GameLocation] {
        var locations: [GameClientRegion: GameLocation] = [:]
        for (key, saved) in alternateClientLocations {
            if let region = GameClientRegion(rawValue: key), saved.gameID == id, saved.bookmarkData != nil {
                locations[region] = saved
            }
        }
        if let location, location.gameID == id, location.bookmarkData != nil { locations[clientRegion] = location }
        return locations
    }

    nonisolated public init(
        id: String,
        type: GameType,
        installPath: String?,
        state: GameBusinessState,
        version: String?,
        lastIntegrity: IntegritySummary? = nil,
        lastMetadata: GameMetadata? = nil,
        metadataFailure: String? = nil,
        lastLaunchFailure: String? = nil,
        lastLaunchRecoveryKind: LaunchRecoveryKind? = nil,
        lastLaunchDate: Date?,
        solutionApplications: [SolutionApplication]
    ) {
        self.init(
            id: id,
            type: type,
            location: installPath.map { GameLocation.migrationRequired(gameID: id, path: $0) },
            state: state,
            version: version,
            lastIntegrity: lastIntegrity,
            lastMetadata: lastMetadata,
            metadataFailure: metadataFailure,
            lastLaunchFailure: lastLaunchFailure,
            lastLaunchRecoveryKind: lastLaunchRecoveryKind,
            lastLaunchDate: lastLaunchDate,
            solutionApplications: solutionApplications
        )
    }

    nonisolated public init(
        id: String,
        type: GameType,
        location: GameLocation?,
        clientRegion: GameClientRegion = .unknown,
        state: GameBusinessState,
        version: String?,
        lastIntegrity: IntegritySummary? = nil,
        lastMetadata: GameMetadata? = nil,
        metadataFailure: String? = nil,
        lastLaunchFailure: String? = nil,
        lastLaunchRecoveryKind: LaunchRecoveryKind? = nil,
        lastLaunchDate: Date?,
        solutionApplications: [SolutionApplication]
    ) {
        self.id = id
        self.type = type
        self.location = location
        self.clientRegion = clientRegion
        self.alternateClientLocations = [:]
        self.state = state
        self.version = version
        self.lastIntegrity = lastIntegrity
        self.lastMetadata = lastMetadata
        self.metadataFailure = metadataFailure
        self.lastLaunchFailure = lastLaunchFailure
        self.lastLaunchRecoveryKind = lastLaunchRecoveryKind
        self.lastLaunchDate = lastLaunchDate
        self.solutionApplications = solutionApplications
    }

    nonisolated public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        type = try container.decode(GameType.self, forKey: .type)
        if let decodedLocation = try container.decodeIfPresent(GameLocation.self, forKey: .location) {
            location = decodedLocation
        } else if let oldPath = try container.decodeIfPresent(String.self, forKey: .installPath) {
            location = GameLocation.migrationRequired(gameID: id, path: oldPath)
        } else {
            location = nil
        }
        clientRegion = try container.decodeIfPresent(GameClientRegion.self, forKey: .clientRegion) ?? .unknown
        alternateClientLocations = try container.decodeIfPresent([String: GameLocation].self, forKey: .alternateClientLocations) ?? [:]
        state = try container.decodeIfPresent(GameBusinessState.self, forKey: .state) ?? .notInstalled
        version = try container.decodeIfPresent(String.self, forKey: .version)
        lastIntegrity = try container.decodeIfPresent(IntegritySummary.self, forKey: .lastIntegrity)
        lastMetadata = try container.decodeIfPresent(GameMetadata.self, forKey: .lastMetadata)
        metadataFailure = try container.decodeIfPresent(String.self, forKey: .metadataFailure)
        lastLaunchFailure = try container.decodeIfPresent(String.self, forKey: .lastLaunchFailure)
        lastLaunchRecoveryKind = try container.decodeIfPresent(String.self, forKey: .lastLaunchRecoveryKind)
            .flatMap(LaunchRecoveryKind.init(rawValue:))
        lastLaunchDate = try container.decodeIfPresent(Date.self, forKey: .lastLaunchDate)
        solutionApplications = try container.decodeIfPresent([SolutionApplication].self, forKey: .solutionApplications) ?? []
    }

    nonisolated public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(location, forKey: .location)
        if clientRegion != .unknown { try container.encode(clientRegion, forKey: .clientRegion) }
        if !alternateClientLocations.isEmpty {
            try container.encode(alternateClientLocations, forKey: .alternateClientLocations)
        }
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(version, forKey: .version)
        try container.encodeIfPresent(lastIntegrity, forKey: .lastIntegrity)
        try container.encodeIfPresent(lastMetadata, forKey: .lastMetadata)
        try container.encodeIfPresent(metadataFailure, forKey: .metadataFailure)
        try container.encodeIfPresent(lastLaunchFailure, forKey: .lastLaunchFailure)
        try container.encodeIfPresent(lastLaunchRecoveryKind?.rawValue, forKey: .lastLaunchRecoveryKind)
        try container.encodeIfPresent(lastLaunchDate, forKey: .lastLaunchDate)
        try container.encode(solutionApplications, forKey: .solutionApplications)
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, location, installPath, clientRegion, alternateClientLocations, state, version, lastIntegrity, lastMetadata, metadataFailure, lastLaunchFailure, lastLaunchRecoveryKind, lastLaunchDate, solutionApplications
    }

    nonisolated mutating func activateClient(at next: GameLocation, region: GameClientRegion,
                                            installedVersion: String?, recovering: Bool) {
        let changesClient = clientRegion != region || location?.lastKnownPath != next.lastKnownPath
        if let location, location.bookmarkData != nil, clientRegion != region {
            alternateClientLocations[clientRegion.rawValue] = location
        }
        alternateClientLocations = alternateClientLocations.filter { key, saved in
            guard key != region.rawValue, saved.bookmarkData != next.bookmarkData else { return false }
            return saved.lastKnownPath == nil || saved.lastKnownPath != next.lastKnownPath
        }
        location = next
        clientRegion = region
        state = recovering ? .gameUpdating : .installed
        if changesClient {
            version = nil
            lastIntegrity = nil
            lastLaunchDate = nil
        }
        if let installedVersion { version = installedVersion }
        lastMetadata = nil
        metadataFailure = nil
        clearLaunchFailure()
    }

    nonisolated mutating func clearLaunchFailure() {
        lastLaunchFailure = nil
        lastLaunchRecoveryKind = nil
    }

    nonisolated public static func == (lhs: Game, rhs: Game) -> Bool { lhs.id == rhs.id }
}

/// The last successfully committed metadata snapshot for one Game ID.
nonisolated public struct GameMetadata: Codable, Sendable, Equatable {
    public let gameID: String
    public let locationRevision: Int?
    public let readAt: Date
    public let latestVersion: String?
    public let outcome: VersionChecker.Outcome
    public let localEvidence: VersionChecker.LocalEvidence
    public let conflictDetails: [String]

    nonisolated public init(
        gameID: String,
        latestVersion: String?,
        outcome: VersionChecker.Outcome,
        localEvidence: VersionChecker.LocalEvidence,
        conflictDetails: [String] = []
    ) {
        self.gameID = gameID
        self.locationRevision = localEvidence.locationRevision
        self.readAt = localEvidence.readAt
        self.latestVersion = latestVersion
        self.outcome = outcome
        self.localEvidence = localEvidence
        self.conflictDetails = conflictDetails
    }
}

nonisolated public struct IntegritySummary: Codable, Sendable, Equatable {
    public let version: String?
    public let locationDigest: String?
    public let errors: [String]?

    nonisolated static func digest(_ bookmark: Data?) -> String? {
        bookmark.map { SHA256.hash(data: $0).lowercaseHexString }
    }

    nonisolated func isCurrent(for game: Game) -> Bool {
        version != nil && version == game.version && locationDigest != nil &&
            locationDigest == Self.digest(game.location?.bookmarkData)
    }

    nonisolated func repairPaths(for game: Game) -> Set<String> {
        guard isCurrent(for: game), status == FileIntegrityVerifier.VerificationStatus.failed.rawValue else { return [] }
        return Set(missingFiles + corruptedFiles)
    }

    public let status: String
    public let checkedAt: Date
    public let totalFiles: Int
    public let verifiedFiles: Int
    public let missingFiles: [String]
    public let corruptedFiles: [String]

    nonisolated public init(
        status: String,
        checkedAt: Date,
        totalFiles: Int,
        verifiedFiles: Int,
        missingFiles: [String],
        corruptedFiles: [String],
        version: String? = nil,
        locationDigest: String? = nil,
        errors: [String]? = nil
    ) {
        self.version = version
        self.locationDigest = locationDigest
        self.errors = errors
        self.status = status
        self.checkedAt = checkedAt
        self.totalFiles = totalFiles
        self.verifiedFiles = verifiedFiles
        self.missingFiles = missingFiles
        self.corruptedFiles = corruptedFiles
    }
}

public struct SolutionApplication: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let solutionId: String
    public let gameId: String
    public let appliedDate: Date
    public var state: SolutionApplicationState
    public var notes: String?

    nonisolated public init(id: String, solutionId: String, gameId: String, appliedDate: Date, state: SolutionApplicationState, notes: String? = nil) {
        self.id = id
        self.solutionId = solutionId
        self.gameId = gameId
        self.appliedDate = appliedDate
        self.state = state
        self.notes = notes
    }

    nonisolated public static func == (lhs: SolutionApplication, rhs: SolutionApplication) -> Bool { lhs.id == rhs.id }
}
