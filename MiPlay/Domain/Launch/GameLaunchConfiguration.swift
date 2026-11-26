import Foundation

/// A choice for one launch task. The compatibility configuration does not
/// change the user's stored game, Wine, or graphics preferences.
nonisolated public enum GameLaunchConfiguration: String, Sendable {
    case standard
    case compatibility

    private static let contextKey = "launchConfiguration"

    var taskContext: [String: String] {
        self == .standard ? [:] : [Self.contextKey: rawValue]
    }

    init?(taskContext: [String: String]) {
        guard let value = taskContext[Self.contextKey] else {
            self = .standard
            return
        }
        self.init(rawValue: value)
    }

    func graphicsSettings(for gameID: String, using manager: WineVersionManager) async throws -> GraphicsLaunchSettings {
        switch self {
        case .standard:
            return try await manager.graphicsLaunchSettings(for: gameID)
        case .compatibility:
            return GraphicsLaunchSettings(backend: .dxmt, useDirectX12: false, runtimeVariant: .stable)
        }
    }

    func environmentSettings(from saved: GameEnvironmentSettings) -> GameEnvironmentSettings {
        guard self == .compatibility else { return saved }
        var settings = saved
        settings.dlssCompatibility = false
        return settings
    }

    func allowsLSFG(runtimeTag: String, backend: GraphicsBackend) -> Bool {
        self == .standard && runtimeTag == WineRuntimeVariant.stable.runtimeTag && backend == .dxmt
    }
}
