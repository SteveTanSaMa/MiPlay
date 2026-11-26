import Foundation

nonisolated struct WineDistributionArchive: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case tarXZ
        case diskImage
    }

    let kind: Kind
    let appPath: String?
    let enginePath: String
    let teamID: String?

    var signingRequirement: String? {
        teamID.map { "anchor apple generic and certificate leaf[subject.OU] = \"\($0)\"" }
    }
}

nonisolated struct WineDistributionSource: Decodable, Sendable {
    enum Strategy: String, Decodable, Sendable {
        case githubReleaseMetadata
        case pinnedAsset
    }

    let id: String
    let repository: String
    let releaseTag: String
    let strategy: Strategy
    let redirectHosts: [String]

    var repositoryURL: URL { URL(string: "https://github.com/\(repository)")! }
    var releaseAPIURL: URL { URL(string: "https://api.github.com/repos/\(repository)/releases")! }

    func assetURL(named name: String) -> URL {
        repositoryURL.appendingPathComponent("releases/download")
            .appendingPathComponent(releaseTag)
            .appendingPathComponent(name)
    }
}

nonisolated struct WineDistributionCatalog: Decodable, Sendable {
    struct Distribution: Decodable, Sendable {
        struct Version: Decodable, Sendable {
            let major: Int
            let minor: Int
            let patch: Int

            var operatingSystemVersion: OperatingSystemVersion {
                .init(majorVersion: major, minorVersion: minor, patchVersion: patch)
            }
        }

        struct Asset: Decodable, Sendable {
            let name: String
            let size: Int64
            let sha256: String
        }

        struct Differential: Decodable, Sendable {
            let baselineTag: String
            let name: String
            let size: Int64
            let sha256: String
        }

        let family: String
        let selectionID: String
        let displayName: String
        let selectable: Bool
        let minimumMacOS: Version?
        let nativeArchitecture: String?
        let usesARM64Graphics: Bool?
        let source: WineDistributionSource
        let asset: Asset
        let archive: WineDistributionArchive
        let supportsColdStorage: Bool
        let officialArchiveCacheName: String?
        let differential: Differential?
    }

    struct CDC: Decodable, Sendable {
        let legacyTargetTag: String
        let wineForgeBaselineTag: String
    }

    let schemaVersion: Int
    let defaultTag: String
    let defaultTagsByFamily: [String: String]
    let distributions: [String: Distribution]
    let cdc: CDC?

    static let bundled: Self = {
        guard let url = Bundle.main.url(forResource: "wine-distributions", withExtension: "json", subdirectory: "RuntimeAssets"),
              let data = try? Data(contentsOf: url),
              let catalog = try? decode(data) else {
            preconditionFailure("Invalid bundled Wine distribution catalog")
        }
        return catalog
    }()

    static func decode(_ data: Data) throws -> Self {
        let catalog = try JSONDecoder().decode(Self.self, from: data)
        guard catalog.schemaVersion == 1,
              let defaultDistribution = catalog.distributions[catalog.defaultTag],
              defaultDistribution.selectable,
              defaultDistribution.source.strategy == .githubReleaseMetadata,
              catalog.defaultTagsByFamily.allSatisfy({ catalog.distributions[$0.value]?.family == $0.key }),
              Set(catalog.distributions.values.map(\.selectionID)).count == catalog.distributions.count,
              catalog.distributions.allSatisfy({ validComponent($0.key) && validDistribution($0.value) }),
              catalog.hasValidDifferentials else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return catalog
    }

    func isDifferentialBaseline(tag: String) -> Bool {
        distributions.values.contains { $0.differential?.baselineTag == tag }
    }

    private var hasValidDifferentials: Bool {
        if let cdc {
            guard distributions[cdc.legacyTargetTag]?.differential != nil,
                  distributions[cdc.wineForgeBaselineTag]?.family == "wineforge" else { return false }
        }
        for (tag, distribution) in distributions {
            guard let differential = distribution.differential else { continue }
            guard distributions[differential.baselineTag] != nil,
                  Self.validComponent(differential.name), differential.name.hasSuffix(".cdc.zst"),
                  differential.name != distribution.officialArchiveCacheName,
                  differential.size > 0, differential.sha256.count == 64,
                  differential.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
            // A baseline may itself be a registered target, but hard references
            // must be acyclic so every runtime can be provisioned independently.
            var visited = Set([tag])
            var next = differential.baselineTag
            while let baseline = distributions[next] {
                guard visited.insert(next).inserted else { return false }
                guard let parent = baseline.differential else { break }
                next = parent.baselineTag
            }
        }
        return true
    }

    private static func validDistribution(_ item: Distribution) -> Bool {
        let source = item.source
        let asset = item.asset
        let archive = item.archive
        guard validComponent(item.selectionID), validComponent(item.family), !item.displayName.isEmpty,
              source.repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init).count == 2,
              validRelativePath(source.repository), validComponent(source.releaseTag), validComponent(source.id),
              source.redirectHosts.allSatisfy({ validComponent($0) && $0.contains(".") }),
              validComponent(asset.name), asset.size > 0,
              asset.sha256.count == 64, asset.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              validRelativePath(archive.enginePath),
              item.officialArchiveCacheName.map(validComponent) ?? true,
              item.minimumMacOS.map({ $0.major > 0 && $0.minor >= 0 && $0.patch >= 0 }) ?? true else { return false }
        switch archive.kind {
        case .tarXZ:
            return asset.name.hasSuffix(".tar.xz") && archive.appPath == nil && archive.teamID == nil
                && !archive.enginePath.contains("/")
        case .diskImage:
            return asset.name.hasSuffix(".dmg")
                && archive.appPath.map({ validRelativePath($0) && $0.hasSuffix(".app") }) == true
                && archive.teamID.map({ id in
                    id.count == 10 && id.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
                }) == true
        }
    }

    private static func validRelativePath(_ value: String) -> Bool {
        value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { validComponent(String($0)) }
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }
    }
}
