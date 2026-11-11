import Foundation

/// Routes each game to its own lifecycle actor. A session owns its process,
/// Wine environment lease, staged files and exit recovery independently.
public actor LaunchOrchestrator {
    public enum LaunchError: Error, LocalizedError, Sendable {
        case validationFailed([PreLaunchValidator.ValidationError])
        case wineEnvironmentError(String)
        case processLaunchFailed(String)
        case processTimeout(String)
        case processExited(exitCode: Int32, signal: Int32? = nil, output: String)
        case gameAlreadyRunning(String)
        case permissionDenied(String)
        case persistenceFailed(String)
        case recoveryRequired(String)
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .validationFailed(let errors): return "启动校验失败: \(errors.map { $0.localizedDescription }.joined(separator: "; "))"
            case .wineEnvironmentError(let detail): return "Wine 环境错误: \(detail)"
            case .processLaunchFailed(let detail): return "进程启动失败: \(detail)"
            case .processTimeout(let detail): return "进程确认超时: \(detail)"
            case .processExited(let code, let signal, let output):
                return GameExitDiagnostic.summary(
                    statusCode: signal ?? code,
                    terminatedBySignal: signal != nil,
                    output: output
                )
            case .gameAlreadyRunning(let name): return "\(name) 已在运行"
            case .permissionDenied(let detail): return "游戏目录权限未确认: \(detail)"
            case .persistenceFailed(let detail): return "启动结果保存失败: \(detail)"
            case .recoveryRequired(let detail): return "启动清理未确认: \(detail)"
            case .cancelled: return "启动已取消，清理已确认"
            }
        }
    }

    public enum LaunchPhase: Sendable, Equatable {
        case validating
        case preparingWine
        case launching
        case confirming
        case completed
        case failed(String)
    }

    public enum LaunchResult: Sendable {
        case success(processId: UUID)
        case failure(LaunchError)
    }

    private let preLaunchValidator: PreLaunchValidator
    private let wineRuntimeProvider: WineRuntimeProvider
    private let wineVersionManager: WineVersionManager
    private let processManager: ProcessManager
    private let performanceOptionManager: PerformanceOptionManager
    private let gameRegistry: GameRegistry
    private let fileSystemRepository: GameFileSystemRepository
    private let logWriter: LogWriter
    private let applicationLauncher: ApplicationLauncher


    private var sessions: [String: GameLaunchSession] = [:]
    private var legacyRecoveryInProgress = false

    public init(
        preLaunchValidator: PreLaunchValidator,
        wineRuntimeProvider: WineRuntimeProvider,
        wineVersionManager: WineVersionManager,
        processManager: ProcessManager,
        performanceOptionManager: PerformanceOptionManager,
        gameRegistry: GameRegistry,
        fileSystemRepository: GameFileSystemRepository? = nil,
        logWriter: LogWriter,
        applicationLauncher: ApplicationLauncher = ApplicationLauncher()
    ) {
        self.preLaunchValidator = preLaunchValidator
        self.wineRuntimeProvider = wineRuntimeProvider
        self.wineVersionManager = wineVersionManager
        self.processManager = processManager
        self.performanceOptionManager = performanceOptionManager
        self.gameRegistry = gameRegistry
        self.fileSystemRepository = fileSystemRepository ?? GameFileSystemRepository()
        self.logWriter = logWriter
        self.applicationLauncher = applicationLauncher
    }

    private func session(for gameID: String) -> GameLaunchSession {
        if let existing = sessions[gameID] { return existing }
        let created = GameLaunchSession(
            gameID: gameID,
            preLaunchValidator: preLaunchValidator,
            wineRuntimeProvider: wineRuntimeProvider,
            wineVersionManager: wineVersionManager,
            processManager: processManager,
            performanceOptionManager: performanceOptionManager,
            gameRegistry: gameRegistry,
            fileSystemRepository: fileSystemRepository,
            logWriter: logWriter,
            applicationLauncher: applicationLauncher
        )
        sessions[gameID] = created
        return created
    }

    public func launch(game: Game) async -> LaunchResult {
        guard !legacyRecoveryInProgress else {
            return .failure(.recoveryRequired("旧共享 Wine 环境正在恢复，请稍后再启动"))
        }
        return await session(for: game.id).launch(game: game)
    }

    public func cancelLaunch(gameID: String) async {
        await sessions[gameID]?.cancelLaunch()
    }

    /// Compatibility for callers that have only ever owned one session. An
    /// ambiguous request never chooses and terminates an arbitrary game.
    public func cancelLaunch() async {
        var active: [GameLaunchSession] = []
        for session in sessions.values where await session.hasActiveSession() {
            active.append(session)
        }
        guard active.count == 1 else { return }
        await active[0].cancelLaunch()
    }

    public func retryProcessExitRecovery(recordID: String) async throws {
        let pending = await gameRegistry.pendingRecoveryRecords()
        guard let record = pending.first(where: { $0.id == recordID }),
              record.kind == "processExit" || record.kind == "restartReconciliation",
              let gameID = record.gameID else {
            throw LaunchError.recoveryRequired("退出恢复事实不存在或尚不可读取")
        }
        let legacy = Self.isLegacySharedRecovery(record)
        if legacy {
            guard !legacyRecoveryInProgress else { throw LaunchError.recoveryRequired("旧共享 Wine 环境正在恢复") }
            legacyRecoveryInProgress = true
            defer { legacyRecoveryInProgress = false }
            for session in sessions.values where await session.hasActiveSession() {
                throw LaunchError.recoveryRequired("游戏会话仍在进行，暂缓恢复旧共享 Wine 环境")
            }
            try await session(for: gameID).retryProcessExitRecovery(recordID: recordID, legacyShared: true)
        } else {
            guard !legacyRecoveryInProgress else { throw LaunchError.recoveryRequired("旧共享 Wine 环境正在恢复") }
            try await session(for: gameID).retryProcessExitRecovery(recordID: recordID, legacyShared: false)
        }
    }

    nonisolated static func isLegacySharedRecovery(_ record: RecoveryRecord) -> Bool {
        record.payload["wineEnvironmentScope"] != "perGame" || record.gameID == nil
    }

    nonisolated static func recoveryBlocksLaunch(_ record: RecoveryRecord, gameID: String) -> Bool {
        guard ["processExit", "restartReconciliation", "persistenceRecovery"].contains(record.kind) else { return false }
        return isLegacySharedRecovery(record) || record.gameID == gameID
    }

    nonisolated static func canRetryProcessExitRecovery(hasActiveSession: Bool, sessionProcessExited: Bool) -> Bool {
        !hasActiveSession || sessionProcessExited
    }
}
