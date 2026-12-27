// WineVersionManagerCatalog.swift
// MiPlay

import Foundation

// Source: Architecture Design -> ADR 037 -> fixed catalog entry
extension WineVersionManager {
    // MARK: - 获取可用版本列表

    /// Reads and validates the single product-approved catalog entry.
    public func fetchAvailableVersions() async throws -> [WineVersionInfo] {
        // Source: QA Report → F-003 — 60 分钟内存缓存
        if let cached = cachedVersions, let timestamp = cacheTimestamp {
            let elapsed = Date().timeIntervalSince(timestamp)
            if elapsed < 3600 {
                return cached
            }
        }

        // Every selectable entry is a product-pinned catalog record: its asset
        // identity is the complete version record, so no GitHub query is needed.
        // The list exposes install state only; selection stays global.
        let selectedTag = await wineRuntimeVariant().runtimeTag
        let support = await fileSystemRepository.appSupportDirectory()
        let entries = WineRuntimeDescriptor.approvedTags
            .compactMap { WineRuntimeDescriptor.approved(tag: $0) }
            .filter { $0.variant.isSelectable && $0.source.strategy == .pinnedAsset }
            .sorted { $0.tag < $1.tag }
            .map { descriptor in
                WineVersionInfo(
                    id: descriptor.tag,
                    tagName: descriptor.tag,
                    name: descriptor.displayName,
                    downloadURL: descriptor.assetURL,
                    fileSize: descriptor.assetSize,
                    publishedAt: Date(timeIntervalSince1970: 0),
                    sourceID: descriptor.source.id,
                    policyRevision: BuiltInWineVersions.officialSource.policyRevision,
                    assetName: descriptor.assetName,
                    expectedSHA256: descriptor.assetSHA256,
                    isDownloaded: Self.isRuntimeInstalled(at: descriptor.sourceRoot(support: support)),
                    isSelected: selectedTag == descriptor.tag
                )
            }
        cachedVersions = entries
        cacheTimestamp = Date()
        await logWriter.record(.init(
            level: .info, module: "WineVersionManager", eventName: "wine.catalog.response",
            operationID: UUID(), phase: "response", result: "completed",
            messageCode: "wine.catalog.refresh_completed",
            fields: ["sourceID": BuiltInWineVersions.officialSource.sourceID,
                     "policyRevision": BuiltInWineVersions.officialSource.policyRevision,
                     "itemCount": "\(entries.count)"]
        ))
        return entries
    }

    /// 获取可用版本列表（优先缓存，不抛出错误）
    public func getAvailableVersions() async -> [WineVersionInfo] {
        do {
            return try await fetchAvailableVersions()
        } catch {
            await logWriter.error("获取 Wine 版本列表失败: \(error.localizedDescription)", module: "WineVersionManager")
            return cachedVersions ?? []
        }
    }

    /// Returns an entry from the last policy-validated catalog.
    /// Downloads must be initiated by the scheduler after a catalog query;
    /// this accessor intentionally never performs network I/O.
    public func cachedAvailableVersion(tagName: String) -> WineVersionInfo? {
        cachedVersions?.first { $0.tagName == tagName }
    }

    /// Returns the last policy-validated catalog without initiating I/O.
    public func cachedAvailableVersions() -> [WineVersionInfo] {
        cachedVersions ?? []
    }

    /// Clears only in-memory catalog metadata. It never deletes a runtime,
    /// prefix, or cache file.
    public func clearCatalogCache() {
        cachedVersions = nil
        cacheTimestamp = nil
    }

    func applyPersistedSelection(_ variant: WineRuntimeVariant) {
        selectedVersionTag = variant.runtimeTag
        clearCatalogCache()
    }

    // MARK: - 版本选中

    /// Compatibility entry point. The fixed runtime has no selectable version;
    /// this succeeds only when the fixed runtime is already installed.
    public func selectVersion(tagName: String) async throws {
        guard tagName == Self.fixedRuntimeTag else {
            throw VersionManagerError.versionNotFound(tagName)
        }
        guard runtimeRecord != nil else {
            throw VersionManagerError.versionNotFound(L10n.text("固定 Wine 尚未安装"))
        }
        selectedVersionTag = tagName
    }

    public func globalWineVersion() async -> String? {
        let variant = await wineRuntimeVariant()
        return variant == .stable ? runtimeRecord?.identity : variant.runtimeTag
    }

    public func getSelectedVersionTag() async -> String? {
        await globalWineVersion()
    }

    public func wineVersionOverride(for gameID: String) -> String? {
        nil
    }

    /// Every game uses the current global runtime preference.
    public func effectiveVersion(for gameID: String) async -> String? {
        await globalWineVersion()
    }

    /// The per-game Wine product path was removed. Keep this compatibility seam
    /// explicit so old callers cannot silently reintroduce it.
    public func setWineVersionOverride(gameID: String, tagName: String) async throws {
        _ = gameID
        _ = tagName
        throw VersionManagerError.sourceInvalid(L10n.text("按游戏选择 Wine 已移除"))
    }

    /// Removes only the target Game's override so it falls back to global.
    public func removeWineVersionOverride(gameID: String) async throws {
        _ = gameID
    }

    public func selectVersion(tagName: String, for gameID: String) async throws {
        try await setWineVersionOverride(gameID: gameID, tagName: tagName)
    }

    public func getSelectedSourceID() -> String {
        selectedSourceID
    }

    public func availableSourceDescriptors() -> [BuiltInWineVersions.SourceDescriptor] {
        [BuiltInWineVersions.officialSource]
    }

    /// Source selection was removed. The fixed approved source is the only
    /// accepted value and changing it is never persisted.
    public func selectSource(sourceID: String) async throws {
        guard sourceID == BuiltInWineVersions.officialSource.sourceID else {
            throw VersionManagerError.sourceInvalid(L10n.text("Wine 来源选择已移除"))
        }
    }

    // MARK: - 版本就绪检查

    /// Checks the managed runtime itself. A game-specific WineReady result is
    /// produced by `checkReadiness(for:)`, which also requires an existing
    /// verified prefix. This method intentionally has no side effects.
}
