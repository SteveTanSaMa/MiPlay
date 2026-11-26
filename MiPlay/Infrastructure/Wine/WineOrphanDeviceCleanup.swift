import Darwin
import Foundation

/// Wine may leave a device host reparented to launchd even after its server
/// stops. The isolated loader vnode and working directory identify its prefix.
nonisolated enum WineOrphanDeviceCleanup {
    struct DeviceProcess: Equatable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private struct LoaderIdentity: Equatable {
        let device: UInt32
        let inode: UInt64

        init?(_ path: String) {
            var file = stat()
            guard stat(path, &file) == 0, (file.st_mode & S_IFMT) == S_IFREG else { return nil }
            device = UInt32(bitPattern: file.st_dev)
            inode = file.st_ino
        }

        func isMapped(in pid: pid_t) -> Bool {
            var address: UInt64 = 0
            var region = proc_regionwithpathinfo()
            let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
            while proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size {
                let file = region.prp_vip.vip_vi.vi_stat
                if file.vst_dev == device, file.vst_ino == inode { return true }
                let (next, overflow) = region.prp_prinfo.pri_address.addingReportingOverflow(region.prp_prinfo.pri_size)
                guard !overflow, next > address else { return false }
                address = next
            }
            return false
        }
    }

    static func terminate(runtimeURL: URL, prefixURL: URL) async throws {
        guard let runtime = canonicalPath(runtimeURL), let prefix = canonicalPath(prefixURL),
              runtime.hasSuffix("/runtime"), prefix.hasSuffix("/prefix"),
              runtime.dropLast("runtime".count) == prefix.dropLast("prefix".count) else { return }

        guard let loader = LoaderIdentity(runtime + "/lib/wine/x86_64-unix/wine") else { return }
        let orphans = orphanedDevices(loader: loader, prefix: prefix)
        guard !orphans.isEmpty else { return }

        func isSameOrphan(_ process: DeviceProcess) -> Bool {
            deviceProcess(process.pid, loader: loader, prefix: prefix) == process
        }

        for process in orphans where isSameOrphan(process) { _ = kill(process.pid, SIGTERM) }
        try await waitForExit(orphans, while: isSameOrphan)

        let remaining = orphans.filter(isSameOrphan)
        guard !remaining.isEmpty else { return }
        for process in remaining where isSameOrphan(process) { _ = kill(process.pid, SIGKILL) }
        try await waitForExit(remaining, while: isSameOrphan)
        guard !remaining.contains(where: isSameOrphan) else {
            throw WineRuntimeProvider.WineError.recoveryRequired(L10n.text("Wine 设备进程未退出"))
        }
    }

    private static func waitForExit(_ processes: [DeviceProcess], while isRunning: (DeviceProcess) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while processes.contains(where: isRunning), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func orphanedDevices(loader: LoaderIdentity, prefix: String) -> [DeviceProcess] {
        let count = proc_listchildpids(1, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let written = pids.withUnsafeMutableBytes { proc_listchildpids(1, $0.baseAddress, Int32($0.count)) }
        guard written > 0 else { return [] }
        return pids.prefix(Int(written)).compactMap { deviceProcess($0, loader: loader, prefix: prefix) }
    }

    private static func deviceProcess(_ pid: pid_t, loader: LoaderIdentity, prefix: String) -> DeviceProcess? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize,
              info.pbi_ppid == 1, info.pbi_status != UInt32(SZOMB),
              info.pbi_uid == getuid(), info.pbi_ruid == getuid() else { return nil }
        let name = pathString(info.pbi_name).lowercased()
        guard name == "winedevice.exe" || name == "winedevice" else { return nil }

        var executable = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pathSize = executable.withUnsafeMutableBufferPointer {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        // Wine can exec a named hardlink or symlink. Compare the stock file's
        // identity to that path and confirm the same vnode is mapped in memory.
        guard pathSize > 0 else { return nil }
        let path = executable.withUnsafeBytes { String(validating: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        guard let path, LoaderIdentity(path) == loader else { return nil }

        var paths = proc_vnodepathinfo()
        let pathsSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, pathsSize) == pathsSize,
              pathString(paths.pvi_cdir.vip_path).hasPrefix(prefix + "/"),
              loader.isMapped(in: pid) else { return nil }
        var current = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &current, infoSize) == infoSize,
              current.pbi_start_tvsec == info.pbi_start_tvsec, current.pbi_start_tvusec == info.pbi_start_tvusec,
              current.pbi_ppid == 1, current.pbi_status != UInt32(SZOMB) else { return nil }
        return DeviceProcess(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    private static func pathString<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }

    /// libproc reports kernel paths (for example /private/tmp, not /tmp).
    private static func canonicalPath(_ url: URL) -> String? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return String(validatingCString: path)
    }
}
