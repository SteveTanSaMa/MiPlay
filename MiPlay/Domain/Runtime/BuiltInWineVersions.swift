//
//  BuiltInWineVersions.swift
//  MiPlay
//
//  Created by Steve Tan on 2026/7/7.
//

import Foundation

// Source: Architecture Design → Domain Model → RuntimeEnvironment
// Source: Architecture Design -> ADR 037 -> fixed runtime catalog

/// Compatibility accessors for the managed base runtime and its release source.
public struct BuiltInWineVersions {
    nonisolated public static let fixedTag = WineRuntimeDescriptor.stable.tag
    nonisolated public static let fixedAssetName = WineRuntimeDescriptor.stable.assetName
    nonisolated public static let fixedAssetSize = WineRuntimeDescriptor.stable.assetSize
    nonisolated public static let fixedAssetSHA256 = WineRuntimeDescriptor.stable.assetSHA256
    nonisolated public static let fixedAssetURL = WineRuntimeDescriptor.stable.assetURL
    // Source: Architecture Design -> Revision 2026-08-03 -> WineSourceSelection
    public struct SourceDescriptor: Sendable, Equatable {
        public let sourceID: String
        public let apiEndpoint: URL
        /// 仓库页面地址（设置页展示用）。与 `apiEndpoint` 必须指向同一仓库，
        /// 由 `testSourceRepositoryWebURLMatchesAPIEndpoint` 锁定。
        public let repositoryWebURL: URL
        public let allowedAssetHost: String
        public let allowedAssetPathPrefix: String
        public let allowedAssetRedirectHosts: [String]
        public let policyRevision: String
        public let supportedArchitectures: [String]
        nonisolated public var supportedArchitecture: String {
            supportedArchitectures[0]
        }

        nonisolated public init(
            sourceID: String,
            apiEndpoint: URL,
            repositoryWebURL: URL,
            allowedAssetHost: String,
            allowedAssetPathPrefix: String,
            allowedAssetRedirectHosts: [String] = [],
            policyRevision: String,
            supportedArchitecture: String = "osx64",
            additionalSupportedArchitectures: [String] = ["arm64"]
        ) {
            self.sourceID = sourceID
            self.apiEndpoint = apiEndpoint
            self.repositoryWebURL = repositoryWebURL
            self.allowedAssetHost = allowedAssetHost
            self.allowedAssetPathPrefix = allowedAssetPathPrefix
            self.allowedAssetRedirectHosts = allowedAssetRedirectHosts
            self.policyRevision = policyRevision
            var architectures: [String] = []
            for architecture in [supportedArchitecture] + additionalSupportedArchitectures
                where !architecture.isEmpty && !architectures.contains(architecture) {
                architectures.append(architecture)
            }
            self.supportedArchitectures = architectures.isEmpty ? ["osx64"] : architectures
        }

        nonisolated public func supportsAssetName(_ name: String) -> Bool {
            supportedArchitectures.contains { name.contains($0) }
        }
    }

    nonisolated public static let officialSource: SourceDescriptor = {
        let source = WineRuntimeDescriptor.stable.source
        return SourceDescriptor(
            sourceID: source.id,
            apiEndpoint: source.releaseAPIURL.appending(queryItems: [URLQueryItem(name: "per_page", value: "100")]),
            repositoryWebURL: source.repositoryURL,
            allowedAssetHost: "github.com",
            allowedAssetPathPrefix: "/\(source.repository)/releases/download/",
            allowedAssetRedirectHosts: source.redirectHosts,
            policyRevision: "2026-08-03"
        )
    }()

    /// Research has not approved a third-party mirror yet. An empty list is a
    /// deliberate allowlist, not an implicit arbitrary-URL fallback.
    nonisolated public static let approvedMirrorSources: [SourceDescriptor] = []

    nonisolated public static var approvedSources: [SourceDescriptor] {
        [officialSource] + approvedMirrorSources
    }

    nonisolated public static func sourceDescriptor(for sourceID: String) -> SourceDescriptor? {
        approvedSources.first { $0.sourceID == sourceID }
    }

    /// Fixed GitHub release metadata policy.
    public struct WineVersionSource: Sendable {
        public let tagName: String
        public let displayName: String
        public let githubReleaseURL: URL
        public let assetNameFilter: String  // 用于筛选 assets 名称
        public let description: String

        nonisolated public init(
            tagName: String,
            displayName: String,
            githubReleaseURL: URL,
            assetNameFilter: String,
            description: String
        ) {
            self.tagName = tagName
            self.displayName = displayName
            self.githubReleaseURL = githubReleaseURL
            self.assetNameFilter = assetNameFilter
            self.description = description
        }
    }

    /// Returns the one runtime entry supported by this release.
    nonisolated public static func allSources() -> [WineVersionSource] {
        return [
            WineVersionSource(
                tagName: fixedTag,
                displayName: L10n.text("Wine 11.22 x86_64（WineForge）"),
                githubReleaseURL: WineRuntimeDescriptor.stable.source.releaseAPIURL,
                assetNameFilter: "dmg",
                description: L10n.text("MiPlay 托管的签名 Wine 运行时；上游发布标识保留为 %@", String(describing: fixedTag))
            ),
        ]
    }

    /// 获取指定版本的来源
    nonisolated public static func source(for tagName: String) -> WineVersionSource? {
        return allSources().first { $0.tagName == tagName }
    }
}
