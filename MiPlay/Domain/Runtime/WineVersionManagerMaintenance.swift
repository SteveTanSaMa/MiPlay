import Foundation

extension WineVersionManager {
    /// One-time migration when the committed shared prefix (or a stable-layout
    /// environment) was seeded by a runtime other than the current fixed one.
    /// Must run before fixed-runtime setup so the seed is rebuilt instead of
    /// being reused with registry paths into a deleted runtime.
    internal func migrateLegacyStorageIfNeeded() async {
        let data = (try? await persistenceStore.readAppData()) ?? AppData()
        let retained = Self.managedWineTags
        let resetSharedPrefix = data.sharedWinePrefix.map { !retained.contains($0.runtimeIdentity) } ?? false
        guard let wineRuntimeProvider else { return }
        await wineRuntimeProvider.migrateLegacyWineStorage(
            retainedTags: retained, resetSharedPrefix: resetSharedPrefix)
    }

    /// Startup/launch-adjacent storage maintenance. Reclaims retired runtimes,
    /// orphaned game environments, superseded generations, disposable prefix
    /// caches and stale persistence diagnostics. Best effort: reclamation is an
    /// optimization, never a correctness requirement, so this never throws.
    internal func maintainWineStorage() async {
        let store = persistenceStore
        // Missing library data must never be interpreted as an empty library.
        guard let data = try? await store.readAppData() else { return }
        let knownGameIDs = Set(data.games.map(\.id))
        let busyStates: Set<GameBusinessState> = [.launching, .running]
        var protectedGameIDs = Set(data.games.filter { busyStates.contains($0.state) }.map(\.id))
        protectedGameIDs.formUnion(
            data.recoveryRecords.filter { $0.resolvedAt == nil }.compactMap(\.gameID))
        if let wineRuntimeProvider {
            await wineRuntimeProvider.maintainEnvironmentStorage(
                knownGameIDs: knownGameIDs, busyGameIDs: protectedGameIDs)
        }
        await store.pruneDiagnostics()
    }
}
