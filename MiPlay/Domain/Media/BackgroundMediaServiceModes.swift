// BackgroundMediaServiceModes.swift
// MiPlay

@preconcurrency import Foundation
import CryptoKit

// Source: Architecture Design -> Service Contract -> BackgroundMediaService
// Media mode selection, remote loading, and presentation.
extension BackgroundMediaService {
    // MARK: - Mode Management

    public func getBackgroundMode(for gameId: String) -> BackgroundMode {
        return backgroundModes[gameId] ?? .dynamic
    }

    /// 设置背景模式
    public func setBackgroundMode(for gameId: String, mode: BackgroundMode, customPath: String? = nil) async {
        // Invalidate an in-flight conversion before the persistence await.
        backgroundLoadGenerations[gameId] = UUID()
        backgroundModes[gameId] = mode
        if mode == .custom, let path = customPath {
            customImagePaths[gameId] = path
        } else {
            customImagePaths.removeValue(forKey: gameId)
        }
        let modesSnapshot = backgroundModes.mapValues { $0.rawValue }
        let customPathsSnapshot = customImagePaths
        do {
            try await persistenceStore.updateAppData { appData in
                appData.backgroundModes = modesSnapshot
                appData.customImagePaths = customPathsSnapshot
            }
        } catch {
            await logWriter.error("背景设置持久化失败: \(error.localizedDescription)", module: "BackgroundMediaService")
        }
        await loadMedia(for: gameId)
    }

    // MARK: - Media Loading

    /// 加载指定游戏的背景素材
    public func loadMedia(for gameId: String) async {
        await loadMedia(for: gameId, onTransfer: nil)
    }

    internal func loadMedia(for gameId: String, onTransfer: TransferObserver?) async {
        let operationID = UUID()
        transferObservers[operationID] = onTransfer
        defer { transferObservers.removeValue(forKey: operationID) }
        backgroundRetentionTasks.removeValue(forKey: gameId)?.cancel()
        backgroundRetentionTokens.removeValue(forKey: gameId)
        backgroundLoadGenerations[gameId] = operationID
        var backgroundsToRetain: [HoyoPlayBackground]?
        await logWriter.record(.init(
            level: .info,
            module: "BackgroundMediaService",
            eventName: "background.load",
            operationID: operationID,
            gameID: gameId,
            phase: "started",
            result: "inProgress",
            messageCode: "background.load_started"
        ))
        guard isCurrentLoad(for: gameId, generation: operationID) else { return }
        mediaStates[gameId] = .loading

        let mode = backgroundModes[gameId] ?? .dynamic

        // Source: ADR 019 — content-addressable 缓存策略
        // 非 custom 模式：按资源身份更新缓存；是否保留过时素材由设置控制。
        if mode != .custom {
            do {
                let entries = try await fetchGameBackgrounds()
                guard isCurrentLoad(for: gameId, generation: operationID) else { return }
                if let backgrounds = findBackgrounds(in: entries, for: gameId) {
                    backgroundsToRetain = backgrounds
                    let fingerprint = collectionFingerprint(
                        from: backgrounds,
                        sourceID: backgroundSourceID
                    )
                    let persisted = await loadPersistedCollectionFingerprint(for: gameId)
                    guard isCurrentLoad(for: gameId, generation: operationID) else { return }
                    do {
                        try await reconcileBackgroundCache(
                            gameId: gameId,
                            currentBackgrounds: backgrounds,
                            persisted: persisted,
                            generation: operationID
                        )
                    } catch {
                        // 归档失败时不能继续下载覆盖旧资源或提交新指纹。
                        await logWriter.error("背景缓存维护失败: \(error.localizedDescription)", module: "BackgroundMediaService")
                        guard isCurrentLoad(for: gameId, generation: operationID) else { return }
                        mediaStates[gameId] = .failed(L10n.text("背景缓存维护失败"))
                        return
                    }
                    guard isCurrentLoad(for: gameId, generation: operationID) else { return }
                    await persistCollectionFingerprint(fingerprint, for: gameId)

                    if let currentBgId = resolveCurrentBackground(from: backgrounds)?.id,
                       await allCacheFilesExist(for: gameId, backgroundId: currentBgId) {
                        await presentLoadedMedia(for: gameId, backgroundId: currentBgId, generation: operationID)
                        if retainsOutdatedBackgrounds(for: gameId) {
                            scheduleRetainedBackgrounds(backgrounds, for: gameId, generation: operationID)
                        }
                        return
                    }
                }
            } catch {
                await logWriter.warning(
                    "API 请求失败，保留现有缓存与指纹: \(error.localizedDescription)",
                    module: "BackgroundMediaService"
                )
                guard isCurrentLoad(for: gameId, generation: operationID) else { return }
                mediaStates[gameId] = .failed(L10n.text("API 不可用"))
                return
            }
        }

        guard isCurrentLoad(for: gameId, generation: operationID) else { return }
        switch mode {
        case .dynamic:
            await loadDynamicMedia(for: gameId, generation: operationID)
        case .static:
            await loadStaticMedia(for: gameId, generation: operationID)
        case .custom:
            await loadCustomMedia(for: gameId)
        }
        if mode != .custom, retainsOutdatedBackgrounds(for: gameId), let backgroundsToRetain {
            scheduleRetainedBackgrounds(backgroundsToRetain, for: gameId, generation: operationID)
        }
    }

    /// A mode change, refresh or cache clear invalidates older scheduled work.
    /// Its result must never replace a newer image or custom background.
    internal func isCurrentLoad(for gameId: String, generation: UUID?) -> Bool {
        !Task.isCancelled && (generation == nil || backgroundLoadGenerations[gameId] == generation)
    }

    /// 从 HoyoPlay API 获取素材信息（5 分钟内复用缓存）
    internal func fetchGameBackgrounds() async throws -> [HoyoPlayGameEntry] {
        if let entries = cachedEntries, let ts = cacheTimestamp, Date().timeIntervalSince(ts) < 300 {
            return entries
        }
        await logWriter.record(.init(
            level: .info,
            module: "BackgroundMediaService",
            eventName: "background.api",
            phase: "request",
            result: "inProgress",
            messageCode: "background.api_started"
        ))
        let response: HoyoPlayResponse = try await networkProvider.request(
            HoyoPlayResponse.self,
            from: hoyoPlayURL
        )
        await logWriter.record(.init(
            level: .info,
            module: "BackgroundMediaService",
            eventName: "background.api",
            phase: "response",
            result: "completed",
            messageCode: "background.api_completed",
            fields: ["itemCount": String(response.data.gameInfoList.count)]
        ))
        cachedEntries = response.data.gameInfoList
        cacheTimestamp = Date()
        return response.data.gameInfoList
    }

    /// 在 API 返回中找到匹配游戏的素材条目
    internal func findBackgrounds(in entries: [HoyoPlayGameEntry], for gameId: String) -> [HoyoPlayBackground]? {
        guard let biz = gameKeyMap[gameId] else { return nil }
        guard let backgrounds = entries.first(where: { $0.game.biz == biz })?.backgrounds else { return nil }
        // API identifiers are external data, not trusted filesystem paths.
        // Disambiguate duplicate identifiers by the actual resource identity.
        let counts = Dictionary(backgrounds.map { ($0.id.lowercased(), 1) }, uniquingKeysWith: +)
        return backgrounds.map { background in
            let id = background.id
            let safe = !id.isEmpty && id.utf8.count <= 128 && id != "." && id != ".." &&
                id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
            guard !safe || counts[id.lowercased(), default: 0] > 1 else { return background }
            let components = [id, background.type ?? "", background.background?.url ?? "",
                              background.video?.url ?? "", background.theme?.url ?? "",
                              background.icon?.url ?? "", background.icon?.hoverURL ?? ""]
            let identity = (try? JSONEncoder().encode(components)) ?? Data()
            let digest = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
            return background.withCacheID("group-" + digest)
        }
    }

    /// 按 API 顺序优先选择含视频 URL 的背景组；没有视频时回退到第一组。
    /// 缓存检查、动态与静态加载共用同一选择，保持组内素材一致。
    internal func resolveCurrentBackground(from backgrounds: [HoyoPlayBackground]) -> HoyoPlayBackground? {
        backgrounds.first(where: { ($0.video?.url ?? "").isEmpty == false }) ?? backgrounds.first
    }

    // MARK: - Dynamic Mode（视频背景 + theme 叠加）

    internal func loadDynamicMedia(for gameId: String, generation: UUID? = nil) async {
        do {
            let entries = try await fetchGameBackgrounds()
            guard isCurrentLoad(for: gameId, generation: generation) else { return }
            guard let backgrounds = findBackgrounds(in: entries, for: gameId) else {
                mediaStates[gameId] = .failed(L10n.text("未找到游戏素材信息"))
                return
            }

            guard let current = resolveCurrentBackground(from: backgrounds) else {
                mediaStates[gameId] = .failed(L10n.text("无可用背景素材"))
                return
            }
            guard (current.video?.url ?? "").isEmpty == false else {
                // 没有视频组时使用第一组的静态背景图。
                await loadBackgroundFromAPI(backgrounds: backgrounds, gameId: gameId, generation: generation)
                return
            }

            let videoBg = current
            let bgId = videoBg.id

            // Source: ADR 019 — content-addressable 缓存
            // 检查同一 backgroundId 的缓存是否完整
            if await hasSubCache(for: gameId, backgroundId: bgId, type: .video, ext: "mp4"),
               await cachedImageURL(for: gameId, backgroundId: bgId, type: .background) != nil {
                await presentLoadedMedia(for: gameId, backgroundId: bgId, generation: generation)
                return
            }

            // Keep and display the original WebP. The selected image remains
            // required even when historical background retention is disabled.
            _ = await loadOriginalImage(from: videoBg.background?.url, gameId: gameId,
                                        backgroundId: bgId, type: .background, generation: generation)

            // The scheduler continues owning the long-running operation, but
            // presentation can proceed as soon as its still image is usable.
            // Do not expose an old/partial MP4 while replacing its quality profile.
            await presentBackgroundStillIfAvailable(for: gameId, backgroundId: bgId, generation: generation)
            guard isCurrentLoad(for: gameId, generation: generation) else { return }

            // Theme is a small image; make it available with the still while
            // video conversion continues in the same background task.
            await loadThemeImage(from: videoBg, gameId: gameId, backgroundId: bgId, generation: generation)
            guard isCurrentLoad(for: gameId, generation: generation) else { return }

            // === 下载视频 (video.webm → .mp4) ===
            // Source: ADR 019 — 空 URL 跳过
            if !(await hasSubCache(for: gameId, backgroundId: bgId, type: .video, ext: "mp4")),
               let videoURLStr = videoBg.video?.url, !videoURLStr.isEmpty,
               let videoURL = URL(string: videoURLStr) {
                let webmDest = await cacheURL(gameId: gameId, backgroundId: bgId, type: .video, ext: "webm").path
                if !(await hasSubCache(for: gameId, backgroundId: bgId, type: .video, ext: "webm")) {
                    await downloadFile(from: videoURL, to: webmDest, generation: generation)
                }
                guard isCurrentLoad(for: gameId, generation: generation) else { return }
                if FileManager.default.fileExists(atPath: webmDest) {
                    let mp4Dest = await cacheURL(gameId: gameId, backgroundId: bgId, type: .video, ext: "mp4").path
                    await transcodeCurrentVideo(inputPath: webmDest, outputPath: mp4Dest,
                                                gameId: gameId, generation: generation)
                    guard isCurrentLoad(for: gameId, generation: generation) else { return }
                    if !retainsOutdatedBackgrounds(for: gameId),
                       await hasSubCache(for: gameId, backgroundId: bgId, type: .video, ext: "mp4") {
                        _ = try? FileManager.default.removeItem(atPath: webmDest)
                    }
                }
            }

            // === 展示结果 ===
            await presentLoadedMedia(for: gameId, backgroundId: bgId, generation: generation)

        } catch {
            await logWriter.error("HoyoPlay API 请求失败: \(error.localizedDescription)", module: "BackgroundMediaService")
            guard isCurrentLoad(for: gameId, generation: generation) else { return }
            mediaStates[gameId] = .failed(L10n.text("API 不可用"))
        }
    }

    // MARK: - Static Mode（仅背景图）

    internal func loadStaticMedia(for gameId: String, generation: UUID? = nil) async {
        do {
            let entries = try await fetchGameBackgrounds()
            guard isCurrentLoad(for: gameId, generation: generation) else { return }
            guard let backgrounds = findBackgrounds(in: entries, for: gameId) else {
                mediaStates[gameId] = .failed(L10n.text("未找到游戏素材信息"))
                return
            }

            await loadBackgroundFromAPI(backgrounds: backgrounds, gameId: gameId, generation: generation)

        } catch {
            await logWriter.error("HoyoPlay API 请求失败: \(error.localizedDescription)", module: "BackgroundMediaService")
            guard isCurrentLoad(for: gameId, generation: generation) else { return }
            mediaStates[gameId] = .failed(L10n.text("API 不可用"))
        }
    }

    // MARK: - Unified API Loading

    /// 从 API backgrounds 中加载原始 WebP，图片就绪后继续准备 theme。
    internal func loadBackgroundFromAPI(backgrounds: [HoyoPlayBackground], gameId: String,
                                       generation: UUID? = nil) async {
        guard isCurrentLoad(for: gameId, generation: generation) else { return }
        guard let bgEntry = resolveCurrentBackground(from: backgrounds),
              let bgURLStr = bgEntry.background?.url,
              !bgURLStr.isEmpty else {
            mediaStates[gameId] = .failed(L10n.text("无可用背景素材"))
            return
        }

        let bgId = bgEntry.id

        _ = await loadOriginalImage(from: bgURLStr, gameId: gameId, backgroundId: bgId,
                                    type: .background, generation: generation)
        await presentBackgroundStillIfAvailable(for: gameId, backgroundId: bgId, generation: generation)
        await loadThemeImage(from: bgEntry, gameId: gameId, backgroundId: bgId, generation: generation)
        await presentLoadedMedia(for: gameId, backgroundId: bgId, generation: generation)
    }

    // MARK: - Custom Mode

    internal func loadCustomMedia(for gameId: String) async {
        guard let customPath = customImagePaths[gameId],
              FileManager.default.fileExists(atPath: customPath) else {
            mediaStates[gameId] = .failed(L10n.text("自定义图片路径无效"))
            return
        }
        themeImagePaths[gameId] = nil
        backgroundStillImagePaths[gameId] = customPath
        publishMedia(for: gameId, path: customPath, isVideo: false)
    }

    // MARK: - Helpers

    /// 下载文件到指定路径。预览等可取消流程会向底层 URLSession 传播取消。
    internal func downloadFile(from url: URL, to destPath: String, generation: UUID? = nil) async {
        let network = networkProvider
        let sessionID = UUID()
        let observer = generation.flatMap { transferObservers[$0] }
        let stream = await network.download(from: url, to: destPath, sessionID: sessionID)
        await withTaskCancellationHandler {
            for await tick in stream {
                if Task.isCancelled { break }
                if tick.error == nil { await observer?(tick) }
            }
        } onCancel: {
            Task { await network.cancelDownload(sessionID: sessionID) }
        }
        await observer?(nil)
    }
    /// Download away from the live group, validate with the native decoder,
    /// then publish the original bytes only if this load still owns the group.
    internal func loadOriginalImage(from urlString: String?, gameId: String, backgroundId: String,
                                    type: AssetType, generation: UUID? = nil) async -> URL? {
        guard isCurrentLoad(for: gameId, generation: generation) else { return nil }
        guard type == .background || type == .theme else { return nil }
        if let existing = await cachedImageURL(for: gameId, backgroundId: backgroundId, type: type) {
            return isCurrentLoad(for: gameId, generation: generation) ? existing : nil
        }
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString),
              isCurrentLoad(for: gameId, generation: generation) else { return nil }
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("miplay-image-\(UUID().uuidString).webp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        await downloadFile(from: url, to: temporary.path, generation: generation)
        guard isCurrentLoad(for: gameId, generation: generation) else { return nil }
        let decodable = await Task.detached(priority: .utility) {
            Self.isDecodableOriginalImage(at: temporary)
        }.value
        guard decodable, isCurrentLoad(for: gameId, generation: generation) else { return nil }
        let destination = await cacheURL(gameId: gameId, backgroundId: backgroundId, type: type, ext: "webp")
        guard isCurrentLoad(for: gameId, generation: generation) else { return nil }
        do {
            // Retention may have finished the same original while this request
            // was in flight. Do not overwrite a valid concurrent result.
            if await hasSubCache(for: gameId, backgroundId: backgroundId, type: type, ext: "webp") {
                return isCurrentLoad(for: gameId, generation: generation) ? destination : nil
            }
            guard isCurrentLoad(for: gameId, generation: generation) else { return nil }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            await logWriter.warning("背景原图缓存失败: \(error.localizedDescription)", module: "BackgroundMediaService")
            return nil
        }
    }

    internal func loadThemeImage(from bg: HoyoPlayBackground, gameId: String, backgroundId: String,
                                 generation: UUID? = nil) async {
        guard let image = await loadOriginalImage(from: bg.theme?.url, gameId: gameId,
                                                 backgroundId: backgroundId, type: .theme, generation: generation),
              isCurrentLoad(for: gameId, generation: generation),
              lastCachedBackgroundIds[gameId] == backgroundId else { return }
        themeImagePaths[gameId] = image.path
    }

    /// 检查 theme 缓存（从缓存读取，不触发网络请求）
    /// Source: ADR 019 — 接受 backgroundId，使用子目录缓存
    /// Publish only the selected group's complete still image while the
    /// scheduled operation keeps downloading/transcoding its video.
    internal func presentBackgroundStillIfAvailable(for gameId: String, backgroundId: String,
                                                    generation: UUID? = nil) async {
        guard let image = await cachedImageURL(for: gameId, backgroundId: backgroundId, type: .background) else { return }
        let theme = await cachedImageURL(for: gameId, backgroundId: backgroundId, type: .theme)
        guard isCurrentLoad(for: gameId, generation: generation) else { return }
        backgroundStillImagePaths[gameId] = image.path
        themeImagePaths[gameId] = theme?.path
        publishMedia(for: gameId, path: image.path, isVideo: false)
        await recordPresentedGroup(for: gameId, backgroundID: backgroundId, generation: generation)
    }

    /// Conversion can outlive a mode change or API refresh. Isolate its input
    /// and output from the live group, then publish only for the current load.
    private func transcodeCurrentVideo(inputPath: String, outputPath: String,
                                       gameId: String, generation: UUID?) async {
        guard isCurrentLoad(for: gameId, generation: generation) else { return }
        let fm = FileManager.default
        let temporary = fm.temporaryDirectory.appendingPathComponent("miplay-video-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temporary) }
        do {
            try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
            let input = temporary.appendingPathComponent("input.webm")
            let output = temporary.appendingPathComponent("video.mp4")
            try fm.copyItem(atPath: inputPath, toPath: input.path)
            try await mediaTranscoder.transcodeWebMToMP4(inputPath: input.path, outputPath: output.path)
            guard isCurrentLoad(for: gameId, generation: generation) else { return }
            let quality = output.appendingPathExtension("quality")
            guard try String(contentsOf: quality, encoding: .utf8) == MediaTranscoder.videoQualityProfile else { return }
            if fm.fileExists(atPath: outputPath) { try fm.removeItem(atPath: outputPath) }
            try fm.moveItem(atPath: output.path, toPath: outputPath)
            if fm.fileExists(atPath: outputPath + ".quality") { try fm.removeItem(atPath: outputPath + ".quality") }
            try fm.moveItem(atPath: quality.path, toPath: outputPath + ".quality")
        } catch {
            guard isCurrentLoad(for: gameId, generation: generation) else { return }
            await logWriter.warning("背景视频未就绪，继续使用图片: \(error.localizedDescription)", module: "BackgroundMediaService")
        }
    }

    /// 展示已加载的媒体（动态模式优先视频，静态图片优先 WebP、兼容 PNG）
    /// Source: ADR 019 — 接受 backgroundId，使用子目录缓存，成功后持久化
    internal func presentLoadedMedia(for gameId: String, backgroundId: String? = nil,
                                     generation: UUID? = nil, persistSelection: Bool = true) async {
        guard isCurrentLoad(for: gameId, generation: generation) else { return }
        let useVideo = (backgroundModes[gameId] ?? .dynamic) == .dynamic
        guard let bgId = backgroundId else {
            // 降级：无 backgroundId 时尝试旧版扁平缓存
            let mp4Key = cacheKey(gameId: gameId, type: .video, ext: "mp4")
            let bgKey = cacheKey(gameId: gameId, type: .background, ext: "png")
            if useVideo, await mediaCacheManager.hasCachedFile(for: mp4Key) {
                let path = await mediaCacheManager.cachedFileURL(for: mp4Key).path
                guard isCurrentLoad(for: gameId, generation: generation) else { return }
                let still = await mediaCacheManager.cachedFileURL(for: bgKey).path
                guard isCurrentLoad(for: gameId, generation: generation) else { return }
                backgroundStillImagePaths[gameId] = FileManager.default.fileExists(atPath: still) ? still : nil
                themeImagePaths[gameId] = nil
                publishMedia(for: gameId, path: path, isVideo: true)
            } else if await mediaCacheManager.hasCachedFile(for: bgKey) {
                let path = await mediaCacheManager.cachedFileURL(for: bgKey).path
                guard isCurrentLoad(for: gameId, generation: generation) else { return }
                backgroundStillImagePaths[gameId] = path
                themeImagePaths[gameId] = nil
                publishMedia(for: gameId, path: path, isVideo: false)
            } else if persistSelection {
                guard isCurrentLoad(for: gameId, generation: generation) else { return }
                mediaStates[gameId] = .failed(L10n.text("所有素材加载失败"))
            }
            return
        }

        let mp4Sub = await cacheURL(gameId: gameId, backgroundId: bgId, type: .video, ext: "mp4")
        let backgroundImage = await cachedImageURL(for: gameId, backgroundId: bgId, type: .background)
        let cachedVideoIsValid = await hasSubCache(for: gameId, backgroundId: bgId, type: .video, ext: "mp4")
        let hasVideo = useVideo && cachedVideoIsValid
        let theme = await cachedImageURL(for: gameId, backgroundId: bgId, type: .theme)
        guard isCurrentLoad(for: gameId, generation: generation) else { return }
        guard let path = hasVideo ? mp4Sub.path : backgroundImage?.path else {
            if persistSelection { mediaStates[gameId] = .failed(L10n.text("所有素材加载失败")) }
            return
        }
        backgroundStillImagePaths[gameId] = backgroundImage?.path
        themeImagePaths[gameId] = theme?.path
        publishMedia(for: gameId, path: path, isVideo: hasVideo)
        if persistSelection {
            await recordPresentedGroup(for: gameId, backgroundID: bgId, generation: generation)
        }
    }

    private func recordPresentedGroup(for gameId: String, backgroundID: String, generation: UUID?) async {
        do {
            if lastCachedBackgroundIds[gameId] != backgroundID {
                try await persistenceStore.updateAppData { appData in
                    appData.lastCachedBackgroundIds[gameId] = backgroundID
                }
                guard isCurrentLoad(for: gameId, generation: generation) else { return }
                lastCachedBackgroundIds[gameId] = backgroundID
            }
            await discardPreservedBackground(for: gameId)
        } catch {
            await logWriter.warning("背景 ID 持久化失败: \(error.localizedDescription)", module: "BackgroundMediaService")
        }
    }

}
