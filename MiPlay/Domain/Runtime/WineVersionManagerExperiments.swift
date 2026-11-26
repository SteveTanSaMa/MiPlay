import Foundation

extension WineVersionManager {
    public func wineRuntimeVariant() async -> WineRuntimeVariant {
        await GraphicsSettingsPersistence.flush(store: persistenceStore, gameID: nil)
        let variant = (try? await persistenceStore.readAppData())?.wineRuntimeVariant ?? .stable
        return variant.isSelectable ? variant : .stable
    }

    internal func validatedExperimentalRuntime(for variant: WineRuntimeVariant) async throws -> ManagedWineRuntime? {
        try WineExperimentalRuntimeManager.installedRuntime(
            support: await fileSystemRepository.appSupportDirectory(), variant: variant
        )
    }

    /// An existing cold archive can be restored as soon as the picker commits.
    /// A first installation without an archive still starts with the first game.
    internal func warmRuntimeFromColdStorage(for variant: WineRuntimeVariant) async throws {
        let runtime = variant.descriptor
        let support = await fileSystemRepository.appSupportDirectory()
        guard runtime.supportsColdStorage, await wineRuntimeVariant() == variant,
              WineRuntimeArchive.hasArchive(for: runtime, support: support) else { return }
        let use = try await WineRuntimeColdStorage.acquireUse(for: runtime, support: support)
        defer { withExtendedLifetime(use) {} }
        try Task.checkCancellation()
        guard await wineRuntimeVariant() == variant else { return }
        _ = try await runtimeForLaunch(settings: GraphicsLaunchSettings(runtimeVariant: variant))
    }

    internal func pruneInactiveRuntimes() async {
        guard let wineRuntimeProvider else { return }
        let selected = await wineRuntimeVariant()
        let support = await fileSystemRepository.appSupportDirectory().resolvingSymlinksInPath().standardizedFileURL
        for variant in WineRuntimeVariant.selectableCases where variant != selected && variant.descriptor.supportsColdStorage {
            if Task.isCancelled { return }
            let runtime = variant.descriptor
            _ = await wineRuntimeProvider.pruneInactiveRuntime(for: runtime) {
                try WineRuntimeArchive.canRestore(for: runtime, support: support)
            }
        }
    }

    /// One launch owns one immutable renderer/runtime selection. Experimental
    /// installation never changes the stable runtime or shared-prefix records.
    internal func runtimeForLaunch(settings: GraphicsLaunchSettings) async throws -> ManagedWineRuntime {
        try Task.checkCancellation()
        guard settings.runtimeVariant.isExperimental else {
            guard let runtime = await validatedRuntime() else {
                throw VersionManagerError.versionNotFound(Self.fixedRuntimeTag)
            }
            return runtime
        }
        guard settings.runtimeVariant.isSelectable, settings.runtimeVariant.isAvailable() else {
            throw VersionManagerError.sourceInvalid(L10n.text("所选实验版 Wine 不支持当前游戏或 macOS 版本"))
        }
        guard let wineRuntimeProvider else {
            throw VersionManagerError.sourceInvalid(L10n.text("实验 Wine 环境服务不可用"))
        }
        let manager = WineExperimentalRuntimeManager(
            downloader: wineVersionDownloader, fileSystemRepository: fileSystemRepository,
            wineRuntimeProvider: wineRuntimeProvider
        )
        if let installed = try? await manager.validatedRuntime(for: settings.runtimeVariant) { return installed }
        let sessionID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await manager.install(variant: settings.runtimeVariant, sessionID: sessionID)
        } onCancel: {
            Task { await manager.cancel(sessionID: sessionID) }
        }
    }
}
