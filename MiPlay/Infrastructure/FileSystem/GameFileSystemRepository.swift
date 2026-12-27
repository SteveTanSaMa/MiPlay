//
//  GameFileSystemRepository.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import CryptoKit
import Darwin
import Foundation
import Security

/// Security-scoped bookmark flags are valid only while the app uses App Sandbox.
/// MiPlay runs unsandboxed so Wine and its game processes can operate normally;
/// detect the signed entitlement instead of assuming Xcode's current setting.
nonisolated public enum BookmarkAccessPolicy {
    nonisolated public static let requiresSecurityScope: Bool = {
        let environmentHasSandboxContainer = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        guard let task = SecTaskCreateFromSelf(nil) else { return environmentHasSandboxContainer }
        let entitlement = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil)
        return (entitlement as? Bool) == true || environmentHasSandboxContainer
    }()

    nonisolated public static func creationOptions(for scope: GameLocation.Scope,
                                                   requiresSecurityScope: Bool = Self.requiresSecurityScope) -> URL.BookmarkCreationOptions {
        guard requiresSecurityScope else { return [] }
        return scope == .readOnly
            ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
            : [.withSecurityScope]
    }

    nonisolated public static func resolutionOptions(requiresSecurityScope: Bool = Self.requiresSecurityScope) -> URL.BookmarkResolutionOptions {
        requiresSecurityScope ? [.withSecurityScope] : []
    }
}

// Source: Architecture Design → Service Contract → GameFileSystemRepository
// Source: Architecture Design → ADR 003 → Actor 隔离

/// Injectable bookmark behavior used by focused tests. Production uses the
/// system implementation below; tests can model stale resolution and revoked
/// access without manufacturing platform bookmark bytes.
public struct BookmarkResolver: @unchecked Sendable {
    public struct Resolution: @unchecked Sendable {
        public let url: URL
        public let isStale: Bool

        nonisolated public init(url: URL, isStale: Bool) {
            self.url = url
            self.isStale = isStale
        }
    }

    public let resolve: @Sendable (Data) throws -> Resolution
    public let refresh: @Sendable (URL, GameLocation.Scope) throws -> Data
    public let startAccessing: @Sendable (URL) -> Bool
    public let stopAccessing: @Sendable (URL) -> Void
    public let requiresSecurityScope: Bool

    nonisolated public init(
        resolve: @escaping @Sendable (Data) throws -> Resolution,
        refresh: @escaping @Sendable (URL, GameLocation.Scope) throws -> Data,
        startAccessing: @escaping @Sendable (URL) -> Bool,
        stopAccessing: @escaping @Sendable (URL) -> Void,
        requiresSecurityScope: Bool = true
    ) {
        self.resolve = resolve
        self.refresh = refresh
        self.startAccessing = startAccessing
        self.stopAccessing = stopAccessing
        self.requiresSecurityScope = requiresSecurityScope
    }

    nonisolated public static var system: BookmarkResolver {
        let requiresSecurityScope = BookmarkAccessPolicy.requiresSecurityScope
        return BookmarkResolver(
            resolve: { bookmarkData in
                var stale = false
                let url = try URL(
                    resolvingBookmarkData: bookmarkData,
                    options: BookmarkAccessPolicy.resolutionOptions(requiresSecurityScope: requiresSecurityScope),
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
                return Resolution(url: url, isStale: stale)
            },
            refresh: { url, scope in
                return try url.bookmarkData(
                    options: BookmarkAccessPolicy.creationOptions(for: scope, requiresSecurityScope: requiresSecurityScope),
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            },
            startAccessing: { $0.startAccessingSecurityScopedResource() },
            stopAccessing: { $0.stopAccessingSecurityScopedResource() },
            requiresSecurityScope: requiresSecurityScope
        )
    }

    nonisolated public func creationOptions(for scope: GameLocation.Scope) -> URL.BookmarkCreationOptions {
        BookmarkAccessPolicy.creationOptions(for: scope, requiresSecurityScope: requiresSecurityScope)
    }
}

/// Holds a security scope for the lifetime of an operation that outlives a
/// single repository callback, such as a launched Wine process.
nonisolated public final class SecurityScopedAccess: @unchecked Sendable {
    public let url: URL
    public let resolvedLocation: GameLocation

    private let lock = NSLock()
    private let stopAccessing: @Sendable (URL) -> Void
    private let didStartAccessing: Bool
    private var isStopped = false

    fileprivate init(
        url: URL,
        resolvedLocation: GameLocation,
        didStartAccessing: Bool,
        stopAccessing: @escaping @Sendable (URL) -> Void
    ) {
        self.url = url
        self.resolvedLocation = resolvedLocation
        self.didStartAccessing = didStartAccessing
        self.stopAccessing = stopAccessing
    }

    nonisolated public func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        lock.unlock()
        if didStartAccessing { stopAccessing(url) }
    }

    deinit { stop() }
}

/// Holds an NSOpenPanel URL's temporary scope when one exists. An unsandboxed
/// build can read the selected path directly, so a missing scope is not a
/// denial in that configuration.
nonisolated public final class SecurityScopedURLAccess: @unchecked Sendable {
    public let url: URL

    private let didStartAccessing: Bool
    private let lock = NSLock()
    private var isStopped = false

    nonisolated public init?(url: URL, requiresSecurityScope: Bool = BookmarkAccessPolicy.requiresSecurityScope) {
        let didStartAccessing = url.startAccessingSecurityScopedResource()
        guard didStartAccessing || !requiresSecurityScope else { return nil }
        self.url = url
        self.didStartAccessing = didStartAccessing
    }

    nonisolated public func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        lock.unlock()
        if didStartAccessing { url.stopAccessingSecurityScopedResource() }
    }

    deinit { stop() }
}

/// 游戏文件系统操作仓储。管理游戏文件路径、文件读写、目录扫描。
public actor GameFileSystemRepository {
    public enum FileError: Error, LocalizedError {
        case fileNotFound(String)
        case directoryNotFound(String)
        case permissionDenied(String)
        case readFailed(String)
        case writeFailed(String)
        case deleteFailed(String)
        case hashCalculationFailed(String)
        case pathNotAccessible(String)
        case bookmarkMissing(String)
        case bookmarkResolutionFailed(String)
        case securityScopeDenied(String)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound(let path):
                return L10n.text("文件未找到: %@", String(describing: path))
            case .directoryNotFound(let path):
                return L10n.text("目录未找到: %@", String(describing: path))
            case .permissionDenied(let path):
                return L10n.text("权限不足: %@", String(describing: path))
            case .readFailed(let detail):
                return L10n.text("文件读取失败: %@", String(describing: detail))
            case .writeFailed(let detail):
                return L10n.text("文件写入失败: %@", String(describing: detail))
            case .deleteFailed(let detail):
                return L10n.text("文件删除失败: %@", String(describing: detail))
            case .hashCalculationFailed(let detail):
                return L10n.text("哈希计算失败: %@", String(describing: detail))
            case .pathNotAccessible(let path):
                return L10n.text("路径不可达: %@", String(describing: path))
            case .bookmarkMissing(let id):
                return L10n.text("未找到游戏授权凭据: %@", String(describing: id))
            case .bookmarkResolutionFailed(let detail):
                return L10n.text("游戏授权凭据解析失败: %@", String(describing: detail))
            case .securityScopeDenied(let path):
                return L10n.text("无法取得安全访问作用域: %@", String(describing: path))
            }
        }
    }

    nonisolated(unsafe) private let fileManager = FileManager.default
    private let configuredAppSupportDirectory: URL?
    private let bookmarkResolver: BookmarkResolver

    public init(
        appSupportDirectory: URL? = nil,
        bookmarkResolver: BookmarkResolver = .system
    ) {
        self.configuredAppSupportDirectory = appSupportDirectory
        self.bookmarkResolver = bookmarkResolver
    }

    // MARK: - Security-scoped bookmarks

    /// Creates the bookmark while the URL returned by NSOpenPanel is still authorized.
    public nonisolated func makeGameLocation(gameID: String, for url: URL, scope: GameLocation.Scope = .readOnly) throws -> GameLocation {
        let options = bookmarkResolver.creationOptions(for: scope)
        do {
            let data = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
            return GameLocation(
                gameID: gameID,
                bookmarkData: data,
                lastKnownPath: url.path,
                scope: scope,
                resolutionState: .resolvable,
                lastResolvedAt: Date()
            )
        } catch {
            throw FileError.bookmarkResolutionFailed(error.localizedDescription)
        }
    }

    /// Runs an operation only while the bookmark's security scope is active.
    /// A stale bookmark is refreshed before the operation returns.
    public nonisolated func withSecurityScopedAccess<T: Sendable>(
        _ location: GameLocation,
        operation: @Sendable (URL, GameLocation) async throws -> T
    ) async throws -> T {
        let access = try acquireSecurityScopedAccess(location)
        defer { access.stop() }
        return try await operation(access.url, access.resolvedLocation)
    }

    /// Acquires a scope for callers whose operation continues after the
    /// repository callback returns. The caller must eventually call `stop()`.
    public nonisolated func acquireSecurityScopedAccess(_ location: GameLocation) throws -> SecurityScopedAccess {
        guard let bookmarkData = location.bookmarkData else {
            throw FileError.bookmarkMissing(location.gameID)
        }

        let resolution: BookmarkResolver.Resolution
        do {
            resolution = try bookmarkResolver.resolve(bookmarkData)
        } catch {
            throw FileError.bookmarkResolutionFailed(error.localizedDescription)
        }
        let resolvedURL = resolution.url

        let didStartAccessing = bookmarkResolver.startAccessing(resolvedURL)
        guard didStartAccessing || !bookmarkResolver.requiresSecurityScope else {
            throw FileError.securityScopeDenied(location.lastKnownPath ?? location.gameID)
        }

        var resolvedLocation = location
        resolvedLocation.lastKnownPath = resolvedURL.path
        resolvedLocation.lastResolvedAt = Date()
        if resolution.isStale {
            do {
                resolvedLocation.bookmarkData = try bookmarkResolver.refresh(resolvedURL, location.scope)
                // The refreshed bookmark is the new durable authorization
                // fact. Keep the stale bit only as an input condition.
                resolvedLocation.resolutionState = .resolvable
            } catch {
                if didStartAccessing { bookmarkResolver.stopAccessing(resolvedURL) }
                throw FileError.bookmarkResolutionFailed(L10n.text("stale bookmark 更新失败: %@", String(describing: error.localizedDescription)))
            }
        } else {
            resolvedLocation.resolutionState = .resolvable
        }

        return SecurityScopedAccess(
            url: resolvedURL,
            resolvedLocation: resolvedLocation,
            didStartAccessing: didStartAccessing,
            stopAccessing: bookmarkResolver.stopAccessing
        )
    }

    /// Accept refreshed grants only when both bookmarks open the same physical directory.
    /// An old update may contain only the mainland confirmation bookmark, or no binding.
    nonisolated static func matchesUpdateDownloadTarget(_ context: [String: String], location: GameLocation,
                                                        using repository: GameFileSystemRepository? = nil) -> Bool {
        guard let current = location.bookmarkData, !current.isEmpty else { return false }
        guard let encoded = context["updateLocationBookmark"] ?? context["confirmedLocationBookmark"] else { return true }
        guard let original = Data(base64Encoded: encoded), !original.isEmpty else { return false }
        if original == current { return true }
        guard let repository else { return false }

        var oldLocation = location
        oldLocation.bookmarkData = original
        guard let oldAccess = try? repository.acquireSecurityScopedAccess(oldLocation) else { return false }
        defer { oldAccess.stop() }
        guard let newAccess = try? repository.acquireSecurityScopedAccess(location) else { return false }
        defer { newAccess.stop() }
        var oldInfo = stat(), newInfo = stat()
        return stat(oldAccess.url.path, &oldInfo) == 0 && stat(newAccess.url.path, &newInfo) == 0
            && oldInfo.st_mode & S_IFMT == S_IFDIR && newInfo.st_mode & S_IFMT == S_IFDIR
            && oldInfo.st_dev == newInfo.st_dev && oldInfo.st_ino == newInfo.st_ino
    }

    // MARK: - Path Validation

    /// 验证路径是否可达
    internal nonisolated func validatePath(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDirectory)
    }

    /// 验证路径是否为目录
    internal nonisolated func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else { return false }
        return isDirectory.boolValue
    }

    // MARK: - Directory Contents

    /// 扫描目录下的文件（不递归）
    internal func listFiles(in directory: String) throws -> [String] {
        guard validatePath(directory) else {
            throw FileError.directoryNotFound(directory)
        }
        return try fileManager.contentsOfDirectory(atPath: directory)
    }

    /// 递归扫描目录下的所有文件
    internal func listFilesRecursively(in directory: String) throws -> [String] {
        guard validatePath(directory) else {
            throw FileError.directoryNotFound(directory)
        }
        guard let enumerator = fileManager.enumerator(atPath: directory) else {
            throw FileError.readFailed(L10n.text("无法枚举目录: %@", String(describing: directory)))
        }
        return enumerator.compactMap { $0 as? String }
    }

    // MARK: - File Operations

    /// 读取文件数据
    internal func readFile(at path: String) throws -> Data {
        guard validatePath(path) else {
            throw FileError.fileNotFound(path)
        }
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw FileError.readFailed(error.localizedDescription)
        }
    }

    /// 写入文件数据
    internal func writeFile(data: Data, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try ensureDirectoryExists(at: url.deletingLastPathComponent())
        do {
            try data.write(to: url, options: [.atomic])
        } catch {
            throw FileError.writeFailed(error.localizedDescription)
        }
    }

    /// 复制文件
    internal func copyFile(from sourcePath: String, to destPath: String) throws {
        guard validatePath(sourcePath) else {
            throw FileError.fileNotFound(sourcePath)
        }
        let destURL = URL(fileURLWithPath: destPath)
        try ensureDirectoryExists(at: destURL.deletingLastPathComponent())
        do {
            try fileManager.copyItem(atPath: sourcePath, toPath: destPath)
        } catch {
            throw FileError.writeFailed(error.localizedDescription)
        }
    }

    /// 移动文件
    internal func moveFile(from sourcePath: String, to destPath: String) throws {
        guard validatePath(sourcePath) else {
            throw FileError.fileNotFound(sourcePath)
        }
        let destURL = URL(fileURLWithPath: destPath)
        try ensureDirectoryExists(at: destURL.deletingLastPathComponent())
        do {
            try fileManager.moveItem(atPath: sourcePath, toPath: destPath)
        } catch {
            throw FileError.writeFailed(error.localizedDescription)
        }
    }

    /// 删除文件
    internal func deleteFile(at path: String) throws {
        guard validatePath(path) else { return }
        do {
            try fileManager.removeItem(atPath: path)
        } catch {
            throw FileError.deleteFailed(error.localizedDescription)
        }
    }

    /// 获取文件属性
    internal func fileAttributes(at path: String) throws -> [FileAttributeKey: Any] {
        guard validatePath(path) else {
            throw FileError.fileNotFound(path)
        }
        return try fileManager.attributesOfItem(atPath: path)
    }

    /// 获取文件大小（字节）
    internal func fileSize(at path: String) throws -> UInt64 {
        let attrs = try fileAttributes(at: path)
        return (attrs[.size] as? UInt64) ?? 0
    }

    // MARK: - File Integrity

    /// 计算文件 SHA-256 哈希值
    @concurrent internal func calculateSHA256(of filePath: String) async throws -> String {
        guard validatePath(filePath) else {
            throw FileError.fileNotFound(filePath)
        }
        let reader = try StreamingFileHasher<SHA256>(path: filePath, followSymlinks: true)
        defer { reader.close() }
        return try reader.hash().digest
    }

    /// 计算数据的 SHA-256 哈希值
    public func calculateSHA256(of data: Data) -> String {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Calculates the MD5 evidence recorded by `pkg_version`.
    /// This is an evidence comparison helper, not the application's integrity
    /// result; the versioned manifest remains the authoritative verifier.
    internal func calculateMD5(of filePath: String) throws -> String {
        guard validatePath(filePath) else {
            throw FileError.fileNotFound(filePath)
        }
        let reader = try StreamingFileHasher<Insecure.MD5>(path: filePath, followSymlinks: true)
        defer { reader.close() }
        return try reader.hash().digest
    }

    /// Stream large game files so verification does not hold a whole file in memory.
    @concurrent internal func calculateMD5Streaming(
        of filePath: String,
        progress: @Sendable (Int) async throws -> Void
    ) async throws -> String {
        guard validatePath(filePath) else { throw FileError.fileNotFound(filePath) }
        let reader = try StreamingFileHasher<Insecure.MD5>(path: filePath, followSymlinks: true)
        defer { reader.close() }
        while true {
            try Task.checkCancellation()
            let count = try reader.readNext()
            guard count > 0 else { break }
            try await progress(count)
        }
        return reader.digest()
    }

    internal func calculateMD5(of data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - MiPlay Storage

    /// 获取 MiPlay 应用支持目录
    public func appSupportDirectory() -> URL {
        if let configuredAppSupportDirectory {
            return configuredAppSupportDirectory
        }
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("MiPlay", isDirectory: true)
    }

    /// 获取游戏库持久化文件路径
    public func gameLibraryURL() -> URL {
        return appSupportDirectory().appendingPathComponent("GameLibrary.json")
    }

    /// 获取配置持久化文件路径
    public func settingsURL() -> URL {
        return appSupportDirectory().appendingPathComponent("Settings.json")
    }

    /// 获取日志目录
    public func logDirectory() -> URL {
        let logs = appSupportDirectory().appendingPathComponent("Logs", isDirectory: true)
        return logs
    }

    /// 获取游戏前缀目录（Wine）
    public func winePrefixDirectory() -> URL {
        let prefixes = appSupportDirectory().appendingPathComponent("WinePrefixes", isDirectory: true)
        return prefixes
    }

    /// 获取游戏安装引导缓存目录
    public func installerCacheDirectory() -> URL {
        let cache = appSupportDirectory().appendingPathComponent("InstallerCache", isDirectory: true)
        return cache
    }

    // MARK: - Private

    private func ensureDirectoryExists(at url: URL) throws {
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

// MARK: - CommonCrypto import
import CommonCrypto
