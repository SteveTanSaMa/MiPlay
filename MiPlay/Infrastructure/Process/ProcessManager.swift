//
//  ProcessManager.swift
//  MiPlay
//

import Foundation
import Darwin

// Source: Architecture Design -> Service Contract -> ProcessManager
// Source: Architecture Design -> ADR 003 -> Actor isolation

/// Owns Process instances and exposes only Sendable process facts to Domain.
public actor ProcessManager {
    public enum ProcessError: Error, LocalizedError, Sendable {
        case executableNotFound(String)
        case launchFailed(String)
        case permissionDenied(String)
        case exitWithError(exitCode: Int32, signal: Int32?, output: String)
        case timeout(String)
        case processNotRunning
        case terminationUnconfirmed(String)
        case unsupportedOperation(String)

        public var errorDescription: String? {
            switch self {
            case .executableNotFound(let path): return L10n.text("可执行文件未找到: %@", String(describing: path))
            case .launchFailed(let detail): return L10n.text("进程启动失败: %@", String(describing: detail))
            case .permissionDenied(let detail): return L10n.text("进程权限不足: %@", String(describing: detail))
            case .exitWithError(let code, let signal, _):
                if let signal { return L10n.text("进程异常退出: 退出码 %@, 信号 %@", String(describing: code), String(describing: signal)) }
                return L10n.text("进程退出: 退出码 %@", String(describing: code))
            case .timeout(let detail): return L10n.text("进程超时: %@", String(describing: detail))
            case .processNotRunning: return L10n.text("进程未运行")
            case .terminationUnconfirmed(let detail): return L10n.text("进程退出未确认: %@", String(describing: detail))
            case .unsupportedOperation(let detail): return L10n.text("不支持的操作: %@", String(describing: detail))
            }
        }
    }

    public enum ProcessStatus: Sendable, Equatable {
        case running(pid: Int32)
        case exited(code: Int32)
        case terminated(signal: Int32)
        case notRunning
    }

    public struct ProcessLaunchSpec: Sendable {
        public let executablePath: String
        public let arguments: [String]
        public let environment: [String: String]?
        public let workingDirectory: String?
        public let captureOutput: Bool

        public init(
            executablePath: String,
            arguments: [String] = [],
            environment: [String: String]? = nil,
            workingDirectory: String? = nil,
            captureOutput: Bool = false
        ) {
            self.executablePath = executablePath
            self.arguments = arguments
            self.environment = environment
            self.workingDirectory = workingDirectory
            self.captureOutput = captureOutput
        }
    }

    public struct TerminationResult: Sendable, Equatable {
        public let statusCode: Int32
        public let terminatedBySignal: Bool
        public let output: String

        public init(statusCode: Int32, terminatedBySignal: Bool, output: String) {
            self.statusCode = statusCode
            self.terminatedBySignal = terminatedBySignal
            self.output = output
        }
    }

    internal struct ProcessExitResult: Sendable {
        let statusCode: Int32
        let terminatedBySignal: Bool
        let output: String
    }

    /// Pipe callbacks are not actor isolated. Only this lock protects byte collection.
    internal final class OutputCollector: @unchecked Sendable {
        internal let lock = NSLock()
        internal var stdout = Data()
        internal var stderr = Data()
        private var finishedReading = false
        // Darwin's FIONREAD = _IOR('f', 127, int). The function-like
        // ioctl macro is not imported into Swift.
        private static let bytesAvailableRequest: UInt = 0x4004667F

        /// Serialize reading and appending so a callback cannot consume bytes
        /// that are still missing from the final result at termination.
        func readAvailable(from handle: FileHandle, stream: Stream) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !finishedReading else { return false }
            return readAvailableLocked(from: handle, stream: stream, limit: 64 * 1024)
        }

        func finishReading(stdout: FileHandle?, stderr: FileHandle?) {
            lock.lock()
            defer { lock.unlock() }
            guard !finishedReading else { return }
            for (handle, stream) in [(stdout, Stream.stdout), (stderr, Stream.stderr)] {
                guard let handle else { continue }
                // Descendants may retain the pipe or keep writing after the
                // owned process exits. Capture the queued bytes, never wait
                // for their EOF or chase their future output.
                var available: Int32 = 0
                if ioctl(handle.fileDescriptor, Self.bytesAvailableRequest, &available) == 0, available > 0 {
                    _ = readAvailableLocked(from: handle, stream: stream, limit: Int(available))
                }
            }
            finishedReading = true
        }

        private func readAvailableLocked(from handle: FileHandle, stream: Stream, limit: Int) -> Bool {
            var remaining = limit
            var buffer = [UInt8](repeating: 0, count: min(limit, 64 * 1024))
            while remaining > 0 {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(handle.fileDescriptor, $0.baseAddress, min($0.count, remaining))
                }
                if count > 0 {
                    if stream == .stdout { stdout.append(contentsOf: buffer.prefix(count)) }
                    else { stderr.append(contentsOf: buffer.prefix(count)) }
                    remaining -= count
                } else if count == 0 {
                    return false
                } else if errno != EINTR {
                    return errno == EAGAIN
                }
            }
            return true
        }

        func value() -> String {
            lock.lock()
            let data = stdout + stderr
            lock.unlock()
            return String(decoding: data, as: UTF8.self)
        }

        enum Stream { case stdout, stderr }
    }

    internal final class RunningProcess: @unchecked Sendable {
        let process: Process
        let stdoutPipe: Pipe?
        let stderrPipe: Pipe?
        let output: OutputCollector

        init(process: Process, stdoutPipe: Pipe?, stderrPipe: Pipe?, output: OutputCollector) {
            self.process = process
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
            self.output = output
        }

        func stopReading() {
            stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            stderrPipe?.fileHandleForReading.readabilityHandler = nil
        }

        /// A surviving Wine device host can inherit both pipes. Completion
        /// follows the owned process, so draining must not require pipe EOF.
        func drainRemainingOutput() {
            stopReading()
            output.finishReading(stdout: stdoutPipe?.fileHandleForReading,
                                 stderr: stderrPipe?.fileHandleForReading)
        }
    }

    internal var activeProcesses: [UUID: RunningProcess] = [:]
    internal var completedProcesses: [UUID: ProcessExitResult] = [:]
    internal var waiters: [UUID: CheckedContinuation<ProcessExitResult, Error>] = [:]
    internal var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    internal var pendingWaitErrors: [UUID: ProcessError] = [:]
    internal var cancellationRequestedProcesses: Set<UUID> = []
    internal var forcedTerminationDeadlines: [UUID: Date] = [:]
    internal var forcedKillSent: Set<UUID> = []
    internal let logWriter: LogWriter?

    public init(logWriter: LogWriter? = nil) {
        self.logWriter = logWriter
    }

    // MARK: - Launch

    /// 子进程的基础环境：继承当前进程环境，但剔除只对开发/调试有意义的
    /// Metal 变量（`MTL_*` / `METAL_*`）。
    ///
    /// Xcode 运行 MiPlay 时会注入 `MTL_DEBUG_LAYER=1`（Metal API Validation）等
    /// 变量。Wine/DXMT 在开启校验的 Metal 下会命中调试层断言并直接终止游戏：
    /// 实测绝区零 `MTLDebugBlitCommandEncoder ... BC7_RGBAUnorm vs
    /// BC7_RGBAUnorm_sRGB` → abort，退出码 72。这些变量属于 MiPlay 自己的
    /// 开发环境，不能透传给游戏或 Wine 进程。
    ///
    /// 过滤只作用于继承来的键；调用方显式传入的覆盖值在过滤之后合并，
    /// 因此我们自己的 `MTL_HUD_*`（性能选项）不受影响。
    /// Process 使用这份完整环境；NSWorkspace 会再次叠加继承环境，必须由
    /// ApplicationLauncher 的允许列表和 GameLauncher 的执行前清理保证边界。
    /// Proxy variables inherited from a developer shell or Xcode. They are
    /// never part of a game launch unless a caller explicitly overrides them.
    public nonisolated static let proxyEnvironmentKeys: [String] = [
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        "SOCKS_PROXY", "SOCKS5_PROXY", "socks_proxy", "socks5_proxy",
    ]

    public nonisolated static func childEnvironment(overrides: [String: String]? = nil) -> [String: String] {
        filteredChildEnvironment(base: ProcessInfo.processInfo.environment, overrides: overrides)
    }

    /// 纯函数形式的环境过滤（可测试）：先剔除基环境里的开发调试 Metal 变量，
    /// 再合并调用方的覆盖值。
    public nonisolated static func filteredChildEnvironment(
        base: [String: String],
        overrides: [String: String]? = nil
    ) -> [String: String] {
        // An inherited LSFG or dyld injection belongs to the parent developer
        // environment. Only an explicit, validated launch plan may inject Wine.
        var environment = GraphicsLaunchEnvironment.removingInherited(from: LSFGLaunchEnvironment.removingInjection(from: base))
        // A previous LaunchServices allowlist must never authorize a new
        // direct launch. Only the current caller may supply this relay.
        environment.removeValue(forKey: ApplicationLauncher.runtimeVariableAllowlistKey)
        // A proxy inherited from the developer shell/Xcode must not leak into
        // the game. Wine's WinINET and the game's libcurl honour these keys,
        // and a stale local proxy (for example 127.0.0.1:7892) otherwise
        // turns a working network into "connection refused" at the login
        // screen. Callers can still opt in through explicit overrides.
        for key in proxyEnvironmentKeys {
            environment.removeValue(forKey: key)
        }
        environment.removeValue(forKey: "MIPLAY_GAME_EXECUTABLE")
        environment.removeValue(forKey: "MIPLAY_WAIT_WINESERVER")
        environment.removeValue(forKey: "MIPLAY_DUALSENSE_DIR")
        environment.removeValue(forKey: "MIPLAY_FIRST_FRAME_PATH")
        for key in environment.keys where key.hasPrefix("MIPLAY_GUI_GAME_") || key.hasPrefix("MIPLAY_MEMORY_") {
            environment.removeValue(forKey: key)
        }
        for key in developmentOnlyMetalVariables(in: environment) {
            environment.removeValue(forKey: key)
        }
        if let overrides {
            for (key, value) in overrides { environment[key] = value }
        }
        return environment
    }

    /// 当前进程环境里只属于开发调试的 Metal 变量键（用于诊断记录）。
    public nonisolated static func developmentOnlyMetalVariables(in environment: [String: String]) -> [String] {
        environment.keys.filter { $0.hasPrefix("MTL_") || $0.hasPrefix("METAL_") }
    }

    public func launch(spec: ProcessLaunchSpec) throws -> UUID {
        guard FileManager.default.isExecutableFile(atPath: spec.executablePath) else {
            guard FileManager.default.fileExists(atPath: spec.executablePath) else {
                recordLaunchEvent(
                    eventName: "process.start",
                    result: "failed",
                    errorCategory: "processStartFailed",
                    messageCode: "process.executable_missing"
                )
                throw ProcessError.executableNotFound(spec.executablePath)
            }
            recordLaunchEvent(
                eventName: "process.start",
                result: "failed",
                errorCategory: "permissionDenied",
                messageCode: "process.executable_not_executable"
            )
            throw ProcessError.permissionDenied(spec.executablePath)
        }

        let process = Process()
        let executableURL = URL(fileURLWithPath: spec.executablePath)
        if Self.isPOSIXShellScript(at: executableURL) {
            // Sandboxed test and wrapper locations may not allow direct
            // execve of a writable script. Keep the interpreter fixed and
            // pass the script as data; native binaries use the normal path.
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [spec.executablePath] + spec.arguments
        } else {
            process.executableURL = executableURL
            process.arguments = spec.arguments
        }

        // Merge requested values into the inherited environment. Assigning only the
        // caller's dictionary would remove PATH and other values Wine needs.
        process.environment = Self.childEnvironment(overrides: spec.environment)
        if let workingDirectory = spec.workingDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        }

        var stdoutPipe: Pipe?
        var stderrPipe: Pipe?
        let collector = OutputCollector()
        if spec.captureOutput {
            let stdout = Pipe()
            let stderr = Pipe()
            stdoutPipe = stdout
            stderrPipe = stderr
            process.standardOutput = stdout
            process.standardError = stderr
            attachReader(to: stdout.fileHandleForReading, collector: collector, stream: .stdout)
            attachReader(to: stderr.fileHandleForReading, collector: collector, stream: .stderr)
        } else {
            stdoutPipe = nil
            stderrPipe = nil
        }

        let processID = UUID()
        let record = RunningProcess(process: process, stdoutPipe: stdoutPipe, stderrPipe: stderrPipe, output: collector)
        activeProcesses[processID] = record
        process.terminationHandler = { [weak self, weak record] process in
            let status = process.terminationStatus
            let signalled = process.terminationReason == .uncaughtSignal
            Task { [weak self, weak record] in
                await self?.finish(
                    processID: processID,
                    statusCode: status,
                    terminatedBySignal: signalled,
                    output: record?.output.value() ?? ""
                )
            }
        }

        do {
            try process.run()
        } catch let error as NSError {
            activeProcesses.removeValue(forKey: processID)?.stopReading()
            if error.domain == NSCocoaErrorDomain || error.domain == NSPOSIXErrorDomain,
               error.code == EACCES || error.code == EPERM {
                recordLaunchEvent(
                    operationID: processID,
                    eventName: "process.start",
                    result: "failed",
                    errorCategory: "permissionDenied",
                    messageCode: "process.start_denied"
                )
                throw ProcessError.permissionDenied(spec.executablePath)
            }
            recordLaunchEvent(
                operationID: processID,
                eventName: "process.start",
                result: "failed",
                errorCategory: "processStartFailed",
                messageCode: "process.start_failed"
            )
            throw ProcessError.launchFailed(error.localizedDescription)
        }
        recordLaunchEvent(
            operationID: processID,
            eventName: "process.created",
            result: "started",
            messageCode: "process.created"
        )
        return processID
    }

    /// Compatibility entry point for existing Domain callers.
    public func launch(
        executablePath: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        workingDirectory: String? = nil,
        captureOutput: Bool = false
    ) throws -> UUID {
        try launch(spec: ProcessLaunchSpec(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            captureOutput: captureOutput
        ))
    }

    private static func isPOSIXShellScript(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 32))
            .map { String(decoding: $0, as: UTF8.self).hasPrefix("#!/bin/sh") } == true
    }

    public func launchAndWait(
        executablePath: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        workingDirectory: String? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> String {
        let processID = try launch(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            captureOutput: true
        )
        let result = try await waitForProcess(processID: processID, timeout: timeout)
        guard result.statusCode == 0, !result.terminatedBySignal else {
            throw ProcessError.exitWithError(
                exitCode: result.statusCode,
                signal: result.terminatedBySignal ? result.statusCode : nil,
                output: result.output
            )
        }
        return result.output
    }

}
