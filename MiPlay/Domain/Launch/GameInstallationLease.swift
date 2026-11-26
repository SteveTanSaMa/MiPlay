import Foundation
import Darwin

/// A lock on the physical game tree, independent of the downloader's cache
/// lock. Keep the lock file in the per-user temporary directory so even a
/// read-only installation can be played. Never unlink a live lock namespace.
nonisolated final class GameInstallationLease: Sendable {
    enum Access { case play, install }

    let access: Access
    private let rootFD: Int32
    private let lockFD: Int32

    private init(rootFD: Int32, lockFD: Int32, access: Access) {
        self.access = access
        self.rootFD = rootFD
        self.lockFD = lockFD
    }

    deinit { close(lockFD); close(rootFD) }

    func matches(_ root: URL) -> Bool {
        var owned = stat(), current = stat()
        return fstat(rootFD, &owned) == 0 && stat(root.path, &current) == 0
            && owned.st_dev == current.st_dev && owned.st_ino == current.st_ino
    }

    static func acquireIfAvailable(at root: URL, access: Access) throws -> GameInstallationLease? {
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var transferred = false
        defer { if !transferred { close(rootFD) } }
        var node = stat()
        guard fstat(rootFD, &node) == 0 else { throw POSIXError(.EIO) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MiPlay-InstallationLocks", isDirectory: true)
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let directoryFD = open(directory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directoryFD) }
        var ownership = stat()
        guard fstat(directoryFD, &ownership) == 0, ownership.st_uid == geteuid(), ownership.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        let key = "\(node.st_dev)-\(node.st_ino).lock"
        let lockFD = openat(directoryFD, key, O_RDONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lockFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { if !transferred { close(lockFD) } }
        var lockNode = stat()
        guard fstat(lockFD, &lockNode) == 0, lockNode.st_mode & S_IFMT == S_IFREG,
              lockNode.st_uid == geteuid(), lockNode.st_nlink == 1 else { throw POSIXError(.EACCES) }
        guard flock(lockFD, (access == .play ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        transferred = true
        let lease = GameInstallationLease(rootFD: rootFD, lockFD: lockFD, access: access)
        guard lease.matches(root) else { throw POSIXError(.ESTALE) }
        return lease
    }
}
