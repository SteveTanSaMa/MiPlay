import Foundation
import Darwin

/// 根据本次退出事实生成诊断；信号只能说明终止机制，不能证明发起方。
enum GameExitDiagnostic {
    nonisolated enum RunningExit: Equatable {
        case normal, stopped, statusUnavailable, failed
    }

    nonisolated static func runningExit(statusCode: Int32, terminatedBySignal: Bool) -> RunningExit {
        if terminatedBySignal {
            switch statusCode {
            case SIGKILL, SIGTERM, SIGINT: return .stopped
            case 1..<NSIG: return .failed
            default: return .statusUnavailable
            }
        }
        if !(0...255).contains(statusCode) { return .statusUnavailable }
        return statusCode == 0 ? .normal : .failed
    }

    nonisolated static func failureAfterRunning(statusCode: Int32, terminatedBySignal: Bool, output: String) -> String? {
        guard runningExit(statusCode: statusCode, terminatedBySignal: terminatedBySignal) == .failed else { return nil }
        return summary(statusCode: statusCode, terminatedBySignal: terminatedBySignal, output: output)
    }

    nonisolated static func summary(
        statusCode: Int32,
        terminatedBySignal: Bool,
        output: String
    ) -> String {
        if statusCode < 0 || (terminatedBySignal && statusCode == 0) {
            return L10n.text("游戏进程已结束，但未取得有效退出状态，无法区分闪退与外部强制退出")
        }
        if terminatedBySignal {
            switch statusCode {
            case SIGKILL:
                return L10n.text("游戏进程被强制终止（SIGKILL）；可能是手动强制退出或系统终止，无法确认发起方")
            case SIGTERM, SIGINT:
                return L10n.text("游戏进程收到终止信号（%@）；无法确认是否由用户发起", String(describing: signalName(statusCode)))
            case SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE:
                return L10n.text("游戏进程因崩溃类信号结束（%@）；具体原因请查看本次启动日志", String(describing: signalName(statusCode)))
            default:
                return L10n.text("游戏进程因信号 %@ 结束；退出原因尚未确认", String(describing: statusCode))
            }
        }
        if statusCode == 0 { return "" }
        let prefix = L10n.text("游戏进程异常退出（退出码 %@）", String(describing: statusCode))
        if output.lowercased().split(separator: "\n").contains(where: { line in
            line.contains("err:module:import_dll library wdfldr.sys ")
                && line.contains("hoyokprotect.sys") && line.contains("not found")
        }) {
            return L10n.text("%@。Wine 找不到 HoYoKProtect.sys 所需的 WDFLDR.SYS，游戏驱动加载失败", prefix)
        }
        if hasDriverLoadFailure(output) {
            return L10n.text("%@；本次日志显示反作弊驱动加载失败，可能存在 Wine 兼容问题", String(describing: prefix))
        }
        return L10n.text("%@；具体原因请查看本次启动日志", String(describing: prefix))
    }

    /// 必须在同一条日志中同时有驱动名、加载上下文和失败证据。
    /// 仅出现文件名、历史错误或一般 Wine err 行都不足以确认反作弊原因。
    nonisolated private static func hasDriverLoadFailure(_ output: String) -> Bool {
        output.lowercased().split(separator: "\n").contains { line in
            let driver = line.contains("wdfldr.sys") || line.contains("hoyokprotect.sys")
            let loading = line.contains("import_dll") || line.contains("library") || line.contains("load")
            let failure = line.contains("not found") || line.contains("failed")
                || line.contains("cannot") || line.contains("could not")
            return driver && loading && failure
        }
    }

    nonisolated private static func signalName(_ signal: Int32) -> String {
        switch signal {
        case SIGTERM: return "SIGTERM"
        case SIGINT: return "SIGINT"
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGTRAP: return "SIGTRAP"
        case SIGFPE: return "SIGFPE"
        default: return String(signal)
        }
    }
}
