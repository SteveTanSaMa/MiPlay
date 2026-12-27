import CryptoKit
import Foundation
import Darwin

/// One-time installation of the root-owned network helper. The helper itself
/// still enforces the offline window; only the authorization prompt is removed.
nonisolated enum PasswordlessNetworkHelper {
    static let helperPath = "/Library/PrivilegedHelperTools/dev.miplay.GameNetworkHelper"
    static let sudoersPath = "/etc/sudoers.d/dev.miplay.network"

    struct Status: Equatable, Sendable {
        let installed: Bool
        let helperValid: Bool
        let rulePresent: Bool

        static let notInstalled = Status(installed: false, helperValid: false, rulePresent: false)
    }

    enum InstallError: Error, LocalizedError {
        case bundledHelperMissing
        case authorizationFailed
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .bundledHelperMissing: return L10n.text("App 内缺少网络辅助组件，请重新构建 MiPlay")
            case .authorizationFailed: return L10n.text("免密辅助安装未完成")
            case .verificationFailed: return L10n.text("免密辅助安装后校验失败")
            }
        }
    }

    static func bundledHelperURL() -> URL? {
        Bundle.main.url(forResource: "GameNetworkHelper", withExtension: nil)
    }

    static func installedHelperURL() -> URL? {
        let url = URL(fileURLWithPath: helperPath)
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func status() -> Status {
        let helperValid = installedHelperIsValid()
        let rulePresent = FileManager.default.fileExists(atPath: sudoersPath)
        return Status(installed: helperValid && rulePresent, helperValid: helperValid, rulePresent: rulePresent)
    }

    static func arguments(duration: Int, firstFrameDelay: Double,
                           stopPath: String, firstFramePath: String,
                           blockedHosts: [String] = []) -> [String] {
        var arguments = ["--duration", String(duration),
                         "--first-frame-delay", String(firstFrameDelay),
                         "--stop-path", stopPath,
                         "--first-frame-path", firstFramePath]
        for host in blockedHosts {
            arguments.append("--block-host")
            arguments.append(host)
        }
        return arguments
    }

    static func install(using processManager: ProcessManager) async throws -> Status {
        guard let source = bundledHelperURL() else { throw InstallError.bundledHelperMissing }
        let command = installCommand(source: source)
        let script = "do shell script \(appleScriptString(command)) with administrator privileges with prompt \(appleScriptString(L10n.text("安装崩铁免密启动辅助（只需一次，不会保存密码）")))"
        do {
            _ = try await processManager.launchAndWait(executablePath: "/usr/bin/osascript",
                                                       arguments: ["-e", script], timeout: 135)
        } catch {
            throw InstallError.authorizationFailed
        }
        let result = status()
        guard result.installed else { throw InstallError.verificationFailed }
        return result
    }

    private static func installedHelperIsValid() -> Bool {
        guard let bundled = bundledHelperURL(),
              let installed = installedHelperURL(),
              let bundledData = try? Data(contentsOf: bundled),
              let installedData = try? Data(contentsOf: installed) else { return false }
        guard SHA256.hash(data: bundledData) == SHA256.hash(data: installedData) else { return false }
        var info = stat()
        guard lstat(installed.path, &info) == 0, info.st_uid == 0,
              (info.st_mode & S_IXUSR) != 0 else { return false }
        return true
    }

    private static func installCommand(source: URL) -> String {
        let user = NSUserName()
        let principal = user.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil ? user : "ALL"
        let rule = "\(principal) ALL=(root) NOPASSWD: \(helperPath) *"
        return [
            "/usr/bin/install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools",
            "/usr/bin/install -o root -g wheel -m 755 \(shellQuote(source.path)) \(shellQuote(helperPath))",
            "/usr/bin/printf '%s\\n' \(shellQuote(rule)) > \(shellQuote(sudoersPath))",
            "/usr/bin/chown root:wheel \(shellQuote(sudoersPath))",
            "/usr/bin/chmod 440 \(shellQuote(sudoersPath))",
            "/usr/sbin/visudo -cf \(shellQuote(sudoersPath)) || { /bin/rm -f \(shellQuote(sudoersPath)); exit 1; }",
        ].joined(separator: " && ")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptString(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"" + escaped + "\""
    }
}