//
//  WineVersionDownloader.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

@preconcurrency import Foundation

// Source: Architecture Design → Service Contract → WineVersionDownloader
// Source: Architecture Design → ADR 011 → Wine 版本管理双层分离
// Source: Architecture Design → ADR 008 → URLSession 原生网络栈

/// Wine 版本下载与解压器。
/// 从 yaagl/anime-game-wine 的 GitHub Release 下载 `.tar.xz` 压缩包，
/// 验证下载完整性，解压到目标版本存储目录。
/// 由 WineVersionManager 驱动，自身不管理业务状态。
public actor WineVersionDownloader {
    public enum DownloaderError: Error, LocalizedError {
        case apiUnavailable(String)
        case apiForbidden(String)
        case apiNotFound(String)
        case apiRateLimited(String)
        case apiServerError(statusCode: Int, detail: String)
        case assetForbidden(String)
        case assetRateLimited(String)
        case assetServerError(statusCode: Int, detail: String)
        case assetResourceNotFound(String)
        case resourceNotFound(String)
        case assetNotFound(String)
        case downloadFailed(String)
        case integrityCheckFailed(String)
        case extractionFailed(String)
        case diskSpaceInsufficient(String)
        case cancelled
        case cleanupFailed(String)

        public var errorDescription: String? {
            switch self {
            case .apiUnavailable(let detail):
                return L10n.text("GitHub API 不可用: %@", String(describing: detail))
            case .apiForbidden(let detail):
                return L10n.text("Wine 来源 API 访问被拒绝: %@", String(describing: detail))
            case .apiNotFound(let detail):
                return L10n.text("Wine 来源 API 资源不存在: %@", String(describing: detail))
            case .apiRateLimited(let detail):
                return L10n.text("Wine 来源 API 受到速率限制: %@", String(describing: detail))
            case .apiServerError(let statusCode, let detail):
                return L10n.text("Wine 来源 API 服务错误 (HTTP %@): %@", String(describing: statusCode), String(describing: detail))
            case .assetForbidden(let detail):
                return L10n.text("Wine 下载资源访问被拒绝: %@", String(describing: detail))
            case .assetRateLimited(let detail):
                return L10n.text("Wine 下载资源受到速率限制: %@", String(describing: detail))
            case .assetServerError(let statusCode, let detail):
                return L10n.text("Wine 下载资源服务错误 (HTTP %@): %@", String(describing: statusCode), String(describing: detail))
            case .assetResourceNotFound(let detail):
                return L10n.text("Wine 下载资源不存在: %@", String(describing: detail))
            case .resourceNotFound(let detail):
                return L10n.text("Wine 下载资源不存在: %@", String(describing: detail))
            case .assetNotFound(let name):
                return L10n.text("未找到匹配的下载资源: %@", String(describing: name))
            case .downloadFailed(let detail):
                return L10n.text("下载失败: %@", String(describing: detail))
            case .integrityCheckFailed(let detail):
                return L10n.text("完整性校验失败: %@", String(describing: detail))
            case .extractionFailed(let detail):
                return L10n.text("解压失败: %@", String(describing: detail))
            case .diskSpaceInsufficient(let detail):
                return L10n.text("磁盘空间不足: %@", String(describing: detail))
            case .cancelled:
                return L10n.text("Wine 下载已取消")
            case .cleanupFailed(let detail):
                return L10n.text("Wine 下载清理失败: %@", String(describing: detail))
            }
        }
    }

    /// 下载阶段进度
    public enum DownloadPhase: Sendable {
        case fetchingMetadata
        case downloading(progress: Double, speed: Double, bytesReceived: Int64, totalBytes: Int64)
        case verifying
        case extracting(progress: Double)
        case installing
        case installed(versionPath: String)
        case completed(versionPath: String)
        case failed(String)
        case failedWithFailure(NetworkDownloadProvider.DownloadFailure)
        case cancelled
        case recoveryRequired(String)
    }

    /// Identity returned by the policy-validated catalog. The downloader never
    /// accepts a caller-provided URL without this identity envelope.
    internal struct ApprovedAsset: Sendable, Equatable {
        let sourceID: String
        let tagName: String
        let url: URL
        let assetName: String
        let fileSize: Int64
        let expectedSHA256: String?

        nonisolated init(
            sourceID: String,
            tagName: String,
            url: URL,
            assetName: String,
            fileSize: Int64,
            expectedSHA256: String? = nil
        ) {
            self.sourceID = sourceID
            self.tagName = tagName
            self.url = url
            self.assetName = assetName
            self.fileSize = fileSize
            self.expectedSHA256 = expectedSHA256
        }
    }

    /// A staging identity is valid only below the managed WineVersions/.staging
    /// directory. It is deliberately not constructible from the public API.
    internal struct ManagedStaging: Sendable, Equatable {
        let rootURL: URL
        let directoryURL: URL

        init(rootURL: URL, directoryURL: URL) throws {
            let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
            let canonicalDirectory = directoryURL.resolvingSymlinksInPath().standardizedFileURL
            let rootPath = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"

            let parent = canonicalRoot.deletingLastPathComponent()
            let isStable = parent.lastPathComponent == "WineVersions"
            let isExperiment = parent.deletingLastPathComponent().lastPathComponent == "WineExperiments"
                && WineRuntimeVariant.selectableCases.contains {
                    $0.isExperimental && $0.runtimeTag == parent.lastPathComponent
                }
            guard canonicalRoot.lastPathComponent == ".staging",
                  (isStable || isExperiment),
                  canonicalDirectory.path.hasPrefix(rootPath),
                  canonicalDirectory.path != canonicalRoot.path,
                  canonicalDirectory.path.hasPrefix(rootPath) else {
                throw DownloaderError.extractionFailed(L10n.text("解压 staging 不在 MiPlay 托管目录内"))
            }

            // The destination itself may not be a symlink. A symlink below the
            // staging directory is checked again after extraction.
            if let values = try? directoryURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw DownloaderError.extractionFailed(L10n.text("解压 staging 不能是符号链接"))
            }
            self.rootURL = canonicalRoot
            self.directoryURL = canonicalDirectory
        }

        var archiveURL: URL {
            directoryURL.appendingPathComponent("wine.tar.xz", isDirectory: false)
        }
    }

    internal let networkProvider: NetworkDownloadProvider
    internal let fileSystemRepository: GameFileSystemRepository
    internal let processManager: ProcessManager
    internal let logWriter: LogWriter

    internal var activeSessions: [UUID: [UUID: Task<Void, Never>]] = [:]
    internal var cancelledSessions: Set<UUID> = []

    internal final class StreamLifecycle: @unchecked Sendable {
        internal let lock = NSLock()
        internal var terminated = false

        func markFinished() {
            lock.lock()
            terminated = true
            lock.unlock()
        }

        func markCancelled() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !terminated else { return false }
            terminated = true
            return true
        }
    }

    internal enum DownloadFlowError: Error {
        case network(NetworkDownloadProvider.DownloadFailure)
    }

    public init(
        networkProvider: NetworkDownloadProvider,
        fileSystemRepository: GameFileSystemRepository,
        processManager: ProcessManager,
        logWriter: LogWriter
    ) {
        self.networkProvider = networkProvider
        self.fileSystemRepository = fileSystemRepository
        self.processManager = processManager
        self.logWriter = logWriter
    }

    /// 从 GitHub API 获取版本发布信息
    /// - Parameter tagName: 版本标签名
    /// - Returns: 可下载的 asset 信息
    /// Source: Architecture → ADR 017 — 支持 GitHub Token 和 429 处理
    /// Source: QA Report → F-006 — 使用共享 GitHub API 模型
    internal func fetchReleaseAsset(tagName: String, githubToken: String? = nil) async throws -> ApprovedAsset {
        guard let descriptor = WineRuntimeDescriptor.approved(tag: tagName), descriptor.variant.isSelectable else {
            throw DownloaderError.assetForbidden(L10n.text("未批准的 Wine 版本标签: %@", tagName))
        }
        let source = descriptor.source
        if source.strategy == .pinnedAsset { return descriptor.approvedAsset }
        try validateManagedTag(tagName)
        let operationID = UUID()
        await logWriter.record(.init(
            level: .info,
            module: "WineVersionDownloader",
            eventName: "wine.catalog.request",
            operationID: operationID,
            wineTag: tagName,
            phase: "request",
            result: "inProgress",
            messageCode: "wine.catalog.request_started",
            fields: ["sourceID": source.id]
        ))
        let apiURL = source.releaseAPIURL.appendingPathComponent("tags").appendingPathComponent(source.releaseTag)

        var headers: [String: String]? = nil
        if let token = githubToken {
            headers = ["Authorization": "Bearer \(token)"]
        }

        do {
            let release: GitHubReleaseResponse = try await networkProvider.request(
                GitHubReleaseResponse.self,
                from: apiURL,
                additionalHeaders: headers
            )

            guard let asset = release.assets.first(where: {
                $0.name.hasSuffix(".tar.xz") && BuiltInWineVersions.officialSource.supportsAssetName($0.name)
            }) else {
                throw DownloaderError.assetNotFound("tag: \(tagName)")
            }

            guard let downloadURL = URL(string: asset.browserDownloadURL) else {
                throw DownloaderError.assetNotFound(L10n.text("无效的下载 URL"))
            }

            try validateApprovedAsset(downloadURL, tagName: tagName, assetName: asset.name)

            let approvedAsset = ApprovedAsset(
                sourceID: source.id,
                tagName: tagName,
                url: downloadURL,
                assetName: asset.name,
                fileSize: asset.size
            )
            await logWriter.record(.init(
                level: .info,
                module: "WineVersionDownloader",
                eventName: "wine.catalog.asset",
                operationID: operationID,
                wineTag: tagName,
                phase: "validated",
                result: "completed",
                messageCode: "wine.catalog.asset_approved",
                fields: ["sourceID": source.id, "assetSize": String(asset.size)]
            ))
            return approvedAsset
        } catch let error as NetworkDownloadProvider.NetworkError {
            if case .httpError(let statusCode, let message) = error, statusCode == 403 {
                await logWriter.record(.init(
                    level: .error,
                    module: "WineVersionDownloader",
                    eventName: "wine.catalog.response",
                    operationID: operationID,
                    wineTag: tagName,
                    phase: "response",
                    result: "failed",
                    errorCategory: "apiForbidden",
                    messageCode: "wine.catalog.forbidden",
                    fields: ["sourceID": source.id, "statusCode": "403"]
                ))
                throw DownloaderError.apiForbidden(message)
            }
            if case .httpError(let statusCode, let message) = error, statusCode == 404 {
                await logWriter.record(.init(
                    level: .error,
                    module: "WineVersionDownloader",
                    eventName: "wine.catalog.response",
                    operationID: operationID,
                    wineTag: tagName,
                    phase: "response",
                    result: "failed",
                    errorCategory: "apiNotFound",
                    messageCode: "wine.catalog.not_found",
                    fields: ["sourceID": source.id, "statusCode": "404"]
                ))
                throw DownloaderError.apiNotFound(message)
            }
            if case .httpError(let statusCode, _) = error, statusCode == 429 {
                await logWriter.record(.init(
                    level: .warning,
                    module: "WineVersionDownloader",
                    eventName: "wine.catalog.response",
                    operationID: operationID,
                    wineTag: tagName,
                    phase: "response",
                    result: "failed",
                    errorCategory: "apiRateLimited",
                    messageCode: "wine.catalog.rate_limited",
                    fields: ["sourceID": source.id, "statusCode": "429"]
                ))
                throw DownloaderError.apiRateLimited(L10n.text("GitHub API 速率限制，请稍后重试"))
            }
            if case .httpError(let statusCode, let message) = error, (500...599).contains(statusCode) {
                await logWriter.record(.init(
                    level: .error,
                    module: "WineVersionDownloader",
                    eventName: "wine.catalog.response",
                    operationID: operationID,
                    wineTag: tagName,
                    phase: "response",
                    result: "failed",
                    errorCategory: "apiServerError",
                    messageCode: "wine.catalog.server_error",
                    fields: ["sourceID": source.id, "statusCode": String(statusCode)]
                ))
                throw DownloaderError.apiServerError(statusCode: statusCode, detail: message)
            }
            await logWriter.record(.init(
                level: .error,
                module: "WineVersionDownloader",
                eventName: "wine.catalog.response",
                operationID: operationID,
                wineTag: tagName,
                phase: "response",
                result: "failed",
                errorCategory: "networkUnavailable",
                messageCode: "wine.catalog.request_failed",
                fields: ["sourceID": source.id]
            ))
            throw DownloaderError.apiUnavailable(error.localizedDescription)
        } catch let error as DownloaderError {
            await logWriter.record(.init(
                level: .error,
                module: "WineVersionDownloader",
                eventName: "wine.catalog.response",
                operationID: operationID,
                wineTag: tagName,
                phase: "response",
                result: "failed",
                errorCategory: "catalogInvalid",
                messageCode: "wine.catalog.invalid",
                fields: ["sourceID": source.id]
            ))
            throw error
        } catch {
            await logWriter.record(.init(
                level: .error,
                module: "WineVersionDownloader",
                eventName: "wine.catalog.response",
                operationID: operationID,
                wineTag: tagName,
                phase: "response",
                result: "failed",
                errorCategory: "networkUnavailable",
                messageCode: "wine.catalog.request_failed",
                fields: ["sourceID": source.id]
            ))
            throw DownloaderError.apiUnavailable(error.localizedDescription)
        }
    }

    /// 下载 `.tar.xz` 包到临时路径
    /// - Parameters:
    ///   - downloadURL: 下载 URL
    ///   - destinationDir: 目标存储目录
    ///   - expectedSize: 预期文件大小
    /// - Returns: 下载后的归档文件路径
}
