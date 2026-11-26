import Foundation
import Darwin

/// Cold archives for pinned builds. The baseline, destination and
/// archive digest are selected by MiPlay, never by an archive or sidecar.
nonisolated enum WineRuntimeArchive {
    struct Patch: Sendable {
        let target: WineRuntimeDescriptor
        let baseline: WineRuntimeDescriptor
        let name: String
        let size: Int64
        let sha256: String

        func candidates(support: URL) -> [URL] {
            let local = target.experimentRoot(support: support).appendingPathComponent(name)
            let bundled = Bundle.main.resourceURL?.appendingPathComponent("RuntimeAssets/wine-cdc/\(name)")
            return [local] + [bundled].compactMap { $0 }
        }

        func baselineURL(support: URL) throws -> URL? {
            let root = baseline.sourceRoot(support: support)
            guard FileManager.default.fileExists(atPath: root.path) else { return nil }
            try WineGameEnvironmentStorage.requireUnaliased(root, beneath: support)
            let binary = root.appendingPathComponent("bin/wine")
            try WineGameEnvironmentStorage.requireContained(binary.resolvingSymlinksInPath(), beneath: root)
            return FileManager.default.isExecutableFile(atPath: binary.path) ? root : nil
        }
    }

    static func patch(for target: WineRuntimeDescriptor) -> Patch? {
        guard let pin = WineDistributionCatalog.bundled.distributions[target.tag]?.differential,
              let baseline = WineRuntimeDescriptor.approved(tag: pin.baselineTag) else { return nil }
        return Patch(target: target, baseline: baseline, name: pin.name, size: pin.size, sha256: pin.sha256)
    }

    /// Retain a registered baseline even before its dependent archive has
    /// arrived. This keeps concurrent installs and offline restores independent
    /// of whether the target also happens to have a cached full image.
    static func isBaseline(_ runtime: WineRuntimeDescriptor) -> Bool {
        WineDistributionCatalog.bundled.isDifferentialBaseline(tag: runtime.tag)
    }

    static func official(for target: WineRuntimeDescriptor, support: URL) -> URL? {
        target.officialArchiveCacheName.map {
            target.experimentRoot(support: support).appendingPathComponent($0)
        }
    }

    static func hasArchive(for target: WineRuntimeDescriptor, support: URL) -> Bool {
        let candidates = patch(for: target)?.candidates(support: support) ?? []
        return (candidates + [official(for: target, support: support)].compactMap { $0 }).contains {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    static func canRestore(for target: WineRuntimeDescriptor, support: URL) throws -> Bool {
        try Task.checkCancellation()
        if let archive = official(for: target, support: support),
           (try? verify(archive, size: target.assetSize, digest: target.assetSHA256)) != nil {
            return true
        }
        guard let patch = patch(for: target), let baseline = try? patch.baselineURL(support: support) else { return false }
        let temporaryDirectory = target.experimentRoot(support: support)
        try WineGameEnvironmentStorage.requireUnaliased(temporaryDirectory, beneath: support)
        for archive in patch.candidates(support: support) {
            try Task.checkCancellation()
            do {
                try WineCDCPatch.verifyBaseline(archive: archive, expectedSize: patch.size, expectedSHA256: patch.sha256,
                                               base: baseline, temporaryDirectory: temporaryDirectory)
                return true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return false
    }

    private static func verify(_ file: URL, size: Int64, digest: String) throws {
        let facts = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard facts.isRegularFile == true, facts.isSymbolicLink != true, Int64(facts.fileSize ?? -1) == size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try WineVersionDownloader.verifyArchiveSHA256(at: file, expected: digest)
    }
}
