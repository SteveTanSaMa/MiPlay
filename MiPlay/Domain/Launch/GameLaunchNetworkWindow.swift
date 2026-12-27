import Foundation

/// The privileged helper owns the offline interval and restores the services
/// it changed, independently of the launcher process.
nonisolated enum GameLaunchNetworkWindow {
    /// Selected by a game's launch profile, independent of its launch route,
    /// renderer and file-replacement policy. The native helper enforces both
    /// bounded intervals; the earlier restoration deadline always wins.
    struct Policy: Sendable, Equatable {
        let maximumDurationSeconds: Int
        let firstFrameDelaySeconds: Double
        /// When non-empty, the helper blocks only these hostnames in
        /// /etc/hosts instead of disabling every network service.
        let blockedHosts: [String]

        static let standard = Self()
        static let starRail = Self(blockedHosts: [
            "globaldp-prod-cn01.bhsr.com",
            "globaldp-prod-os01.starrails.com",
        ])

        init(maximumDurationSeconds: Int = 30, firstFrameDelaySeconds: Double = 0,
             blockedHosts: [String] = []) {
            self.maximumDurationSeconds = maximumDurationSeconds
            self.firstFrameDelaySeconds = firstFrameDelaySeconds
            self.blockedHosts = blockedHosts
        }

        func validate() throws {
            guard (1...120).contains(maximumDurationSeconds),
                  firstFrameDelaySeconds.isFinite,
                  firstFrameDelaySeconds >= 0, firstFrameDelaySeconds <= 120 else {
                throw ConfigurationError.invalidPolicy
            }
        }
    }

    enum ConfigurationError: LocalizedError {
        case invalidPolicy

        var errorDescription: String? { L10n.text("断网启动参数无效") }
    }

    struct FailureEvidence: Sendable, Equatable {
        let category: String
        let exitCode: Int32?
        let signal: Int32?
        let errorDomain: String?
        let errorCode: Int?

        init(category: String, exitCode: Int32? = nil, signal: Int32? = nil,
             errorDomain: String? = nil, errorCode: Int? = nil) {
            self.category = category
            self.exitCode = exitCode
            self.signal = signal
            self.errorDomain = errorDomain
            self.errorCode = errorCode
        }
    }

    struct PreparationError: LocalizedError, Sendable {
        /// Only structured process facts are retained. Authorization output can
        /// contain local paths or network details and must not reach the UI.
        let evidence: FailureEvidence

        var errorDescription: String? {
            if evidence.category == "offlineUnconfirmed" {
                return L10n.text("无法确认网络已断开，已请求恢复网络")
            }
            return L10n.text("断网启动准备失败，已请求恢复网络")
        }
    }

    struct Window: Sendable {
        let stopPath: URL

        var firstFramePath: URL {
            stopPath.deletingLastPathComponent().appendingPathComponent("first-frame")
        }

        var environment: [String: String] {
            ["MIPLAY_FIRST_FRAME_PATH": firstFramePath.path]
        }

        func requestEnd() {
            try? Data().write(to: stopPath, options: .withoutOverwriting)
        }
    }

    @concurrent static func begin(
        gameName: String,
        policy: Policy = .standard,
        processManager: ProcessManager,
        helperURL: URL? = nil,
        authorize: (@Sendable (URL, URL) async throws -> String)? = nil
    ) async throws -> Window {
        try Task.checkCancellation()
        try policy.validate()
        guard let helper = helperURL ?? Bundle.main.url(forResource: "GameNetworkHelper", withExtension: nil),
              FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw FileIntegrityVerifier.VerificationError.readFailed(
                L10n.text("网络辅助组件缺失，请重新构建 MiPlay")
            )
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiPlay-Network-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let window = Window(stopPath: directory.appendingPathComponent("stop"))
        defer {
            // Start this lifetime after the authorization request, which can
            // remain open while the user enters their password.
            Task.detached {
                try? await Task.sleep(for: .seconds(policy.maximumDurationSeconds + 45))
                try? FileManager.default.removeItem(at: directory)
            }
        }
        // A one-time installed helper is root-owned and covered by a narrow
        // sudoers rule. Prefer it so repeat launches never show an admin prompt.
        if authorize == nil,
           PasswordlessNetworkHelper.status().installed,
           let installed = PasswordlessNetworkHelper.installedHelperURL() {
            let arguments = PasswordlessNetworkHelper.arguments(
                duration: policy.maximumDurationSeconds,
                firstFrameDelay: policy.firstFrameDelaySeconds,
                stopPath: window.stopPath.path,
                firstFramePath: window.firstFramePath.path,
                blockedHosts: policy.blockedHosts
            )
            if let output = try? await processManager.launchAndWait(
                executablePath: "/usr/bin/sudo",
                arguments: ["-n", installed.path] + arguments,
                timeout: 135
            ), output.trimmingCharacters(in: .whitespacesAndNewlines) == "MIPLAY_OFFLINE_READY" {
                return window
            }
            // Do not leave a half-started helper behind before falling back to
            // the one-shot authorization prompt. Clear the stop marker so the
            // fallback helper can still own the window.
            window.requestEnd()
            try? FileManager.default.removeItem(at: window.stopPath)
        }
        do {
            let output = try await withTaskCancellationHandler {
                do {
                    if let authorize { return try await authorize(helper, window.stopPath) }
                    let script = try authorizationScript(gameName: gameName, policy: policy,
                        helperPath: helper.path, stopPath: window.stopPath.path)
                    return try await processManager.launchAndWait(
                        executablePath: "/usr/bin/osascript", arguments: ["-e", script], timeout: 135
                    )
                } catch {
                    try Task.checkCancellation()
                    let cocoaError = error as NSError
                    if error is CancellationError ||
                        (cocoaError.domain == NSCocoaErrorDomain && cocoaError.code == NSUserCancelledError) {
                        throw error
                    }
                    throw PreparationError(evidence: failureEvidence(for: error))
                }
            } onCancel: {
                // Authorization may still be pending. An early stop marker
                // also prevents a later-authorized helper from going offline.
                window.requestEnd()
            }
            try Task.checkCancellation()
            guard output.trimmingCharacters(in: .whitespacesAndNewlines) == "MIPLAY_OFFLINE_READY" else {
                throw PreparationError(evidence: .init(category: "offlineUnconfirmed"))
            }
            return window
        } catch {
            window.requestEnd()
            throw error
        }
    }

    private static func failureEvidence(for error: any Error) -> FailureEvidence {
        if let processError = error as? ProcessManager.ProcessError {
            switch processError {
            case .exitWithError(let code, let signal, _):
                return .init(category: "processExitedAbnormally", exitCode: code, signal: signal)
            case .timeout:
                return .init(category: "processTimedOut")
            case .executableNotFound, .launchFailed:
                return .init(category: "processStartFailed")
            case .permissionDenied:
                return .init(category: "permissionDenied")
            case .processNotRunning:
                return .init(category: "processNotRunning")
            case .terminationUnconfirmed:
                return .init(category: "terminationUnconfirmed")
            case .unsupportedOperation:
                return .init(category: "unsupportedOperation")
            }
        }
        let cocoaError = error as NSError
        return .init(category: "authorizationFailed", errorDomain: cocoaError.domain, errorCode: cocoaError.code)
    }

    static func authorizationScript(gameName: String, policy: Policy = .standard,
                                    helperPath: String, stopPath: String) throws -> String {
        try policy.validate()
        let firstFramePath = Window(stopPath: URL(fileURLWithPath: stopPath)).firstFramePath.path
        let hostArguments = policy.blockedHosts.map { " --block-host " + quote($0) }.joined()
        let command = quote(helperPath) + " --duration " + String(policy.maximumDurationSeconds)
            + " --first-frame-delay " + String(policy.firstFrameDelaySeconds)
            + " --stop-path " + quote(stopPath) + " --first-frame-path " + quote(firstFramePath)
            + hostArguments
        let delay = policy.firstFrameDelaySeconds
        let delayText = delay.rounded() == delay ? String(Int(delay)) : String(delay)
        let prompt: String
        if !policy.blockedHosts.isEmpty {
            prompt = L10n.text("%@ 启动辅助将临时屏蔽崩铁的网络检查域名，首次显示画面后恢复，最长 %d 秒",
                               gameName, policy.maximumDurationSeconds)
        } else if delay == 0 {
            prompt = L10n.text("%@ 启动辅助将暂时断网，首次显示画面后立即恢复，最长 %d 秒",
                               gameName, policy.maximumDurationSeconds)
        } else {
            prompt = L10n.text("%@ 启动辅助将暂时断网，画面显示 %@ 秒后恢复，最长 %d 秒",
                               gameName, delayText, policy.maximumDurationSeconds)
        }
        return "do shell script \(appleScriptString(command)) with administrator privileges with prompt \(appleScriptString(prompt))"
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func appleScriptString(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"" + escaped + "\""
    }
}
