import Foundation

/// Orders a fresh install's work so missing downloads can start before legacy
/// cache data is verified. The directory snapshot is only a scheduling hint.
nonisolated struct SophonInstallResumePlan {
    let pending: [(SophonFile, SophonCategory)]
    let deferredKeys: Set<String>
    let deferredBytes: Int64

    init(needs: [(SophonFile, SophonCategory)], cache: SophonResumeCache,
         recheckPaths: Set<String> = []) throws {
        try Task.checkCancellation()
        let directory = cache.context.appendingPathComponent("files", isDirectory: true)
        guard let candidates = try? Self.candidates(in: directory), !candidates.isEmpty else {
            try Task.checkCancellation()
            pending = needs
            deferredKeys = []
            deferredBytes = 0
            return
        }

        var pending: [(SophonFile, SophonCategory)] = []
        var deferredKeys = Set<String>()
        var bytes: Int64 = 0
        for entry in needs {
            try Task.checkCancellation()
            let file = entry.0
            let key = SophonResumeCache.hash(file.path)
            if !recheckPaths.contains(file.path), let candidate = candidates[key],
               candidate.hasCompactMarker, !candidate.hasLegacyMarker, candidate.dataSize == file.size {
                deferredKeys.insert(key)
                for chunk in file.chunks {
                    guard let size = Int64(exactly: chunk.compressedSize), size <= Int64.max - bytes else {
                        throw SophonProtocolError.corrupt("资源大小溢出")
                    }
                    bytes += size
                }
            } else {
                pending.append(entry)
            }
        }
        self.pending = pending
        self.deferredKeys = deferredKeys
        deferredBytes = bytes
    }

    private struct Candidate {
        var dataSize: UInt64?
        var hasCompactMarker = false
        var hasLegacyMarker = false
    }

    private static func candidates(in directory: URL) throws -> [String: Candidate] {
        let keys: Set<URLResourceKey> = [.fileResourceTypeKey, .fileSizeKey]
        // On exFAT requesting hidden-file information adds an extra metadata
        // lookup per entry. The actual cache names are already known.
        let entries = try FileManager.default.contentsOfDirectory(at: directory,
                                                                 includingPropertiesForKeys: Array(keys))
        var candidates: [String: Candidate] = [:]
        for entry in entries {
            try Task.checkCancellation()
            let name = entry.lastPathComponent
            let suffix = entry.pathExtension.lowercased()
            let key = String(name.dropLast(suffix.count + 1))
            guard key.utf8.count == 64 else { continue }
            if suffix == "json" {
                // A legacy marker (including a non-regular entry on a
                // case-insensitive volume) must take the regular validation path.
                candidates[key.lowercased(), default: Candidate()].hasLegacyMarker = true
                continue
            }
            guard suffix == "data" || suffix == "resume", name == name.lowercased() else { continue }
            let values = try entry.resourceValues(forKeys: keys)
            guard values.fileResourceType == .regular, let size = values.fileSize, size >= 0 else { continue }
            if suffix == "data" {
                candidates[key, default: Candidate()].dataSize = UInt64(size)
            } else if size == 0 {
                candidates[key, default: Candidate()].hasCompactMarker = true
            }
        }
        return candidates
    }
}
