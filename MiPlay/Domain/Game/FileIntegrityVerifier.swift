//
//  FileIntegrityVerifier.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import Foundation

// Source: Architecture Design -> Service Contract -> FileIntegrityVerifier
// Source: Architecture Design -> Domain Model -> IntegrityCheckResult

/// Verifies every entry in a versioned, non-empty manifest. No manifest means that
/// integrity is unsupported; file existence alone is not a positive result.
public actor FileIntegrityVerifier {
    public enum VerificationError: Error, LocalizedError, Sendable {
        case pathNotAccessible(String)
        case readFailed(String)
        case manifestMissing(String)
        case bookmarkRefreshRequired(String)
        case bookmarkRefreshPersistenceFailed(String)

        public var errorDescription: String? {
            switch self {
            case .pathNotAccessible(let path): return L10n.text("路径不可达: %@", String(describing: path))
            case .readFailed(let detail): return L10n.text("文件读取失败: %@", String(describing: detail))
            case .manifestMissing(let detail): return L10n.text("校验清单缺失: %@", String(describing: detail))
            case .bookmarkRefreshRequired(let detail): return L10n.text("授权凭据需要刷新并保存: %@", String(describing: detail))
            case .bookmarkRefreshPersistenceFailed(let detail): return L10n.text("授权凭据刷新保存失败: %@", String(describing: detail))
            }
        }
    }

    public enum VerificationStatus: String, Sendable, Equatable {
        case passed = "IntegrityPassed"
        case failed = "IntegrityFailed"
        case unsupported = "IntegrityUnsupported"
        case cancelled = "Cancelled"
    }

    public struct Manifest: Codable, Sendable, Equatable {
        public let gameID: String
        public let version: String?
        public let channel: String?
        public let subChannel: String?
        public let files: [String: String]
        public let fileSizes: [String: Int64]

        public init(
            gameID: String,
            version: String? = nil,
            channel: String? = nil,
            subChannel: String? = nil,
            files: [String: String],
            fileSizes: [String: Int64] = [:]
        ) {
            self.gameID = gameID
            self.version = version
            self.channel = channel
            self.subChannel = subChannel
            self.files = files
            self.fileSizes = fileSizes
        }
    }

    public struct VerificationResult: Sendable, Equatable {
        public let status: VerificationStatus
        public let passed: Bool
        public let totalFiles: Int
        public let verifiedFiles: Int
        public let missingFiles: [String]
        public let corruptedFiles: [String]
        public let extraFiles: [String]
        public let errors: [String]
        public let hashedFiles: Int
        public let cachedFiles: Int
        public let hashedBytes: Int64

        public init(
            status: VerificationStatus,
            totalFiles: Int,
            verifiedFiles: Int,
            missingFiles: [String] = [],
            corruptedFiles: [String] = [],
            extraFiles: [String] = [],
            errors: [String] = [],
            hashedFiles: Int = 0,
            cachedFiles: Int = 0,
            hashedBytes: Int64 = 0
        ) {
            self.status = status
            self.passed = status == .passed
            self.totalFiles = totalFiles
            self.verifiedFiles = verifiedFiles
            self.missingFiles = missingFiles
            self.corruptedFiles = corruptedFiles
            self.extraFiles = extraFiles
            self.errors = errors
            self.hashedFiles = hashedFiles
            self.cachedFiles = cachedFiles
            self.hashedBytes = hashedBytes
        }

        public static let empty = VerificationResult(status: .unsupported, totalFiles: 0, verifiedFiles: 0)
    }

    private let fileSystemRepository: GameFileSystemRepository
    private let gameRegistry: GameRegistry?
    private let injectedManifests: [GameType: Manifest]
    private let logWriter: LogWriter?

    public init(
        fileSystemRepository: GameFileSystemRepository,
        manifests: [GameType: Manifest] = [:],
        gameRegistry: GameRegistry? = nil,
        logWriter: LogWriter? = nil
    ) {
        self.fileSystemRepository = fileSystemRepository
        self.injectedManifests = manifests
        self.gameRegistry = gameRegistry
        self.logWriter = logWriter
    }

    public func verify(gameType: GameType) async throws -> VerificationResult {
        throw VerificationError.pathNotAccessible(L10n.text("未设置安装路径"))
    }

    public func verify(game: Game) async throws -> VerificationResult {
        guard let location = game.location, location.bookmarkData != nil else {
            throw VerificationError.pathNotAccessible(L10n.text("游戏目录尚未获得有效授权"))
        }
        let access = try fileSystemRepository.acquireSecurityScopedAccess(location)
        defer { access.stop() }
        if access.resolvedLocation.requiresPersistenceUpdate(from: location) {
            guard let gameRegistry else {
                throw VerificationError.bookmarkRefreshRequired(L10n.text("缺少 GameRegistry 提交边界"))
            }
            do {
                try await gameRegistry.updateResolvedLocation(id: game.id, location: access.resolvedLocation)
            } catch {
                throw VerificationError.bookmarkRefreshPersistenceFailed(error.localizedDescription)
            }
        }
        return try await verify(
                gameType: game.type,
                installPath: access.url.path,
                expectedVersion: game.version
        )
    }

    /// Testable and scoped callers use this method while they hold the bookmark scope.
    /// Internal scoped test seam. Production callers must use `verify(game:)`,
    /// which owns bookmark resolution, stale refresh and the access lease.
    internal func verify(
        gameType: GameType,
        installPath: String?,
        expectedVersion: String? = nil,
        expectedExecutable: String? = nil,
        forceFullScan: Bool = false,
        progress: (@Sendable (Double?) async -> Void)? = nil
    ) async throws -> VerificationResult {
        await logWriter?.record(.init(
            level: .info,
            module: "FileIntegrityVerifier",
            eventName: "integrity.start",
            gameID: gameType.rawValue,
            phase: "verify",
            result: "inProgress",
            messageCode: "integrity.start"
        ))
        guard let path = installPath, fileSystemRepository.validatePath(path) else {
            await logWriter?.record(.init(
                level: .error,
                module: "FileIntegrityVerifier",
                eventName: "integrity.result",
                gameID: gameType.rawValue,
                phase: "verify",
                result: "failed",
                errorCategory: "permissionDenied",
                messageCode: "integrity.path_unavailable"
            ))
            throw VerificationError.pathNotAccessible(installPath ?? L10n.text("未设置安装路径"))
        }
        guard let manifest = try loadManifest(for: gameType) else {
            let cache = await fileSystemRepository.appSupportDirectory().appendingPathComponent("IntegrityCache", isDirectory: true)
            let result = try await InstalledPackageIntegrityVerifier.verify(
                gameType: gameType, root: URL(fileURLWithPath: path, isDirectory: true),
                expectedVersion: expectedVersion, expectedExecutable: expectedExecutable,
                cacheDirectory: cache, forceFullScan: forceFullScan, progress: progress
            )
            return await report(result, for: gameType)
        }
        guard manifest.gameID == gameType.rawValue, !manifest.files.isEmpty else {
            await logWriter?.record(.init(
                level: .error,
                module: "FileIntegrityVerifier",
                eventName: "integrity.manifest",
                gameID: gameType.rawValue,
                phase: "manifest",
                result: "failed",
                errorCategory: "conflict",
                messageCode: "integrity.manifest_mismatch",
                fields: ["fileCount": String(manifest.files.count)]
            ))
            return VerificationResult(
                status: .unsupported,
                totalFiles: manifest.files.count,
                verifiedFiles: 0,
                errors: [L10n.text("校验清单与游戏或版本不匹配")]
            )
        }
        guard manifest.version == nil || manifest.version == expectedVersion else {
            await logWriter?.record(.init(
                level: .error,
                module: "FileIntegrityVerifier",
                eventName: "integrity.manifest",
                gameID: gameType.rawValue,
                phase: "manifest",
                result: "failed",
                errorCategory: "conflict",
                messageCode: "integrity.manifest_version_conflict"
            ))
            return VerificationResult(
                status: .unsupported,
                totalFiles: manifest.files.count,
                verifiedFiles: 0,
                errors: [L10n.text("校验清单版本与当前游戏版本不匹配或无法确认")]
            )
        }
        let result = try await verifyFiles(at: path, manifest: manifest, progress: progress)
        return await report(result, for: gameType)
    }

    private func report(_ result: VerificationResult, for gameType: GameType) async -> VerificationResult {
        await logWriter?.record(.init(
            level: result.status == .passed ? .info : .warning,
            module: "FileIntegrityVerifier",
            eventName: "integrity.result",
            gameID: gameType.rawValue,
            phase: "verify",
            result: result.status == .passed ? "completed" : "failed",
            errorCategory: result.status == .passed ? "none" : "integrityFailed",
            messageCode: result.status == .passed ? "integrity.passed" : "integrity.failed",
            fields: [
                "fileCount": String(result.totalFiles),
                "changed": String(result.corruptedFiles.count),
                "hashedFiles": String(result.hashedFiles),
                "cachedFiles": String(result.cachedFiles),
                "hashedBytes": String(result.hashedBytes)
            ]
        ))
        return result
    }

    // MARK: - Manifest and verification

    private func loadManifest(for gameType: GameType) throws -> Manifest? {
        if let injected = injectedManifests[gameType], !injected.files.isEmpty { return injected }

        let resourceName = gameType.rawValue
        guard let url = Bundle.main.url(
            forResource: resourceName,
            withExtension: "json",
            subdirectory: "IntegrityManifests"
        ) ?? Bundle.main.url(forResource: resourceName, withExtension: "json") else {
            return nil
        }
        do {
            return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        } catch {
            throw VerificationError.manifestMissing(L10n.text("清单无法读取: %@", String(describing: error.localizedDescription)))
        }
    }

    private func verifyFiles(at path: String, manifest: Manifest, progress: (@Sendable (Double?) async -> Void)?) async throws -> VerificationResult {
        var missing: [String] = []
        var corrupted: [String] = []
        var verified = 0
        var hashedFiles = 0
        var hashedBytes: Int64 = 0

        var meter = IntegrityProgressMeter()
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let repository = fileSystemRepository
        let paths = manifest.files.keys.sorted()
        var completed = 0
        if let progress, let initial = meter.sample(0) { await progress(initial) }
        enum Status: Sendable { case missing, corrupted, hashed(passed: Bool, bytes: Int64) }
        try await IntegrityWorkers.forEach(paths, at: root) { relativePath -> Status in
            let fileURL = root.appendingPathComponent(relativePath).standardizedFileURL
            guard fileURL.path.hasPrefix(root.path + "/"), repository.validatePath(fileURL.path) else { return .missing }
            do {
                let size = try await repository.fileSize(at: fileURL.path)
                if let expectedSize = manifest.fileSizes[relativePath] {
                    guard expectedSize >= 0, size == UInt64(expectedSize) else { return .corrupted }
                }
                let actual = try await repository.calculateSHA256(of: fileURL.path)
                return .hashed(passed: actual.caseInsensitiveCompare(manifest.files[relativePath]!) == .orderedSame,
                               bytes: Int64(clamping: size))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw VerificationError.readFailed("\(relativePath): \(error.localizedDescription)")
            }
        } consume: { relativePath, status in
            switch status {
            case .missing: missing.append(relativePath)
            case .corrupted: corrupted.append(relativePath)
            case .hashed(let passed, let bytes):
                hashedFiles += 1
                hashedBytes += bytes
                if passed { verified += 1 } else { corrupted.append(relativePath) }
            }
            completed += 1
            if let progress, let fraction = meter.sample(Double(completed) / Double(paths.count)) { await progress(fraction) }
        }
        missing.sort()
        corrupted.sort()

        if missing.isEmpty && corrupted.isEmpty { await progress?(1) }
        return VerificationResult(
            status: missing.isEmpty && corrupted.isEmpty ? .passed : .failed,
            totalFiles: manifest.files.count,
            verifiedFiles: verified,
            missingFiles: missing,
            corruptedFiles: corrupted,
            hashedFiles: hashedFiles,
            hashedBytes: hashedBytes
        )
    }
}

// The scheduler persists progress. Emit at most once per percentage point and
// once per second; reserve 100% for the final stamp and manifest checks.
nonisolated struct IntegrityProgressMeter {
    private var previousPercent = -1
    private var previousTime: ContinuousClock.Instant?

    mutating func sample(_ fraction: Double, at now: ContinuousClock.Instant = .now) -> Double? {
        let percent = min(99, max(0, Int(fraction * 100)))
        guard percent > previousPercent,
              previousTime.map({ now - $0 >= .seconds(1) }) ?? true else { return nil }
        previousPercent = percent
        previousTime = now
        return Double(percent) / 100
    }
}
