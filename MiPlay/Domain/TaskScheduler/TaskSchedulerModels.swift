//
//  TaskSchedulerModels.swift
//  MiPlay
//

import Foundation

// Source: Architecture Design -> Task Queue -> TaskScheduler
// Source: Architecture Design -> ADR 008 -> task facts are separate from business outcome

public enum ScheduledTaskType: String, Codable, Sendable, CaseIterable {
    case gameLaunch = "GameLaunch"
    case gameInstall = "GameInstall"
    case gameUpdate = "GameUpdate"
    case gamePredownload = "GamePredownload"
    case solutionApply = "SolutionApply"
    case solutionRevert = "SolutionRevert"
    case versionCheck = "VersionCheck"
    case gameRepair = "GameRepair"
    case integrityVerification = "IntegrityVerification"
    /// Legacy task name retained only for decoding old task history.
    @available(*, deprecated, message: "Use WineRuntimeSetup")
    case wineVersionDownload = "WineVersionDownload"
    case wineRuntimeSetup = "WineRuntimeSetup"
    case wineCatalogQuery = "WineCatalogQuery"
    case backgroundMediaLoad = "BackgroundMediaLoad"
    case logExport = "LogExport"

    nonisolated public static let allCases: [ScheduledTaskType] = [
        .gameLaunch,
        .gameInstall,
        .gameUpdate,
        .gamePredownload,
        .solutionApply,
        .solutionRevert,
        .versionCheck,
        .gameRepair,
        .integrityVerification,
        .wineRuntimeSetup,
        .backgroundMediaLoad,
        .logExport
    ]

    nonisolated var isBackground: Bool {
        switch self {
        case .gameRepair, .gameInstall, .gameUpdate, .gamePredownload, .versionCheck, .integrityVerification, .backgroundMediaLoad, .wineCatalogQuery:
            return true
        default:
            return false
        }
    }

    nonisolated var isCancellable: Bool { self != .solutionRevert }

    nonisolated var priority: ScheduledPriority {
        switch self {
        case .gameLaunch: return .userBlocking
        case .gameRepair, .gameInstall, .gameUpdate, .gamePredownload, .solutionApply, .solutionRevert, .wineVersionDownload, .wineRuntimeSetup, .logExport: return .userInitiated
        case .versionCheck, .integrityVerification, .backgroundMediaLoad, .wineCatalogQuery: return .background
        }
    }
}

public enum ScheduledPriority: Int, Codable, Sendable {
    case background = 0
    case userInitiated = 1
    case userBlocking = 2
}

public enum ScheduledTaskState: String, Codable, Sendable {
    case pending
    case running
    case completed
    case failed
    case cancelled
}

nonisolated public struct ScheduledTaskID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let id: String

    nonisolated public init(_ id: String = UUID().uuidString) { self.id = id }
    nonisolated public var description: String { id }
    nonisolated public static func == (lhs: ScheduledTaskID, rhs: ScheduledTaskID) -> Bool { lhs.id == rhs.id }
    nonisolated public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

public enum TaskCancellationPolicy: String, Codable, Sendable {
    case beforeSideEffect
    case cleanupAfterSideEffect
    case notCancellable
}

public struct ScheduledTask: Codable, Sendable, Identifiable, Equatable {
    nonisolated static let firstRunMediaKey = "firstRunMedia"
    /// Once the installer enters this phase, it must finish committing or
    /// roll back. Cancellation is no longer an actionable user request.
    nonisolated public static let sophonCommitPhaseDescription = "正在安装游戏文件（此阶段无法取消）"
    nonisolated public static let sophonWaitingForGameExitPhaseDescription = "更新已下载，等待游戏退出后安装"
    nonisolated static let sophonLowSpaceWaitingForGameExitPhaseDescription = "磁盘空间不足，等待游戏退出后分批更新"
    nonisolated static let sophonRegionContextKey = "clientRegion"
    nonisolated static let clientConversionSourceKey = "clientConversionSource"
    nonisolated static let clientConversionTargetKey = "clientConversionTarget"
    public let id: ScheduledTaskID
    public let intentID: UUID
    public let type: ScheduledTaskType
    public let gameId: String?
    public let priority: ScheduledPriority
    public let context: [String: String]
    public let createdAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var state: ScheduledTaskState
    public var phaseDescription: String
    public var progress: Double?
    /// Live byte counts belong to this revision. Task history stores only the phase and fraction.
    public internal(set) var downloadProgress: TaskDownloadProgress?
    public var outcome: String?
    public var error: String?
    public var recovery: String?
    public var revision: UInt64

    nonisolated var progressEvent: TaskProgress {
        let phase = L10n.text(phaseDescription)
        return TaskProgress(taskId: id, phase: phase, progress: progress, statusText: phase,
                            download: downloadProgress)
    }

    nonisolated var isClientConversion: Bool {
        type == .gameUpdate && (context[Self.clientConversionSourceKey] != nil || context[Self.clientConversionTargetKey] != nil)
    }

    nonisolated var clientConversionSource: GameClientRegion? {
        context[Self.clientConversionSourceKey].flatMap(GameClientRegion.init(rawValue:))
    }

    nonisolated var clientConversionTarget: GameClientRegion? {
        context[Self.clientConversionTargetKey].flatMap(GameClientRegion.init(rawValue:))
    }

    nonisolated public var cancellationPolicy: TaskCancellationPolicy {
        if (type == .gameInstall || type == .gameUpdate), phaseDescription == Self.sophonCommitPhaseDescription {
            return .notCancellable
        }
        switch type {
        case .solutionRevert: return .notCancellable
        case .gameLaunch, .gameRepair, .gameInstall, .gameUpdate, .gamePredownload, .solutionApply, .wineVersionDownload, .wineRuntimeSetup: return .cleanupAfterSideEffect
        case .versionCheck, .integrityVerification, .backgroundMediaLoad, .wineCatalogQuery, .logExport: return .beforeSideEffect
        }
    }

    nonisolated public init(
        id: ScheduledTaskID = ScheduledTaskID(),
        intentID: UUID = UUID(),
        type: ScheduledTaskType,
        gameId: String?,
        priority: ScheduledPriority? = nil,
        context: [String: String] = [:],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.intentID = intentID
        self.type = type
        self.gameId = gameId
        self.priority = priority ?? type.priority
        self.context = context
        self.createdAt = createdAt
        self.startedAt = nil
        self.endedAt = nil
        self.state = .pending
        self.phaseDescription = "等待执行"
        self.progress = nil
        self.outcome = nil
        self.error = nil
        self.recovery = nil
        self.revision = 0
    }
}

public struct TaskDownloadProgress: Codable, Sendable, Equatable {
    public let bytesReceived: Int64
    public let totalBytes: Int64
    public let speed: Double
    public let isTransferring: Bool

    nonisolated public init(bytesReceived: Int64, totalBytes: Int64, speed: Double, isTransferring: Bool = false) {
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.speed = speed
        self.isTransferring = isTransferring
    }
}

public struct TaskProgress: Sendable, Equatable {
    public let taskId: ScheduledTaskID
    public let phase: String
    public let progress: Double?
    public let statusText: String
    public let download: TaskDownloadProgress?

    nonisolated public init(
        taskId: ScheduledTaskID,
        phase: String,
        progress: Double? = nil,
        statusText: String,
        download: TaskDownloadProgress? = nil
    ) {
        self.taskId = taskId
        self.phase = phase
        self.progress = progress
        self.statusText = statusText
        self.download = download
    }
}

public struct TaskEvent: Sendable {
    public let sequence: UInt64
    public let snapshot: ScheduledTask
    public let persistence: PersistenceMarker

    public enum PersistenceMarker: String, Sendable, Equatable {
        case committed
        case memoryOnly
        case recoveryRequired
    }
}

/// A task receipt is returned only after the pending record has been written
/// and read back by PersistenceStore.
public struct TaskReceipt: Sendable, Equatable {
    public let taskID: ScheduledTaskID
    public let intentID: UUID
    public let eventCursor: UInt64
    public let resourceKeys: [String]
    public let cancellationPolicy: TaskCancellationPolicy
    public let persistence: TaskEvent.PersistenceMarker

    nonisolated public init(
        taskID: ScheduledTaskID,
        intentID: UUID,
        eventCursor: UInt64,
        resourceKeys: [String],
        cancellationPolicy: TaskCancellationPolicy,
        persistence: TaskEvent.PersistenceMarker
    ) {
        self.taskID = taskID
        self.intentID = intentID
        self.eventCursor = eventCursor
        self.resourceKeys = resourceKeys
        self.cancellationPolicy = cancellationPolicy
        self.persistence = persistence
    }
}
