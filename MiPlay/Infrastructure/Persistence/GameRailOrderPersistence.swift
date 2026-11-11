import Foundation

/// Queue preference edits before returning to the drag gesture, so a new
/// library model can wait for the previous window's last committed order.
@MainActor
enum GameRailOrderPersistence {
    private struct Pending {
        let store: PersistenceStore
        let revision: UUID
        let task: Task<Void, Never>
    }

    private static var pending: [ObjectIdentifier: Pending] = [:]

    @discardableResult
    static func enqueue(
        store: PersistenceStore,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let key = ObjectIdentifier(store)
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

    static func flush(store: PersistenceStore) async {
        let key = ObjectIdentifier(store)
        while let task = pending[key]?.task { await task.value }
    }
}
