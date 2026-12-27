import CryptoKit
import Darwin
import Foundation

nonisolated struct SophonRepairResult: Sendable {
    let repairedFiles: [String]
    /// Compressed bytes of the successfully retrieved content chunks, excluding metadata and retries.
    let downloadedBytes: Int64
}

extension SophonInstaller {
    /// Repairs a verified list, never an entire build. MiPlay's leases cover every
    /// write, including when a caller retains the play/install lease for a final scan.
    func repair(game: GameType, region: GameClientRegion = .cn, destination: URL, expectedVersion: String, paths: Set<String>,
                holding installationLease: GameInstallationLease? = nil,
                progress: @escaping @Sendable (SophonProgress) async -> Void = { _ in }) async throws -> SophonRepairResult {
        guard !paths.isEmpty else { return .init(repairedFiles: [], downloadedBytes: 0) }
        guard region != .channel, game.contentCapabilities(for: region).sophonInstall else {
            throw SophonProtocolError.unsupported("此客户端暂不支持 Sophon 修复")
        }
        let root = try canonicalDestination(destination)
        try validateRoot(root)
        guard let lease = try installationLease ?? GameInstallationLease.acquireIfAvailable(at: root, access: .install),
              lease.access == .install, lease.matches(root) else {
            throw SophonProtocolError.unsupported("正在安装游戏文件（此阶段无法取消）")
        }
        defer { withExtendedLifetime(lease) {} }
        let lock = try acquireExclusiveAccess(destination: root)
        defer { lock.release() }
        guard !hasPendingTransaction(destination: root) else { throw SophonProtocolError.corrupt("发现未完成的安装事务，必须先恢复") }
        try Task.checkCancellation()

        let keys = Set(paths.map { $0.lowercased() })
        guard keys.count == paths.count else { throw SophonProtocolError.corrupt("清单包含不安全的文件路径") }
        for path in paths {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.hasPrefix(".") && !$0.contains(":") }),
                  !["config.ini", "pkg_version"].contains(path.lowercased()),
                  !path.lowercased().hasSuffix("_pkg_version") else {
                throw SophonProtocolError.corrupt("清单包含不安全的文件路径")
            }
            _ = try safeURL(root: root, path: path)
        }
        let config = try RepairFileStamp.at(root.appendingPathComponent("config.ini"))
        guard config != nil, try installedVersion(at: root) == expectedVersion else { throw Self.repairVersionError() }
        let executable = SophonGameProfile.executable(for: game, region: region)
        try verifyInstallation(game: game, region: region, root: root, confirmedMainland: false,
                               repairingExecutable: paths.contains(executable))
        let evidence = try repairEvidence(root: root, paths: paths, executable: executable)
        await progress(.init(fractionCompleted: nil, message: "正在获取官方游戏清单", bytesCompleted: 0, bytesTotal: nil))
        let build = try await metadata.fetchBuild(for: game, region: region, audioLanguages: installedAudioLanguages(game: game, region: region, root: root))
        guard build.version == expectedVersion else { throw Self.repairVersionError() }
        let official = try await repairFiles(in: build, keys: keys)
        var plan: [(SophonFile, SophonCategory, RepairFileStamp?)] = []
        var total: Int64 = 0
        // Resolve and authenticate the entire requested subset before any content
        // download or write. Unrelated catalogue entries are never local targets.
        for name in paths.sorted() {
            try Task.checkCancellation()
            guard let entry = evidence.entries[name], let (file, category) = official[name.lowercased()],
                  file.path == name, file.size == UInt64(entry.fileSize), file.md5.lowercased() == entry.md5.lowercased() else {
                throw SophonProtocolError.corrupt(L10n.text("本地与官方清单不匹配，无法修复：%@", name))
            }
            let target = try safeURL(root: root, path: name)
            let before = try RepairFileStamp.at(target)
            if let before, before.size == file.size, try fileMD5(target) == file.md5.lowercased() {
                guard try RepairFileStamp.at(target) == before else { throw Self.changedDuringRepair() }
                continue
            }
            for chunk in file.chunks {
                guard let bytes = Int64(exactly: chunk.compressedSize), bytes <= Int64.max - total else {
                    throw SophonProtocolError.corrupt("资源大小溢出")
                }
                total += bytes
            }
            plan.append((file, category, before))
        }

        var completed: Int64 = 0, repaired: [String] = []
        for (file, category, before) in plan {
            try Task.checkCancellation()
            try lock.validate(at: root)
            let output = try RepairDestination(root: root, relativePath: file.path)
            // The temp file is a sibling of the target. At most one complete file
            // is staged at a time, and cancel/error never truncates the old file.
            for chunk in file.chunks.sorted(by: { $0.offset < $1.offset }) {
                try Task.checkCancellation()
                let bytes = try await Self.downloadChunk(chunk, category: category, transport: chunkTransport)
                try output.handle.write(contentsOf: bytes)
                completed += Int64(chunk.compressedSize)
                await progress(.init(fractionCompleted: total > 0 ? min(0.99, Double(completed) / Double(total)) : nil,
                                     message: "正在修复游戏文件", bytesCompleted: completed, bytesTotal: total))
            }
            try output.verify(size: file.size, md5: file.md5.lowercased())
            try lock.validate(at: root)
            guard try RepairFileStamp.at(root.appendingPathComponent("config.ini")) == config,
                  try evidence.stamps.allSatisfy({ try RepairFileStamp.at(root.appendingPathComponent($0.key)) == $0.value }),
                  !hasPendingTransaction(destination: root) else { throw Self.changedDuringRepair() }
            try Task.checkCancellation()
            try output.publish(replacing: before)
            repaired.append(file.path)
        }
        await progress(.init(fractionCompleted: 1, message: "游戏文件已修复", bytesCompleted: completed, bytesTotal: total))
        return .init(repairedFiles: repaired, downloadedBytes: completed)
    }

    private static func repairVersionError() -> SophonProtocolError {
        .unsupported("修复需要与已安装版本一致的官方清单，请先更新游戏")
    }
    fileprivate nonisolated static func changedDuringRepair() -> SophonProtocolError {
        .corrupt("修复期间文件或安装目录已变化，请重新校验")
    }

    private func repairEvidence(root: URL, paths: Set<String>, executable: String) throws ->
        (entries: [String: VersionChecker.PkgVersionEntry], stamps: [String: RepairFileStamp]) {
        var entries: [String: VersionChecker.PkgVersionEntry] = [:], stamps: [String: RepairFileStamp] = [:]
        let names = try fm.contentsOfDirectory(atPath: root.path)
        for name in ["pkg_version"] + names.filter({ !$0.hasPrefix(".") && $0.hasSuffix("_pkg_version") }).sorted() {
            let url = try safeURL(root: root, path: name)
            guard let stamp = try RepairFileStamp.at(url), stamp.size <= 128 * 1024 * 1024 else {
                throw SophonProtocolError.corrupt("缺少 pkg_version 文件清单，无法校验游戏文件")
            }
            let manifest = try VersionChecker.parsePkgVersion(Data(contentsOf: url))
            guard try RepairFileStamp.at(url) == stamp else { throw Self.changedDuringRepair() }
            if name == "pkg_version" && !manifest.contains(where: { $0.remoteName == executable }) {
                throw SophonProtocolError.corrupt("校验清单与游戏或版本不匹配")
            }
            stamps[name] = stamp
            for entry in manifest where paths.contains(entry.remoteName) {
                if let other = entries[entry.remoteName], other != entry { throw SophonProtocolError.corrupt("pkg_version 条目字段无效") }
                entries[entry.remoteName] = entry
            }
        }
        return (entries, stamps)
    }

    private func repairFiles(in build: SophonBuild, keys: Set<String>) async throws -> [String: (SophonFile, SophonCategory)] {
        let client = metadata
        return try await withThrowingTaskGroup(of: (SophonCategory, [SophonFile]).self) { group in
            var result = [String: (SophonFile, SophonCategory)](), categories = build.categories.makeIterator()
            func enqueue(_ category: SophonCategory) {
                group.addTask {
                    try Task.checkCancellation()
                    return (category, try await client.downloadManifest(category).filter { keys.contains($0.path.lowercased()) })
                }
            }
            for _ in 0..<4 { if let category = categories.next() { enqueue(category) } }
            while let (category, files) = try await group.next() {
                try Task.checkCancellation()
                for file in files {
                    guard file.flags == 0 else { throw SophonProtocolError.corrupt("清单包含无效的文件校验信息") }
                    try validateFile(file)
                    let key = file.path.lowercased()
                    if let existing = result[key], existing.0 != file { throw SophonProtocolError.corrupt("清单包含无效的文件校验信息") }
                    result[key] = (file, category)
                }
                if let category = categories.next() { enqueue(category) }
            }
            return result
        }
    }
}

private nonisolated struct RepairFileStamp: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: UInt64
    let mode: mode_t
    let modified, modifiedNS, changed, changedNS: Int

    init(_ s: stat) throws {
        guard s.st_mode & S_IFMT == S_IFREG, s.st_size >= 0 else { throw SophonInstaller.changedDuringRepair() }
        device = s.st_dev; inode = s.st_ino; size = UInt64(s.st_size); mode = s.st_mode
        modified = s.st_mtimespec.tv_sec; modifiedNS = s.st_mtimespec.tv_nsec
        changed = s.st_ctimespec.tv_sec; changedNS = s.st_ctimespec.tv_nsec
    }

    static func at(_ url: URL) throws -> Self? {
        var s = stat()
        if lstat(url.path, &s) != 0 {
            if errno == ENOENT { return nil }
            throw posixFailure()
        }
        return try .init(s)
    }

    static func at(_ dirFD: Int32, _ name: String) throws -> Self? {
        var s = stat()
        if fstatat(dirFD, name, &s, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw posixFailure()
        }
        return try .init(s)
    }

    static func posixFailure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private nonisolated final class RepairDestination {
    let handle: FileHandle
    private let directory: FileHandle
    private let name: String, temporary: String
    private let parentPath: String

    init(root: URL, relativePath: String) throws {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.last, parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains(":") && !$0.contains("\\") }) else {
            throw SophonProtocolError.corrupt("清单包含不安全的文件路径")
        }
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
        let rootFD = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard rootFD >= 0 else { throw RepairFileStamp.posixFailure() }
        var parent = FileHandle(fileDescriptor: rootFD, closeOnDealloc: true)
        for part in parts.dropLast() {
            var next = openat(parent.fileDescriptor, part, flags)
            if next < 0, errno == ENOENT {
                guard mkdirat(parent.fileDescriptor, part, 0o755) == 0 || errno == EEXIST else { throw RepairFileStamp.posixFailure() }
                next = openat(parent.fileDescriptor, part, flags)
            }
            guard next >= 0 else { throw RepairFileStamp.posixFailure() }
            parent = FileHandle(fileDescriptor: next, closeOnDealloc: true)
        }
        self.directory = parent
        self.parentPath = root.appendingPathComponent(relativePath).deletingLastPathComponent().path
        self.name = name
        temporary = ".miplay-repair-" + UUID().uuidString
        let fd = openat(parent.fileDescriptor, temporary, O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { throw RepairFileStamp.posixFailure() }
        self.handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private var published = false
    deinit { if !published { _ = unlinkat(directory.fileDescriptor, temporary, 0) } }

    func verify(size: UInt64, md5: String) throws {
        try handle.synchronize()
        try handle.seek(toOffset: 0)
        var hash = Insecure.MD5(), count: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let bytes = try autoreleasepool {
                guard let block = try handle.read(upToCount: 1024 * 1024), !block.isEmpty else { return 0 }
                hash.update(data: block)
                return block.count
            }
            guard bytes > 0 else { break }
            count += UInt64(bytes)
        }
        guard count == size, hash.finalize().lowercaseHexString == md5 else {
            throw SophonProtocolError.corrupt(L10n.text("游戏文件校验失败：%@", name))
        }
    }

    func publish(replacing old: RepairFileStamp?) throws {
        let dirFD = directory.fileDescriptor
        let check = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard check >= 0 else { throw SophonInstaller.changedDuringRepair() }
        defer { close(check) }
        var parent = stat(), current = stat(), file = stat()
        guard fstat(dirFD, &parent) == 0, fstat(check, &current) == 0,
              parent.st_dev == current.st_dev, parent.st_ino == current.st_ino,
              try RepairFileStamp.at(dirFD, name) == old,
              fstat(handle.fileDescriptor, &file) == 0, file.st_nlink == 1,
              try RepairFileStamp.at(dirFD, temporary) == RepairFileStamp(file) else {
            throw SophonInstaller.changedDuringRepair()
        }
        guard fchmod(handle.fileDescriptor, (old?.mode ?? 0o644) & 0o777) == 0 else { throw RepairFileStamp.posixFailure() }
        let result = old == nil
            ? renameatx_np(dirFD, temporary, dirFD, name, UInt32(RENAME_EXCL))
            : renameat(dirFD, temporary, dirFD, name)
        guard result == 0 else { throw RepairFileStamp.posixFailure() }
        published = true
        guard fsync(dirFD) == 0 else { throw RepairFileStamp.posixFailure() }
    }
}
