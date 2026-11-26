import Foundation

nonisolated struct DXMTRelease: Identifiable, Equatable, Sendable {
    var id: String { tag }
    let tag: String
    let isPrerelease: Bool
    let assetName: String
    let assetURL: URL
    /// Zero means the public-page fallback did not provide an exact byte count.
    let assetSize: Int64
    let sha256: String?

    var displayName: String { isPrerelease ? L10n.text("DXMT %@（预发布）", tag) : "DXMT \(tag)" }
}

nonisolated struct DXMTDownloadProgress: Sendable {
    enum Phase: Equatable, Sendable { case downloading, verifying, extracting, installing }
    let phase: Phase
    let bytesReceived: Int64
    let totalBytes: Int64?
    var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesReceived) / Double(totalBytes), 0), 1)
    }
}

nonisolated enum DXMTReleaseFailure: Error, LocalizedError, Sendable {
    case invalid(String)
    case http(Int)
    case rateLimited
    case emptyCatalog
    case integrity(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return L10n.text("DXMT 组件获取失败：%@", String(describing: message))
        case .http(let status): return L10n.text("GitHub 暂时无法提供 DXMT 资源（HTTP %@），请稍后重试。", String(describing: status))
        case .rateLimited: return L10n.text("GitHub 请求次数已达上限，公开发布页也暂时不可用。请稍后重试，或从官网下载安装包后导入。")
        case .emptyCatalog: return L10n.text("GitHub 暂无可下载的 DXMT 组件版本。")
        case .integrity(let message): return L10n.text("DXMT 下载文件校验失败：%@", String(describing: message))
        }
    }
}

/// Only published binaries from the upstream repository are accepted. Source
/// archives and package links embedded in release notes are never candidates.
nonisolated enum DXMTReleaseCatalog {
    static let releasesURL = URL(string: "https://github.com/3Shain/dxmt/releases")!
    static let apiURL = URL(string: "https://api.github.com/repos/3Shain/dxmt/releases?per_page=100")!
    static let feedURL = URL(string: "https://github.com/3Shain/dxmt/releases.atom")!
    static let maximumAssetSize: Int64 = 256 * 1024 * 1024

    private struct APIRelease: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let size: Int64
            let digest: String?
            let state: String?
        }
    }

    static func parseAPI(_ data: Data) throws -> [DXMTRelease] {
        let releases = try JSONDecoder().decode([APIRelease].self, from: data)
        var seen = Set<String>()
        return releases.compactMap { release in
            guard !release.draft, validTag(release.tag_name), !seen.contains(release.tag_name) else { return nil }
            let assets = release.assets.filter {
                ($0.state == nil || $0.state == "uploaded") && isBinaryName($0.name, tag: release.tag_name)
            }.sorted { $0.name < $1.name }
            for asset in assets {
                let candidate = DXMTRelease(tag: release.tag_name, isPrerelease: release.prerelease,
                    assetName: asset.name, assetURL: asset.browser_download_url,
                    assetSize: asset.size, sha256: digest(asset.digest))
                guard asset.size > 0, (try? validate(candidate)) != nil,
                      asset.digest == nil || candidate.sha256 != nil else { continue }
                seen.insert(candidate.tag)
                return candidate
            }
            return nil
        }
    }

    static func validate(_ release: DXMTRelease) throws {
        guard validTag(release.tag), isBinaryName(release.assetName, tag: release.tag),
              release.assetSize >= 0, release.assetSize <= maximumAssetSize,
              validHTTPS(release.assetURL), release.assetURL.host?.lowercased() == "github.com",
              release.assetURL.path(percentEncoded: true) == "/3Shain/dxmt/releases/download/\(release.tag)/\(release.assetName)",
              release.assetURL.query == nil, release.assetURL.fragment == nil,
              release.sha256 == nil || digest("sha256:" + release.sha256!) == release.sha256 else {
            throw DXMTReleaseFailure.invalid(L10n.text("发布包不在官方 DXMT 来源范围内"))
        }
    }

    static func validTag(_ tag: String) -> Bool {
        tag.count <= 80 && tag.range(of: #"^v?[0-9]+(?:\.[0-9]+)+(?:[-.][A-Za-z0-9]+)*$"#, options: .regularExpression) != nil
    }

    static func isBinaryName(_ name: String, tag: String) -> Bool {
        name == "dxmt-\(tag)-builtin.tar.gz" || name == "dxmt-\(tag)-builtin.tar.xz"
    }

    static func digest(_ value: String?) -> String? {
        guard let value, value.hasPrefix("sha256:") else { return nil }
        let hash = String(value.dropFirst(7)).lowercased()
        guard hash.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return hash
    }

    static func validHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil &&
            (url.port == nil || url.port == 443)
    }

    /// GitHub release downloads redirect to its signed asset CDN. Metadata
    /// requests additionally compare their final URL with the requested URL.
    static func allowedResponseURL(_ url: URL) -> Bool {
        guard validHTTPS(url) else { return false }
        switch url.host?.lowercased() {
        case "github.com": return url.path.hasPrefix("/3Shain/dxmt/releases")
        case "api.github.com": return url.path == "/repos/3Shain/dxmt/releases"
        case "release-assets.githubusercontent.com", "objects.githubusercontent.com", "github-releases.githubusercontent.com": return true
        default: return false
        }
    }

    static func tagsFromFeed(_ data: Data) throws -> [String] {
        let delegate = FeedDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { throw DXMTReleaseFailure.invalid(L10n.text("无法读取 GitHub 发布订阅")) }
        return delegate.tags
    }

    static func assetFromHTML(_ html: String, tag: String, exactSize: Int64 = 0) -> DXMTRelease? {
        guard validTag(tag) else { return nil }
        // Read one asset row at a time: another asset's digest cannot be
        // accidentally attached to the renderer archive.
        let rows = html.components(separatedBy: "</li>")
        for suffix in [".tar.gz", ".tar.xz"] {
            let name = "dxmt-\(tag)-builtin\(suffix)"
            let path = "/3Shain/dxmt/releases/download/\(tag)/\(name)"
            guard let row = rows.first(where: { $0.contains("href=\"\(path)\"") }) else { continue }
            let hashes = row.matches(#"sha256:([a-fA-F0-9]{64})(?![a-fA-F0-9])"#).compactMap { $0.first }
            let distinct = Set(hashes.map { $0.lowercased() })
            guard distinct.count <= 1 else { return nil }
            return DXMTRelease(tag: tag, isPrerelease: tag.contains("-"), assetName: name,
                assetURL: URL(string: "https://github.com" + path)!, assetSize: exactSize, sha256: distinct.first)
        }
        return nil
    }

    private final class FeedDelegate: NSObject, XMLParserDelegate {
        var tags: [String] = []
        private var inEntry = false
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String]) {
            if elementName == "entry" { inEntry = true }
            guard inEntry, elementName == "link", attributes["rel"] == "alternate",
                  let href = attributes["href"], let url = URL(string: href),
                  validHTTPS(url), url.host == "github.com", url.query == nil, url.fragment == nil,
                  url.path == "/3Shain/dxmt/releases/tag/" + url.lastPathComponent,
                  validTag(url.lastPathComponent), !tags.contains(url.lastPathComponent) else { return }
            tags.append(url.lastPathComponent)
        }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if elementName == "entry" { inEntry = false }
        }
    }
}

private extension String {
    nonisolated func matches(_ pattern: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: self, range: NSRange(startIndex..., in: self)).map { match in
            (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: self).map { String(self[$0]) } }
        }
    }
}
