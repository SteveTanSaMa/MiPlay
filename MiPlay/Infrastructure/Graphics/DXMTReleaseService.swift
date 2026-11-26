import Foundation
import CryptoKit

/// Fetches only the upstream release catalog and installs immutable snapshots.
/// Nothing in this service writes into a Wine runtime or a game prefix.
actor DXMTReleaseService {
    typealias RequestLoader = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    typealias DownloadLoader = @Sendable (URLRequest, @escaping @Sendable (DXMTDownloadProgress) -> Void) async throws -> (URL, HTTPURLResponse)

    private let session: URLSession
    private let temporaryDirectory: URL
    private let requestLoader: RequestLoader?
    private let downloadLoader: DownloadLoader?
    private var cachedReleases: [DXMTRelease] = []
    private var fetchedAt: Date?

    init(session: URLSession? = nil, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         requestLoader: RequestLoader? = nil, downloadLoader: DownloadLoader? = nil) {
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 600
            configuration.httpAdditionalHeaders = ["User-Agent": "MiPlay-DXMT/1.0"]
            self.session = URLSession(configuration: configuration)
        }
        self.temporaryDirectory = temporaryDirectory
        self.requestLoader = requestLoader
        self.downloadLoader = downloadLoader
    }

    func fetchReleases() async throws -> [DXMTRelease] {
        try Task.checkCancellation()
        if let fetchedAt, Date().timeIntervalSince(fetchedAt) < 60, !cachedReleases.isEmpty { return cachedReleases }
        let releases: [DXMTRelease]
        do {
            let (data, _) = try await request(DXMTReleaseCatalog.apiURL, accept: "application/vnd.github+json")
            releases = try DXMTReleaseCatalog.parseAPI(data)
        } catch DXMTReleaseFailure.rateLimited {
            do { releases = try await publicReleases() }
            catch is CancellationError { throw CancellationError() }
            catch { throw DXMTReleaseFailure.rateLimited }
        } catch DXMTReleaseFailure.http(let status) where status >= 500 {
            releases = try await publicReleases()
        }
        try Task.checkCancellation()
        guard !releases.isEmpty else { throw DXMTReleaseFailure.emptyCatalog }
        cachedReleases = releases
        fetchedAt = Date()
        return releases
    }

    private func publicReleases() async throws -> [DXMTRelease] {
        let (feed, _) = try await request(DXMTReleaseCatalog.feedURL, accept: "application/atom+xml")
        let tags = try DXMTReleaseCatalog.tagsFromFeed(feed).prefix(10)
        return try await withThrowingTaskGroup(of: (Int, DXMTRelease?).self) { group in
            for (index, tag) in tags.enumerated() {
                group.addTask {
                    do { return (index, try await self.publicRelease(tag: tag)) }
                    catch is CancellationError { throw CancellationError() }
                    catch { return (index, nil) } // An older release may have no compatible binary.
                }
            }
            var found: [(Int, DXMTRelease)] = []
            for try await (index, release) in group {
                if let release { found.append((index, release)) }
            }
            try Task.checkCancellation()
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func publicRelease(tag: String) async throws -> DXMTRelease? {
        try Task.checkCancellation()
        let url = URL(string: "https://github.com/3Shain/dxmt/releases/expanded_assets/" + tag)!
        let (data, _) = try await request(url, accept: "text/html")
        guard let candidate = DXMTReleaseCatalog.assetFromHTML(String(decoding: data, as: UTF8.self), tag: tag) else { return nil }
        try DXMTReleaseCatalog.validate(candidate)
        var size: Int64 = 0
        do {
            let (_, response) = try await request(candidate.assetURL, method: "HEAD", exactResponseURL: false)
            if let length = response.value(forHTTPHeaderField: "Content-Length"), let bytes = Int64(length), bytes > 0 {
                size = bytes
            }
        } catch is CancellationError { throw CancellationError() }
        catch { /* HTTPS plus publisher digest/component validation remain available. */ }
        let result = DXMTRelease(tag: candidate.tag, isPrerelease: candidate.isPrerelease,
            assetName: candidate.assetName, assetURL: candidate.assetURL, assetSize: size, sha256: candidate.sha256)
        try DXMTReleaseCatalog.validate(result)
        return result
    }

    private func request(_ url: URL, method: String = "GET", accept: String = "*/*",
                         exactResponseURL: Bool = true) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("MiPlay-DXMT/1.0", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: HTTPURLResponse
        do {
            if let requestLoader { (data, response) = try await requestLoader(request) }
            else {
                let result = try await session.data(for: request, delegate: DXMTHTTPDelegate())
                guard let http = result.1 as? HTTPURLResponse else { throw DXMTReleaseFailure.invalid(L10n.text("未收到 HTTP 响应")) }
                (data, response) = (result.0, http)
            }
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
        guard let finalURL = response.url, DXMTReleaseCatalog.allowedResponseURL(finalURL),
              !exactResponseURL || finalURL == url else { throw DXMTReleaseFailure.invalid(L10n.text("GitHub 返回了不受信任的重定向")) }
        if response.statusCode == 403 || response.statusCode == 429 { throw DXMTReleaseFailure.rateLimited }
        guard response.statusCode == 200 else { throw DXMTReleaseFailure.http(response.statusCode) }
        guard data.count <= 4 * 1024 * 1024 else { throw DXMTReleaseFailure.invalid(L10n.text("版本列表过大")) }
        return (data, response)
    }

    func downloadAndInstall(_ release: DXMTRelease, store: GraphicsComponentStore,
                            progress: @escaping @Sendable (DXMTDownloadProgress) -> Void) async throws -> GraphicsComponentStore.Component {
        try Task.checkCancellation()
        try DXMTReleaseCatalog.validate(release)
        let fm = FileManager.default
        let work = temporaryDirectory.appendingPathComponent("MiPlay-DXMT-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let archive = work.appendingPathComponent(release.assetName)
        let total = release.assetSize > 0 ? release.assetSize : nil
        progress(.init(phase: .downloading, bytesReceived: 0, totalBytes: total))
        var request = URLRequest(url: release.assetURL)
        request.setValue("MiPlay-DXMT/1.0", forHTTPHeaderField: "User-Agent")
        let delegate = DXMTHTTPDelegate(expectedSize: total, progress: progress)
        let downloaded: URL
        let response: HTTPURLResponse
        do {
            if let downloadLoader { (downloaded, response) = try await downloadLoader(request, progress) }
            else {
                let result = try await session.download(for: request, delegate: delegate)
                guard let http = result.1 as? HTTPURLResponse else {
                    try? fm.removeItem(at: result.0)
                    throw DXMTReleaseFailure.invalid(L10n.text("未收到 HTTP 下载响应"))
                }
                (downloaded, response) = (result.0, http)
            }
        } catch {
            if delegate.limitExceeded { throw DXMTReleaseFailure.integrity(L10n.text("下载体积超过发布包声明的大小")) }
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
        defer { try? fm.removeItem(at: downloaded) }
        try Task.checkCancellation()
        guard response.statusCode == 200 else { throw DXMTReleaseFailure.http(response.statusCode) }
        guard let finalURL = response.url, DXMTReleaseCatalog.allowedResponseURL(finalURL) else {
            throw DXMTReleaseFailure.invalid(L10n.text("下载被重定向到非 GitHub 资源"))
        }
        let size = try downloaded.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0
        let declaredSize = total ?? (response.expectedContentLength > 0 ? response.expectedContentLength : nil)
        guard size > 0, size <= DXMTReleaseCatalog.maximumAssetSize,
              declaredSize == nil || size == declaredSize else { throw DXMTReleaseFailure.integrity(L10n.text("文件大小不符")) }
        try fm.moveItem(at: downloaded, to: archive)
        progress(.init(phase: .verifying, bytesReceived: size, totalBytes: size))
        try verifyDigest(of: archive, expected: release.sha256)
        try Task.checkCancellation()
        progress(.init(phase: .extracting, bytesReceived: size, totalBytes: size))
        let prepared = try await DXMTReleaseArchive.prepare(archive: archive, in: work, tag: release.tag)
        try Task.checkCancellation()
        progress(.init(phase: .installing, bytesReceived: size, totalBytes: size))
        // Store writes current.json only after validating the immutable snapshot.
        // A cancellation or failure before that commit keeps the old selection.
        return try await store.importComponent(from: prepared, backend: .dxmt)
    }

    private func verifyDigest(of file: URL, expected: String?) throws {
        guard let expected else { return }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw DXMTReleaseFailure.integrity(L10n.text("SHA-256 与发布者记录不符")) }
    }
}

/// A task delegate applies the same redirect policy before following a redirect,
/// and emits URLSession's byte progress without a polling/cancellation race.
nonisolated final class DXMTHTTPDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedSize: Int64?
    private let progress: (@Sendable (DXMTDownloadProgress) -> Void)?
    private let lock = NSLock()
    private var exceeded = false

    var limitExceeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exceeded
    }

    init(expectedSize: Int64? = nil, progress: (@Sendable (DXMTDownloadProgress) -> Void)? = nil) {
        self.expectedSize = expectedSize
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.map(DXMTReleaseCatalog.allowedResponseURL) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= DXMTReleaseCatalog.maximumAssetSize,
              expectedSize == nil || totalBytesWritten <= expectedSize! else {
            lock.lock()
            exceeded = true
            lock.unlock()
            downloadTask.cancel()
            return
        }
        let total = expectedSize ?? (totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
        progress?(.init(phase: .downloading, bytesReceived: totalBytesWritten, totalBytes: total))
    }
}
