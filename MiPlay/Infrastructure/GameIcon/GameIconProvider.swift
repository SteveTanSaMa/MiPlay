//
//  GameIconProvider.swift
//  MiPlay
//

import CoreGraphics
import Foundation
import ImageIO

// Source: 用户反馈 — 打包后的启动器 app 缺少图标，可用官方应用的 icon
//
// 图标来源：HoYoPlay（hyp-connect）公开接口 `getGames`，按 `biz`
// （hk4e_cn / hkrpg_cn / nap_cn / *_global）取官方图标。主界面沿用
// `display.icon` 原始方图，缓存到 `GameIcons/<GameType>.icns`；Dock/Finder
// 的 `.app` 图标用 `display.shortcut`（多尺寸 ICO，回退 `display.icon`）
// 完整放进 macOS 标准圆角网格，缓存到 `GameIcons/Dock/v2/<GameType>.icns`，
// 下载或转换失败时，界面和游戏 App 使用随包图标，后续仍可补齐缓存。

/// 官方游戏图标获取与转换。
public actor GameIconProvider {
    /// 区服。官方接口按 launcher 返回一份该区服的全部游戏列表；
    /// 游戏属于哪个区服由安装目录的 `config.ini`（`uapc` 字段）判定。
    public enum Region: String, Sendable, CaseIterable {
        case china
        case global

        nonisolated var gamesListURL: URL {
            switch self {
            case .china:
                return URL(string: "https://hyp-api.mihoyo.com/hyp/hyp-connect/api/getGames?launcher_id=jGHBHlcOq1&language=zh-cn")!
            case .global:
                return URL(string: "https://sg-hyp-api.hoyoverse.com/hyp/hyp-connect/api/getGames?launcher_id=VYTpXlbWo8&language=zh-cn")!
            }
        }
    }

    /// `getGames` 响应里本模块关心的字段。
    private struct GamesResponse: Decodable {
        struct Payload: Decodable {
            let games: [Entry]
        }
        struct Entry: Decodable {
            let biz: String
            let display: Display?

            struct Display: Decodable {
                let icon: Image?
                /// The official Windows shortcut artwork: a multi-size ICO
                /// up to 256×256. Preferred over the small promotional
                /// `icon` PNG so every game gets the same app-icon source.
                let shortcut: Image?

                struct Image: Decodable {
                    let url: String?
                }
            }
        }

        let retcode: Int
        let data: Payload?
    }

    private let networkProvider: NetworkDownloadProvider
    private let processManager: ProcessManager
    private let fileSystemRepository: GameFileSystemRepository
    private let logWriter: LogWriter

    /// One API read per region per launch. `raw` is the launcher-UI artwork,
    /// `dock` is the official shortcut artwork used for the rounded bundle icon.
    private struct IconSources {
        let raw: URL?
        let dock: URL?
    }
    private var cachedIconSources: [Region: [String: IconSources]] = [:]

    public init(
        networkProvider: NetworkDownloadProvider,
        processManager: ProcessManager,
        fileSystemRepository: GameFileSystemRepository,
        logWriter: LogWriter
    ) {
        self.networkProvider = networkProvider
        self.processManager = processManager
        self.fileSystemRepository = fileSystemRepository
        self.logWriter = logWriter
    }

    // MARK: - Provisioning

    /// Ensures both icon artifacts exist for the game: the original square
    /// artwork for the launcher UI and the rounded macOS-grid artwork for the
    /// Dock/Finder app bundle. Each is skipped when already usable.
    /// - Returns: the launcher-UI cache URL when usable, else the Dock cache.
    @discardableResult
    public func provisionIcon(
        for gameType: GameType,
        installPath: String?,
        assetRootURL: URL? = nil
    ) async -> URL? {
        let rootURL: URL
        if let assetRootURL {
            rootURL = assetRootURL
        } else {
            rootURL = await defaultAssetRootURL()
        }
        let rawDestination = GameIconAssets.cacheURL(for: gameType, assetRootURL: rootURL)
        let dockDestination = GameIconAssets.dockCacheURL(for: gameType, assetRootURL: rootURL)
        if GameIconAssets.isUsable(rawDestination) && GameIconAssets.isUsable(dockDestination) {
            return rawDestination
        }

        let region = Self.region(for: gameType, installPath: installPath)
        let biz = Self.biz(for: gameType, region: region)
        do {
            guard let sources = try await iconSources(for: biz, region: region),
                  sources.raw != nil || sources.dock != nil else {
                await logWriter.record(.init(
                    level: .warning,
                    module: "GameIconProvider",
                    eventName: "icon.provision",
                    gameID: gameType.rawValue,
                    phase: "resolve",
                    result: "unavailable",
                    errorCategory: "resourceNotFound",
                    messageCode: "icon.source_missing"
                ))
                return nil
            }
            if !GameIconAssets.isUsable(rawDestination), let raw = sources.raw {
                try await downloadIcon(from: raw, to: rawDestination, standardGrid: false)
            }
            if !GameIconAssets.isUsable(dockDestination), let dock = sources.dock ?? sources.raw {
                try await downloadIcon(from: dock, to: dockDestination, standardGrid: true)
            }
            let rawUsable = GameIconAssets.isUsable(rawDestination)
            let dockUsable = GameIconAssets.isUsable(dockDestination)
            await logWriter.record(.init(
                level: .info,
                module: "GameIconProvider",
                eventName: "icon.provision",
                gameID: gameType.rawValue,
                phase: "completed",
                result: "completed",
                messageCode: "icon.provisioned",
                fields: ["rawUsable": String(rawUsable), "dockUsable": String(dockUsable)]
            ))
            if rawUsable { return rawDestination }
            return dockUsable ? dockDestination : nil
        } catch {
            await logWriter.record(.init(
                level: .warning,
                module: "GameIconProvider",
                eventName: "icon.provision",
                gameID: gameType.rawValue,
                phase: "download",
                result: "failed",
                errorCategory: "apiNetworkError",
                messageCode: "icon.provision_failed"
            ))
            return nil
        }
    }

    /// Downloads one artwork URL and writes an `.icns`. `standardGrid` renders
    /// the macOS rounded grid (Dock/Finder); otherwise the square artwork is
    /// converted as-is for the launcher UI.
    private func downloadIcon(from url: URL, to destination: URL, standardGrid: Bool) async throws {
        let data = try await networkProvider.requestData(from: url)
        guard !data.isEmpty else { throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("空图标响应")) }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiPlayIcon-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        let downloadURL = temporaryDirectory.appendingPathComponent("download")
        try data.write(to: downloadURL, options: .atomic)
        let sourcePNG = temporaryDirectory.appendingPathComponent("source.png")
        _ = try await processManager.launchAndWait(
            executablePath: "/usr/bin/sips",
            arguments: ["-s", "format", "png", downloadURL.path, "--out", sourcePNG.path],
            timeout: 30
        )
        guard FileManager.default.fileExists(atPath: sourcePNG.path) else {
            throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("图标格式不受支持"))
        }
        let iconPNG: URL
        if standardGrid {
            let standardPNG = temporaryDirectory.appendingPathComponent("standard.png")
            try Self.renderStandardIcon(sourcePNG: sourcePNG, destinationURL: standardPNG)
            iconPNG = standardPNG
        } else {
            iconPNG = sourcePNG
        }
        try await convertToICNS(pngURL: iconPNG, destinationURL: destination, workDirectory: temporaryDirectory)
    }

    private func defaultAssetRootURL() async -> URL {
        await fileSystemRepository.appSupportDirectory()
            .appendingPathComponent("RuntimeAssets", isDirectory: true)
    }

    // MARK: - Source resolution

    /// 读取安装目录 `config.ini` 的 `uapc` 字段判断区服；读不到时按可执行文件名
    /// 回退（原神国服使用 `YuanShen.exe`），仍不确定则按国服处理。
    nonisolated static func region(for gameType: GameType, installPath: String?) -> Region {
        if let installPath {
            let configURL = URL(fileURLWithPath: installPath, isDirectory: true)
                .appendingPathComponent("config.ini")
            if let content = try? String(contentsOf: configURL, encoding: .utf8) {
                for biz in candidateBizIDs(for: gameType) where content.contains(biz) {
                    return biz.hasSuffix("_cn") ? .china : .global
                }
            }
            if gameType == .genshinImpact,
               FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: installPath, isDirectory: true)
                    .appendingPathComponent("YuanShen.exe").path
               ) {
                return .china
            }
        }
        return .china
    }

    /// 官方接口使用的 biz 标识（同一款游戏的国服/国际服条目）。
    nonisolated static func candidateBizIDs(for gameType: GameType) -> [String] {
        candidateBizIDs(for: gameType.definition)
    }

    /// International identity is optional for games only published in China.
    nonisolated static func candidateBizIDs(for definition: BuiltInGameDefinition) -> [String] {
        [definition.mainlandBiz, definition.globalBiz].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
    }

    nonisolated private static func biz(for gameType: GameType, region: Region) -> String {
        let candidates = candidateBizIDs(for: gameType)
        let suffix = region == .china ? "_cn" : "_global"
        return candidates.first { $0.hasSuffix(suffix) } ?? gameType.definition.mainlandBiz
    }

    private func iconSources(for biz: String, region: Region) async throws -> IconSources? {
        if let cached = cachedIconSources[region]?[biz] {
            return cached
        }
        let data = try await networkProvider.requestData(from: region.gamesListURL)
        let response = try JSONDecoder().decode(GamesResponse.self, from: data)
        guard response.retcode == 0, let games = response.data?.games else {
            throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("游戏列表响应异常"))
        }
        var map: [String: IconSources] = [:]
        for game in games {
            map[game.biz] = IconSources(
                raw: game.display?.icon?.url.flatMap { URL(string: $0) },
                dock: (game.display?.shortcut?.url ?? game.display?.icon?.url)
                    .flatMap { URL(string: $0) }
            )
        }
        cachedIconSources[region] = map
        return map[biz]
    }

    // MARK: - Standard icon rendering

    /// Fits the official artwork inside the macOS app-icon grid: a rounded
    /// square inset in a transparent 1024×1024 canvas. Preserve the complete
    /// artwork so logos and lettering at its edges are not clipped.
    nonisolated static func renderStandardIcon(sourcePNG: URL, destinationURL: URL) throws {
        let canvas: CGFloat = 1024
        let contentSide: CGFloat = 824
        let cornerRadius: CGFloat = 185
        guard let source = CGImageSourceCreateWithURL(sourcePNG as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(
                  data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("图标解码失败"))
        }
        context.clear(CGRect(x: 0, y: 0, width: canvas, height: canvas))
        let content = CGRect(
            x: (canvas - contentSide) / 2, y: (canvas - contentSide) / 2,
            width: contentSide, height: contentSide
        )
        context.addPath(CGPath(
            roundedRect: content, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil
        ))
        context.clip()
        let scale = min(
            content.width / CGFloat(image.width),
            content.height / CGFloat(image.height)
        )
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.draw(image, in: CGRect(
            x: content.midX - size.width / 2, y: content.midY - size.height / 2,
            width: size.width, height: size.height
        ))
        guard let output = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                  destinationURL as CFURL, "public.png" as CFString, 1, nil
              ) else {
            throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("图标编码失败"))
        }
        CGImageDestinationAddImage(destination, output, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("图标写入失败"))
        }
    }

    // MARK: - ICNS conversion

    /// Standard 1024 PNG → `.icns`：`sips` 生成各档尺寸，`iconutil` 打包。
    private func convertToICNS(pngURL: URL, destinationURL: URL, workDirectory: URL) async throws {
        let iconsetURL = workDirectory.appendingPathComponent("AppIcon.iconset", isDirectory: true)
        try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
        let sizes: [(name: String, pixels: Int)] = [
            ("icon_16x16", 16), ("icon_16x16@2x", 32),
            ("icon_32x32", 32), ("icon_32x32@2x", 64),
            ("icon_128x128", 128), ("icon_128x128@2x", 256),
            ("icon_256x256", 256), ("icon_256x256@2x", 512),
            ("icon_512x512", 512), ("icon_512x512@2x", 1024),
        ]
        for size in sizes {
            _ = try await processManager.launchAndWait(
                executablePath: "/usr/bin/sips",
                arguments: [
                    "-z", String(size.pixels), String(size.pixels),
                    pngURL.path,
                    "--out", iconsetURL.appendingPathComponent("\(size.name).png").path,
                ],
                timeout: 30
            )
        }
        let convertedURL = workDirectory.appendingPathComponent("AppIcon.icns")
        _ = try await processManager.launchAndWait(
            executablePath: "/usr/bin/iconutil",
            arguments: ["-c", "icns", iconsetURL.path, "-o", convertedURL.path],
            timeout: 30
        )
        guard GameIconAssets.isUsable(convertedURL) else {
            throw NetworkDownloadProvider.NetworkError.serviceUnavailable(L10n.text("iconutil 未生成 icns"))
        }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contentsOf: convertedURL).write(to: destinationURL, options: .atomic)
    }
}
