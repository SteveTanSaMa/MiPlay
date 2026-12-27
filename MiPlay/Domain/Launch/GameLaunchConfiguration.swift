import Foundation

/// A choice for one launch task. The compatibility configuration does not
/// change the user's stored game, Wine, or graphics preferences.
nonisolated public enum GameLaunchConfiguration: String, Sendable {
    static let zzzLowLatencyKey = "MiPlay.cxPreview.zzz.lowLatencyPresentation"

    static let zzzSROnlyKey = "MiPlay.cxPreview.zzz.srOnly"
    static let zzzFramePriorityKey = "MiPlay.cxPreview.zzz.frameGenerationPriority"

    /// MiPlay cannot observe the game's DLSS-G setting before its first drawable.
    /// Preserve the renderer's pool when interpolation is possible. Never force
    /// VSync, a frame cap, or a second presentation timer on top of Streamline.
    struct Presentation: Sendable {
        let preferFrameGeneration: Bool
        let doubleBuffer: Bool

        init(srOnly: Bool, lowLatency: Bool, priority: Bool) {
            preferFrameGeneration = !srOnly && priority
            doubleBuffer = lowLatency && !preferFrameGeneration
        }
    }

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
            let saved = try await manager.graphicsLaunchSettings(for: gameID)
            return GraphicsLaunchSettings(
                backend: .dxmt, useDirectX12: false, runtimeVariant: .stable,
                compatibilityDLLReplacementEnabled: saved.compatibilityDLLReplacementEnabled
            )
        }
    }

    func environmentSettings(from saved: GameEnvironmentSettings) -> GameEnvironmentSettings {
        guard self == .compatibility else { return saved }
        var settings = saved
        settings.dlssCompatibility = false
        return settings
    }

    func allowsLSFG(runtimeTag: String, backend: GraphicsBackend) -> Bool {
        self == .standard && WineCompatibilityCatalog.supportsLSFG(runtimeTag: runtimeTag, backend: backend)
    }
}
