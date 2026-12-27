import Foundation

/// An admitted runtime identity. Persistence keeps its existing selection ID.
nonisolated public struct WineRuntimeVariant: RawRepresentable, Codable, CaseIterable, Hashable, Sendable {
    public let runtimeTag: String

    fileprivate init(approvedTag: String) {
        runtimeTag = approvedTag
    }

    public init?(rawValue: String) {
        let distributions = WineDistributionCatalog.bundled.distributions
        guard let entry = distributions.first(where: { $0.value.selectionID == rawValue }) else { return nil }
        self.init(approvedTag: entry.key)
    }

    public var rawValue: String { descriptor.distribution.selectionID }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let selection = try container.decode(String.self)
        guard let variant = Self(rawValue: selection) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown Wine runtime selection")
        }
        self = variant
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let stable = Self(approvedTag: WineDistributionCatalog.bundled.defaultTag)
    /// A source-built ARM runtime cannot be downloaded by the regular WineForge installer.
    /// Choose it for a new library only when its local build is present.
    static func preferred(in support: URL) -> Self {
        guard let arm = selectableCases.first(where: { $0.usesCXPreview }), arm.isAvailable() else { return .stable }
        let root = support.appendingPathComponent("WineExperiments/\(arm.runtimeTag)/source/runtime")
        let programs = ["bin/wine", "bin/wineserver", "lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine"]
        let libraries = ["lib/wine/aarch64-windows/libcrossarchitecture.dll",
                         "lib/wine/aarch64-unix/libcrossarchitecture.so",
                         "lib/external/D3DMetal.framework/Versions/A/D3DMetal"]
        for file in programs + libraries {
            let url = root.appendingPathComponent(file)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isReadableFile(atPath: url.path),
                  !programs.contains(file) || FileManager.default.isExecutableFile(atPath: url.path)
            else { return .stable }
        }
        return arm
    }

    // Historical selections are retained for decoding existing environments.
    public static let wine1122ARM64 = Self(rawValue: "wine1122ARM64")!
    public static let wine1122X86_64 = Self(rawValue: "wine1122X86_64")!

    public static var allCases: [Self] {
        [.stable] + WineRuntimeDescriptor.approvedTags.sorted()
            .filter { $0 != stable.runtimeTag }.map(Self.init(approvedTag:))
    }

    public static var selectableCases: [Self] { allCases.filter(\.isSelectable) }
    public var isSelectable: Bool {
        descriptor.distribution.selectable
    }
    /// ARM Wine always keeps a private per-game Wine tree.
    public var isExperimental: Bool { !descriptor.distribution.selectable || usesARM64Graphics }
    public var nativeArchitecture: String? { descriptor.distribution.nativeArchitecture }
    var usesCXPreview: Bool { runtimeTag == "cxpreview-1123-arm64" }
    var usesMetalSharp: Bool { runtimeTag == "metalsharp-16-arm64" }
    public var usesARM64Graphics: Bool { descriptor.distribution.usesARM64Graphics == true }
    public var descriptor: WineRuntimeDescriptor { WineRuntimeDescriptor.approved(tag: runtimeTag)! }

    public func isAvailable(on version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        #if !arch(arm64)
        if usesARM64Graphics { return false }
        #endif
        guard let minimum = descriptor.minimumMacOS else { return true }
        return (version.majorVersion, version.minorVersion, version.patchVersion) >=
            (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
    }
}

/// Package identity from the signed app's distribution catalog.
nonisolated public struct WineRuntimeDescriptor: Sendable, Equatable {
    public let tag: String
    fileprivate let distribution: WineDistributionCatalog.Distribution

    public var variant: WineRuntimeVariant { .init(approvedTag: tag) }
    public var assetName: String { distribution.asset.name }
    public var assetSize: Int64 { distribution.asset.size }
    public var assetSHA256: String { distribution.asset.sha256 }
    public var assetURL: URL { source.assetURL(named: assetName) }
    public var minimumMacOS: OperatingSystemVersion? { distribution.minimumMacOS?.operatingSystemVersion }
    internal var displayName: String { L10n.text(distribution.displayName) }
    internal var source: WineDistributionSource { distribution.source }
    internal var archive: WineDistributionArchive { distribution.archive }
    internal var supportsColdStorage: Bool { distribution.supportsColdStorage }
    internal var officialArchiveCacheName: String? { distribution.officialArchiveCacheName }

    public static var stable: Self { WineRuntimeVariant.stable.descriptor }
    public static var wine1122ARM64: Self { WineRuntimeVariant.wine1122ARM64.descriptor }
    public static var wine1122X86_64: Self { WineRuntimeVariant.wine1122X86_64.descriptor }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.tag == rhs.tag }

    public static var approvedTags: Set<String> { Set(WineDistributionCatalog.bundled.distributions.keys) }

    public static func approved(tag: String) -> Self? {
        WineDistributionCatalog.bundled.distributions[tag].map { Self(tag: tag, distribution: $0) }
    }

    internal func sourceRoot(support: URL) -> URL {
        if variant.isExperimental {
            return experimentRoot(support: support).appendingPathComponent("source/runtime", isDirectory: true)
        }
        return support.appendingPathComponent("WineVersions/\(tag)", isDirectory: true)
    }

    internal func experimentRoot(support: URL) -> URL {
        support.appendingPathComponent("WineExperiments/\(tag)", isDirectory: true)
    }

    internal var approvedAsset: WineVersionDownloader.ApprovedAsset {
        .init(sourceID: source.id, tagName: tag, url: assetURL, assetName: assetName,
              fileSize: assetSize, expectedSHA256: assetSHA256)
    }
}
