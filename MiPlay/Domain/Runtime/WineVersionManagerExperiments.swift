import Foundation

extension WineVersionManager {
    public func wineRuntimeVariant() async -> WineRuntimeVariant {
        await GraphicsSettingsPersistence.flush(store: persistenceStore, gameID: nil)
        let variant = (try? await persistenceStore.readAppData())?.wineRuntimeVariant ?? .stable
        return variant.isSelectable ? variant : .stable
    }

    /// One launch owns one immutable renderer/runtime selection. ARM64 builds
    /// stay in the private experiment tree and never use the x86 shared seed.
    internal func runtimeForLaunch(settings: GraphicsLaunchSettings) async throws -> ManagedWineRuntime {
        try Task.checkCancellation()
        let variant = settings.runtimeVariant
        guard variant.isSelectable, variant.isAvailable() else {
            throw VersionManagerError.sourceInvalid(L10n.text("所选 Wine 版本不支持当前芯片或 macOS 版本"))
        }
        if variant.isExperimental {
            let support = await fileSystemRepository.appSupportDirectory()
            let descriptor = variant.descriptor
            let root = descriptor.sourceRoot(support: support).resolvingSymlinksInPath().standardizedFileURL
            guard Self.isRuntimeInstalled(at: root), let wineRuntimeProvider else {
                throw VersionManagerError.versionNotFound(variant.runtimeTag)
            }
            let runtime = ManagedWineRuntime(tagName: variant.runtimeTag, rootURL: root)
            do { _ = try await wineRuntimeProvider.load(runtime: runtime) }
            catch { throw VersionManagerError.sourceInvalid(L10n.text("ARM64 Wine runtime 检测失败：%@", error.localizedDescription)) }
            return runtime
        }
        guard let runtime = await validatedManagedRuntime(for: settings.runtimeVariant) else {
            throw VersionManagerError.versionNotFound(Self.fixedRuntimeTag)
        }
        return runtime
    }
}
