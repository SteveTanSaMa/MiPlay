import Foundation

nonisolated public enum GameRenderer: String, Sendable, CaseIterable {
    case dxmt, gptk
}

/// Renderer and global Wine preferences captured together for one launch.
nonisolated public struct GraphicsLaunchSettings: Sendable, Equatable {
    public internal(set) var backend: GraphicsBackend
    public internal(set) var useDirectX12: Bool
    public internal(set) var compatibilityDLLReplacementEnabled: Bool
    var compatibilityOverrides = GameCompatibilityOverrides()
    public var renderer: GameRenderer { backend == .gptk ? .gptk : .dxmt }
    public let runtimeVariant: WineRuntimeVariant

    public init(
        backend: GraphicsBackend = .defaultBackend,
        useDirectX12: Bool = false,
        runtimeVariant: WineRuntimeVariant = .stable,
        compatibilityDLLReplacementEnabled: Bool = true
    ) {
        self.backend = useDirectX12 ? .gptk : backend
        self.useDirectX12 = useDirectX12
        self.runtimeVariant = runtimeVariant.isSelectable ? runtimeVariant : .stable
        self.compatibilityDLLReplacementEnabled = compatibilityDLLReplacementEnabled
    }

    init(_ settings: PerGameSettings?, runtimeVariant: WineRuntimeVariant = .stable) {
        self.init(backend: settings?.graphicsBackend ?? .defaultBackend,
                  useDirectX12: settings?.useDirectX12 ?? false, runtimeVariant: runtimeVariant,
                  compatibilityDLLReplacementEnabled: settings?.compatibilityDLLReplacementEnabled ?? true)
        compatibilityOverrides = settings?.compatibilityOverrides ?? .init()
    }
}

/// Register before a renderer preference setter returns so a launch can wait
/// for pending writes for its own store and game.
@MainActor
enum GraphicsSettingsPersistence {
    private struct Key: Hashable {
        let store: ObjectIdentifier
        let gameID: String?
    }

    private struct Pending {
        // Keep the object alive while its identity is used as a queue key.
        let store: PersistenceStore
        let revision: UUID
        let task: Task<Void, Never>
    }

    private static var pending: [Key: Pending] = [:]

    @discardableResult
    static func enqueue(
        store: PersistenceStore,
        gameID: String?,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let key = Key(store: ObjectIdentifier(store), gameID: gameID)
        let predecessor = pending[key]?.task
        let revision = UUID()
        let task = Task {
            await predecessor?.value
            await operation()
            if pending[key]?.revision == revision { pending.removeValue(forKey: key) }
        }
        pending[key] = Pending(store: store, revision: revision, task: task)
        return task
    }

    static func flush(store: PersistenceStore, gameID: String?) async {
        let key = Key(store: ObjectIdentifier(store), gameID: gameID)
        while let task = pending[key]?.task { await task.value }
    }

    static func flushLaunch(store: PersistenceStore, gameID: String) async {
        let keys = [Key(store: ObjectIdentifier(store), gameID: nil), Key(store: ObjectIdentifier(store), gameID: gameID)]
        while let task = keys.compactMap({ pending[$0]?.task }).first { await task.value }
    }
}

extension WineVersionManager {
    public func graphicsLaunchSettings(for gameID: String) async throws -> GraphicsLaunchSettings {
        await GraphicsSettingsPersistence.flushLaunch(store: persistenceStore, gameID: gameID)
        try Task.checkCancellation()
        let data = try await persistenceStore.readAppData()
        return GraphicsLaunchSettings(data.perGameSettings[gameID], runtimeVariant: data.wineRuntimeVariant)
    }

    public func graphicsBackend(for gameID: String) async throws -> GraphicsBackend {
        try await graphicsLaunchSettings(for: gameID).backend
    }
}
