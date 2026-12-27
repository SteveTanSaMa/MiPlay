//
//  LibraryViewModelModels.swift
//  MiPlay
//

import Foundation

enum FirstRunMediaState: Equatable {
    case waiting
    case working(OperationProgressPresentation)
    case ready
    case failed(String)
}

struct StartupLogLine: Identifiable, Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case running, succeeded, background, failed
    }

    let id: Int
    let step: String
    let message: String
    let status: Status
    /// Boot-console timestamp, rendered as a dmesg-style monotonic offset.
    let timestamp: Date

    init(id: Int, step: String, message: String, status: Status, timestamp: Date = .now) {
        self.id = id
        self.step = step
        self.message = message
        self.status = status
        self.timestamp = timestamp
    }
}

// Source: Architecture Design -> ViewModel Layer -> LibraryViewModel

extension LibraryViewModel {
    /// 启动进度
    public struct LaunchProgress: Sendable {
        private let phaseKey: String
        public var phase: String { L10n.text(phaseKey) }
        public let progress: Double?
        let state: OperationProgressPresentation.State

        init(phase: String, progress: Double?, state: OperationProgressPresentation.State = .working) {
            self.phaseKey = phase
            self.progress = progress
            self.state = state
        }

        init(task: ScheduledTask) {
            self.init(phase: task.phaseDescription, progress: task.progress,
                      state: OperationProgressPresentation.state(for: task))
        }
    }

    /// 主按钮操作类型
    public enum PrimaryAction: Sendable {
        case locate
        case reauthorizeDirectory
        case chooseInstallationDirectory
        case launch
        case update
        case resumeDownload
        case recoverGame
        case predownload
        case retryRecovery
    }

    /// 主按钮状态
    public enum PrimaryButtonState: Sendable {
        case enabled(label: String, action: PrimaryAction)
        case disabled(String)
        case inProgress(String)

        public var label: String {
            switch self {
            case .enabled(let label, _): return label
            case .disabled(let label), .inProgress(let label): return label
            }
        }

        public var isEnabled: Bool {
            action != nil
        }

        public var isLoading: Bool {
            if case .inProgress = self { return true }
            return false
        }

        public var action: PrimaryAction? {
            switch self {
            case .enabled(_, let action): return action
            case .inProgress, .disabled: return nil
            }
        }
    }
}
