//
//  PersistenceStoreModels.swift
//  MiPlay
//

import Foundation

// Source: Architecture Design -> Service Contract -> PersistenceStore
// Source: Architecture Design -> ADR 009 -> schema, backup, atomic verification

extension PersistenceStore {
    public enum RecoveryState: Sendable, Equatable {
        case initialData
        case readable
        case migrationRequired
        case migratedAndVerified
        case restoreAvailable(diagnosticPath: String)
        case recoveryFailed(diagnosticPath: String?)
    }

    public struct AppDataLoadResult: Sendable {
        public let data: AppData?
        public let state: RecoveryState

        public init(data: AppData?, state: RecoveryState) {
            self.data = data
            self.state = state
        }
    }

    public enum StoreError: Error, LocalizedError, Sendable {
        case fileNotFound(String)
        case encodingFailed(String)
        case decodingFailed(String)
        case writeFailed(String)
        case readFailed(String)
        case dataCorrupted(String)
        case migrationFailed(String)
        case recoveryRequired(String)
        case unsupportedSchema(Int)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound(let path): return L10n.text("文件未找到: %@", String(describing: path))
            case .encodingFailed(let detail): return L10n.text("数据编码失败: %@", String(describing: detail))
            case .decodingFailed(let detail): return L10n.text("数据解码失败: %@", String(describing: detail))
            case .writeFailed(let detail): return L10n.text("文件写入失败: %@", String(describing: detail))
            case .readFailed(let detail): return L10n.text("文件读取失败: %@", String(describing: detail))
            case .dataCorrupted(let detail): return L10n.text("数据损坏: %@", String(describing: detail))
            case .migrationFailed(let detail): return L10n.text("数据迁移失败: %@", String(describing: detail))
            case .recoveryRequired(let detail): return L10n.text("需要恢复应用数据: %@", String(describing: detail))
            case .unsupportedSchema(let version): return L10n.text("不支持的应用数据版本: %@", String(describing: version))
            }
        }
    }
}
