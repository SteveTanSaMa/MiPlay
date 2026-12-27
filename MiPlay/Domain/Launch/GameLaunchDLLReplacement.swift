import CryptoKit
import Darwin
import Foundation

/// A local, version-bound launch replacement. The caller holds the installation
/// write lease throughout restoration, official verification and replacement.
nonisolated struct GameLaunchDLLReplacement: Sendable {
    struct Prepared: Sendable {
        let policy: GameLaunchDLLReplacement
        let location: GameLocation
    }

    let replacementURL: URL
    let backupURL: URL
    let officialSHA256: String
    let officialSize: UInt64
    let replacementSHA256: String
    let replacementSize: UInt64
    let restoration: GameDLLReplacementStore.Restoration?

    init(replacementURL: URL, backupURL: URL, officialSHA256: String, officialSize: UInt64,
         replacementSHA256: String, replacementSize: UInt64,
         restoration: GameDLLReplacementStore.Restoration? = nil) {
        self.replacementURL = replacementURL
        self.backupURL = backupURL
        self.officialSHA256 = officialSHA256
        self.officialSize = officialSize
        self.replacementSHA256 = replacementSHA256
        self.replacementSize = replacementSize
        self.restoration = restoration
    }

    @concurrent func prepareForVerification(root: URL) async throws -> Bool {
        try Task.checkCancellation()
        _ = try Self.requireVerified(replacementURL, size: replacementSize, sha256: replacementSHA256)
        let target = root.appendingPathComponent("mhypbase.dll")
        guard try Self.verified(target, size: replacementSize, sha256: replacementSHA256) != nil else {
            // An unknown or absent installed file must go through the normal
            // verifier and its repair flow, without being silently overwritten.
            return false
        }
        return try await restoreOfficial(root: root)
    }

    /// Exit cleanup needs only the saved official file. Deleting the local
    /// replacement source must not prevent the installation from being restored.
    @concurrent func restoreOfficial(root: URL) async throws -> Bool {
        try Task.checkCancellation()
        try restoration?.requireRoot(root)
        let target = root.appendingPathComponent("mhypbase.dll")
        if try Self.verified(target, size: officialSize, sha256: officialSHA256) != nil {
            try restoration?.clear()
            return false
        }
        let current = try Self.requireVerified(target, size: replacementSize, sha256: replacementSHA256)
        let original = try Self.requireVerified(backupURL, size: officialSize, sha256: officialSHA256)
        try Self.copyAtomically(from: backupURL, sourceStamp: original, to: target, replacing: current,
                                size: officialSize, sha256: officialSHA256)
        try restoration?.clear()
        return true
    }

    @concurrent func applyAfterVerification(root: URL) async throws {
        try Task.checkCancellation()
        try restoration?.requireCurrentManifest(root)
        let target = root.appendingPathComponent("mhypbase.dll")
        let original = try Self.requireVerified(target, size: officialSize, sha256: officialSHA256)
        let replacement = try Self.requireVerified(replacementURL, size: replacementSize, sha256: replacementSHA256)
        if try Self.stamp(at: backupURL) != nil {
            _ = try Self.requireVerified(backupURL, size: officialSize, sha256: officialSHA256)
        } else {
            try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.copyAtomically(from: target, sourceStamp: original, to: backupURL, replacing: nil,
                                    size: officialSize, sha256: officialSHA256)
        }
        // Commit recovery evidence before changing the installed file. Selection
        // can subsequently be removed without losing the original or its identity.
        try restoration?.persist()
        try Self.copyAtomically(from: replacementURL, sourceStamp: replacement, to: target, replacing: original,
                                size: replacementSize, sha256: replacementSHA256)
    }

    struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: UInt64
        let mode: mode_t
        let modified, modifiedNS, changed, changedNS: Int

        init(_ value: stat) throws {
            guard value.st_mode & S_IFMT == S_IFREG, value.st_size >= 0 else { throw POSIXError(.EINVAL) }
            device = value.st_dev
            inode = value.st_ino
            size = UInt64(value.st_size)
            mode = value.st_mode
            modified = value.st_mtimespec.tv_sec
            modifiedNS = value.st_mtimespec.tv_nsec
            changed = value.st_ctimespec.tv_sec
            changedNS = value.st_ctimespec.tv_nsec
        }
    }

    static func stamp(at url: URL) throws -> Stamp? {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            if errno == ENOENT { return nil }
            throw posixFailure()
        }
        return try Stamp(value)
    }

    static func verified(_ url: URL, size: UInt64, sha256: String) throws -> Stamp? {
        try Task.checkCancellation()
        guard let before = try stamp(at: url), before.size == size else { return nil }
        let reader = try StreamingFileHasher<SHA256>(path: url.path)
        defer { reader.close() }
        let result = try reader.hash(length: size + 1)
        guard result.bytes == size, result.digest == sha256, try stamp(at: url) == before else { return nil }
        return before
    }

    static func requireVerified(_ url: URL, size: UInt64, sha256: String) throws -> Stamp {
        guard let value = try verified(url, size: size, sha256: sha256) else { throw verificationFailure(url) }
        return value
    }

    static func copyAtomically(from source: URL, sourceStamp: Stamp, to destination: URL,
                                       replacing expected: Stamp?, size: UInt64, sha256: String) throws {
        try Task.checkCancellation()
        let directory = destination.deletingLastPathComponent()
        guard let canonical = realpath(directory.path, nil) else { throw posixFailure() }
        let parentPath = String(cString: canonical)
        free(canonical)
        let directoryFD = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directoryFD >= 0 else { throw posixFailure() }
        defer { close(directoryFD) }
        let temporary = ".miplay-launch-dll-" + UUID().uuidString
        let temporaryPath = parentPath + "/" + temporary
        let outputFD = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard outputFD >= 0 else { throw posixFailure() }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close(); _ = unlinkat(directoryFD, temporary, 0) }
        let sourceFD = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard sourceFD >= 0 else { throw posixFailure() }
        let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
        defer { try? input.close() }
        var sourceInfo = stat()
        guard fstat(sourceFD, &sourceInfo) == 0, try Stamp(sourceInfo) == sourceStamp else {
            throw verificationFailure(source)
        }
        var copied: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let count = try autoreleasepool {
                guard let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty else { return 0 }
                guard UInt64(bytes.count) <= size - copied else { throw verificationFailure(source) }
                try output.write(contentsOf: bytes)
                return bytes.count
            }
            guard count > 0 else { break }
            copied += UInt64(count)
        }
        try output.synchronize()
        guard copied == size, fstat(sourceFD, &sourceInfo) == 0, try Stamp(sourceInfo) == sourceStamp,
              try stamp(at: source) == sourceStamp else { throw verificationFailure(source) }
        _ = try requireVerified(URL(fileURLWithPath: temporaryPath), size: size, sha256: sha256)
        try Task.checkCancellation()
        var ownedParent = stat(), currentParent = stat(), destinationInfo = stat()
        guard fstat(directoryFD, &ownedParent) == 0, stat(directory.path, &currentParent) == 0,
              ownedParent.st_dev == currentParent.st_dev, ownedParent.st_ino == currentParent.st_ino else {
            throw verificationFailure(destination)
        }
        let current: Stamp?
        if fstatat(directoryFD, destination.lastPathComponent, &destinationInfo, AT_SYMLINK_NOFOLLOW) == 0 {
            current = try Stamp(destinationInfo)
        } else if errno == ENOENT { current = nil }
        else { throw posixFailure() }
        guard current == expected else { throw verificationFailure(destination) }
        guard fchmod(outputFD, (expected?.mode ?? sourceStamp.mode) & 0o777) == 0 else { throw posixFailure() }
        let renamed = expected == nil
            ? renameatx_np(directoryFD, temporary, directoryFD, destination.lastPathComponent, UInt32(RENAME_EXCL))
            : renameat(directoryFD, temporary, directoryFD, destination.lastPathComponent)
        guard renamed == 0 else { throw posixFailure() }
        guard fsync(directoryFD) == 0 else { throw posixFailure() }
    }

    private static func verificationFailure(_ url: URL) -> FileIntegrityVerifier.VerificationError {
        .readFailed(L10n.text("游戏文件校验失败：%@", url.path))
    }

    private static func posixFailure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
