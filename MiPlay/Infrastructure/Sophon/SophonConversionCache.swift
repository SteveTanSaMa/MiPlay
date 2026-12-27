import Foundation

extension SophonInstaller {
    nonisolated static let conversionCacheDirectoryName = ".miplay-sophon-switch-cache"
    private nonisolated static let conversionCacheRegionLimit: UInt64 = 1_280 * 1024 * 1024
    private nonisolated static let conversionCacheFileLimit: UInt64 = 768 * 1024 * 1024

    private struct ConversionCacheOwner: Codable, Equatable {
        let game: GameType
        let destination: String
    }

    func openConversionCache(root: URL, game: GameType) throws -> URL {
        let cache = root.appendingPathComponent(Self.conversionCacheDirectoryName, isDirectory: true)
        let metadata = cache.appendingPathComponent("owner.json")
        let owner = ConversionCacheOwner(game: game, destination: root.path)
        if !fm.fileExists(atPath: cache.path) {
            try fm.createDirectory(at: cache, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do { try JSONEncoder().encode(owner).write(to: metadata, options: .atomic) }
            catch { try? fm.removeItem(at: cache); throw error }
        }
        guard try fm.attributesOfItem(atPath: cache.path)[.type] as? FileAttributeType == .typeDirectory,
              try JSONDecoder().decode(ConversionCacheOwner.self, from: boundedConversionData(metadata, limit: 4_096)) == owner else {
            throw SophonProtocolError.corrupt("转服缓存目录归属不匹配")
        }
        return cache
    }

    private func conversionCacheRevision(_ cache: URL, region: GameClientRegion, version: String, create: Bool) throws -> URL? {
        let revision = try safeURL(root: cache, path: region.rawValue)
        let descriptor = revision.appendingPathComponent("version")
        if !fm.fileExists(atPath: revision.path) {
            guard create else { return nil }
            try fm.createDirectory(at: revision, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do { try Data(version.utf8).write(to: descriptor, options: .atomic) }
            catch { try? fm.removeItem(at: revision); throw error }
            return revision
        }
        guard try fm.attributesOfItem(atPath: revision.path)[.type] as? FileAttributeType == .typeDirectory else { return nil }
        let currentVersion = String(decoding: try boundedConversionData(descriptor, limit: 128), as: UTF8.self)
        if currentVersion == version { return revision }
        guard create else { return nil }
        let entries = try fm.contentsOfDirectory(atPath: revision.path)
        guard entries.allSatisfy({ $0 == "version" || $0 == "sdk.zip" || ($0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) }) }) else {
            return nil
        }
        for name in entries where name != "version" {
            let url = try safeURL(root: revision, path: name)
            guard try conversionFileSize(url) != nil else { return nil }
        }
        for name in entries where name != "version" {
            try fm.removeItem(at: try safeURL(root: revision, path: name))
        }
        try Data(version.utf8).write(to: descriptor, options: .atomic)
        return revision
    }

    func conversionArchiveCacheURL(root: URL, version: String, sdk: SophonChannelSDK) throws -> URL? {
        guard let revision = try conversionCacheRevision(root, region: .channel, version: version, create: true) else { return nil }
        let url = try safeURL(root: revision, path: "sdk.zip")
        let current = try conversionFileSize(url) ?? 0
        let occupied = try conversionCacheSize(revision)
        guard occupied >= current, UInt64(sdk.archiveSize) <= Self.conversionCacheRegionLimit,
              occupied - current <= Self.conversionCacheRegionLimit - UInt64(sdk.archiveSize) else { return nil }
        return url
    }

    private func conversionCacheSize(_ revision: URL) throws -> UInt64 {
        var total: UInt64 = 0
        for name in try fm.contentsOfDirectory(atPath: revision.path) {
            let url = try safeURL(root: revision, path: name)
            guard let count = try conversionFileSize(url), count <= UInt64.max - total else {
                throw SophonProtocolError.corrupt("转服缓存文件大小无效")
            }
            total += count
        }
        return total
    }

    private func isSmallConversionAsset(path: String, size: UInt64) -> Bool {
        guard size > 0, size <= Self.conversionCacheFileLimit else { return false }
        let path = path.lowercased()
        return path.hasSuffix(".dll") || (path.hasSuffix(".exe") && !path.contains("/"))
    }

    private func conversionCacheAssetName(path: String, md5: String) -> String {
        SophonResumeCache.hash(path.lowercased() + "\n" + md5.lowercased())
    }

    func stageCachedConversionAsset(_ cache: URL, region: GameClientRegion, version: String,
                                   path: String, size: UInt64, md5: String, to staged: URL) throws -> Bool {
        guard isSmallConversionAsset(path: path, size: size),
              let revision = try conversionCacheRevision(cache, region: region == .channel ? .cn : region, version: version, create: false) else { return false }
        let asset = try safeURL(root: revision, path: conversionCacheAssetName(path: path, md5: md5))
        guard try incrementalFileMatches(asset, md5: md5.lowercased(), size: size) else { return false }
        try conversionRename(from: asset, to: staged)
        return true
    }

    func retainConversionAsset(_ cache: URL, region: GameClientRegion, version: String,
                               path: String, size: UInt64, md5: String, backup: URL) throws -> Bool {
        guard isSmallConversionAsset(path: path, size: size),
              let revision = try conversionCacheRevision(cache, region: region == .channel ? .cn : region, version: version, create: true),
              try conversionCacheSize(revision) <= Self.conversionCacheRegionLimit - size else { return false }
        let asset = try safeURL(root: revision, path: conversionCacheAssetName(path: path, md5: md5))
        guard try conversionFileSize(asset) == nil else { return false }
        try conversionRename(from: backup, to: asset)
        return true
    }
}
