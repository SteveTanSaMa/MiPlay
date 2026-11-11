import Foundation

/// Register before a Picker setter returns. A launch waits only for pending
/// renderer writes belonging to its own PersistenceStore and game.
@MainActor
enum GraphicsSettingsPersistence {
    private struct Key: Hashable {
        let store: ObjectIdentifier
        let gameID: String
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
        gameID: String,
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

    static func flush(store: PersistenceStore, gameID: String) async {
        let key = Key(store: ObjectIdentifier(store), gameID: gameID)
        while let task = pending[key]?.task { await task.value }
    }
}

extension WineVersionManager {
    public func graphicsBackend(for gameID: String) async throws -> GraphicsBackend {
        await GraphicsSettingsPersistence.flush(store: persistenceStore, gameID: gameID)
        try Task.checkCancellation()
        return try await persistenceStore.readAppData().perGameSettings[gameID]?.graphicsBackend ?? .defaultBackend
    }
}
