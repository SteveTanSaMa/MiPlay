import Darwin
import Foundation

nonisolated struct LaunchFileStamp: Equatable {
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

    static func read(at url: URL) throws -> LaunchFileStamp? {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try LaunchFileStamp(value)
    }
}
