import XCTest
import ImageIO
@testable import MiPlay

@MainActor extension MiPlayCoreTests {
    private func contrastImage(width: Int = 2, height: Int = 2,
                               pixels: [BackgroundContrastRGB]) -> BackgroundContrastImage {
        let bytes = pixels.flatMap { pixel in
            [UInt8((pixel.red * 255).rounded()), UInt8((pixel.green * 255).rounded()),
             UInt8((pixel.blue * 255).rounded()), UInt8(255)]
        }
        return BackgroundContrastImage(width: width, height: height, rgba: bytes)
    }

    private func contrastPalette(_ pixels: [BackgroundContrastRGB], width: Int = 2, height: Int = 2) -> BackgroundContrastPalette {
        BackgroundContrastSnapshot(image: contrastImage(width: width, height: height, pixels: pixels), theme: nil)
            .palette(in: CGRect(x: 0, y: 0, width: 1, height: 1),
                     viewport: CGSize(width: width, height: height), imageOffsetY: 0)
    }

    func testBackgroundContrastUsesLinearSRGBLuminanceAndKnownRatios() {
        XCTAssertEqual(BackgroundContrastRGB.white.contrast(against: .black), 21, accuracy: 0.00001)
        XCTAssertEqual(BackgroundContrastRGB(0.5, 0.5, 0.5).luminance, 0.214041, accuracy: 0.000001)
        XCTAssertEqual(BackgroundContrastRGB(1, 0, 0).luminance, 0.2126, accuracy: 0.000001)
    }

    func testBackgroundContrastChoosesReadableInkAcrossSolidColors() {
        let colors: [BackgroundContrastRGB] = [
            .black, .white, .init(0.5, 0.5, 0.5), .init(0.7, 0.3, 0.2),
            .init(0.1, 0.5, 0.8), .init(0.4, 0.8, 0.3), .init(0.9, 0.7, 0.1)
        ]
        for color in colors {
            let palette = contrastPalette(Array(repeating: color, count: 4))
            XCTAssertGreaterThanOrEqual(palette.representativeContrast, 4.5 - 0.00001)
            XCTAssertGreaterThanOrEqual(palette.minimumContrast, 4.5 - 0.00001)
            XCTAssertFalse(palette.requiresStrongOutline)
            XCTAssertLessThanOrEqual(palette.tintOpacity, 0.18, "Readability must not make the glass opaque")
        }
        XCTAssertTrue(contrastPalette(Array(repeating: .black, count: 4)).usesLightText)
        XCTAssertFalse(contrastPalette(Array(repeating: .white, count: 4)).usesLightText)
    }

    func testBackgroundContrastRetainsSubtleWallpaperHueAndProtectsMixedRegions() {
        let red = contrastPalette(Array(repeating: .init(0.5, 0.03, 0.03), count: 4))
        let blue = contrastPalette(Array(repeating: .init(0.03, 0.03, 0.5), count: 4))
        XCTAssertGreaterThan(red.foreground.red, red.foreground.blue)
        XCTAssertGreaterThan(blue.foreground.blue, blue.foreground.red)
        XCTAssertNotEqual(red.foreground, blue.foreground)
        let busy = contrastPalette([.black, .white, .white, .black])
        XCTAssertTrue(busy.requiresStrongOutline)
        XCTAssertLessThan(busy.minimumContrast, 4.5)
        XCTAssertGreaterThanOrEqual(busy.representativeContrast, 4.5 - 0.00001)
        XCTAssertLessThanOrEqual(busy.tintOpacity, 0.18)
        XCTAssertGreaterThanOrEqual(busy.shadowOpacity, 0.8)
    }

    func testBackgroundContrastMapsAspectFillCropAndVerticalOffset() {
        // The outer white columns are outside a centered 2:1 crop of a 4:1 image.
        let cropped = BackgroundContrastSnapshot(
            image: contrastImage(width: 4, height: 1, pixels: [.white, .black, .black, .white]), theme: nil
        ).palette(in: CGRect(x: 0, y: 0, width: 1, height: 1), viewport: CGSize(width: 2, height: 1), imageOffsetY: 0)
        XCTAssertTrue(cropped.usesLightText)
        XCTAssertGreaterThan(cropped.minimumContrast, 10)

        let verticallySplit = BackgroundContrastSnapshot(
            image: contrastImage(pixels: [.white, .white, .black, .black]), theme: nil
        )
        let top = CGRect(x: 0, y: 0, width: 1, height: 0.4)
        let normal = verticallySplit.palette(in: top, viewport: CGSize(width: 2, height: 2), imageOffsetY: 0)
        let shifted = verticallySplit.palette(in: top, viewport: CGSize(width: 2, height: 2), imageOffsetY: -1)
        XCTAssertFalse(normal.usesLightText)
        XCTAssertTrue(shifted.usesLightText, "Sampling follows BackgroundScene's upward image translation")
    }

    func testBackgroundContrastCompositesTransparentThemeAndHonorsAccessibilityFallback() {
        let base = contrastImage(pixels: Array(repeating: .black, count: 4))
        let transparent = BackgroundContrastImage(width: 2, height: 2, rgba: Array(repeating: 0, count: 16))
        let region = CGRect(x: 0, y: 0, width: 1, height: 1), viewport = CGSize(width: 2, height: 2)
        let clear = BackgroundContrastSnapshot(image: base, theme: transparent)
            .palette(in: region, viewport: viewport, imageOffsetY: 0)
        let opaque = BackgroundContrastSnapshot(image: base, theme: contrastImage(pixels: Array(repeating: .white, count: 4)))
            .palette(in: region, viewport: viewport, imageOffsetY: 0)
        XCTAssertTrue(clear.usesLightText)
        XCTAssertFalse(opaque.usesLightText)
        let snapshot = BackgroundContrastSnapshot(image: base, theme: nil)
        for fallback in [snapshot.palette(in: region, viewport: viewport, increasedContrast: true),
                         snapshot.palette(in: region, viewport: viewport, reduceTransparency: true)] {
            XCTAssertEqual(fallback, .opaqueDark)
            XCTAssertGreaterThan(fallback.minimumContrast, 7)
            XCTAssertEqual(fallback.foreground, .white)
        }
    }

    func testGameSelectionMarkerSamplesItsPositionAfterMoving() {
        let background = BackgroundContrastContext(
            snapshot: BackgroundContrastSnapshot(
                image: contrastImage(pixels: [.white, .white, .black, .black]), theme: nil
            ),
            viewport: CGSize(width: 200, height: 200)
        )
        let upper = GameSelectionMarkerStyle(
            background: background, frame: CGRect(x: 20, y: 10, width: 3, height: 20)
        )
        let lower = GameSelectionMarkerStyle(
            background: background, frame: CGRect(x: 20, y: 130, width: 3, height: 20)
        )
        XCTAssertFalse(upper.palette.usesLightText)
        XCTAssertTrue(lower.palette.usesLightText)
        XCTAssertGreaterThan(upper.palette.foreground.contrast(against: .white), 7)
        XCTAssertGreaterThan(lower.palette.foreground.contrast(against: .black), 7)
    }

    func testGameSelectionMarkerAccessibilityKeepsBareInkReadableOnLightAndDarkArt() {
        for color in [BackgroundContrastRGB.white, .black] {
            let background = BackgroundContrastContext(
                snapshot: BackgroundContrastSnapshot(
                    image: contrastImage(pixels: Array(repeating: color, count: 4)), theme: nil
                ),
                viewport: CGSize(width: 200, height: 200)
            )
            let frame = CGRect(x: 20, y: 60, width: 3, height: 20)
            let normal = GameSelectionMarkerStyle(background: background, frame: frame)
            let accessible = [
                GameSelectionMarkerStyle(background: background, frame: frame, increasedContrast: true),
                GameSelectionMarkerStyle(background: background, frame: frame, reduceTransparency: true)
            ]
            for style in accessible {
                XCTAssertEqual(style.palette, normal.palette)
                XCTAssertGreaterThan(style.palette.foreground.contrast(against: color), 7)
                XCTAssertGreaterThan(style.outlineWidth, normal.outlineWidth)
                XCTAssertGreaterThan(style.palette.foreground.contrast(against: style.palette.shadow), 7)
            }
        }
    }

    private func writeContrastPNG(_ image: BackgroundContrastImage, to url: URL) throws {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(image.rgba) as CFData))
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let cgImage = try XCTUnwrap(CGImage(
            width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: image.width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    func testBackgroundContrastSamplerDecodesWebPAndPreservesImageOrientation() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sampler = BackgroundContrastSampler()
        let webp = root.appendingPathComponent("original.webp")
        try Self.backgroundWebPFixture.write(to: webp)
        let webpSnapshot = await sampler.snapshot(imagePath: webp.path)
        XCTAssertEqual(webpSnapshot?.image.width, 2)
        XCTAssertEqual(webpSnapshot?.image.height, 2)

        let png = root.appendingPathComponent("orientation.png")
        try writeContrastPNG(contrastImage(pixels: [.white, .white, .black, .black]), to: png)
        let decoded = await sampler.snapshot(imagePath: png.path)
        let snapshot = try XCTUnwrap(decoded)
        let top = snapshot.palette(in: CGRect(x: 0, y: 0, width: 1, height: 0.4),
                                   viewport: CGSize(width: 2, height: 2), imageOffsetY: 0)
        let bottom = snapshot.palette(in: CGRect(x: 0, y: 0.6, width: 1, height: 0.4),
                                      viewport: CGSize(width: 2, height: 2), imageOffsetY: 0)
        XCTAssertFalse(top.usesLightText)
        XCTAssertTrue(bottom.usesLightText)
    }

    func testBackgroundContrastSamplerInvalidatesReplacedFilesAndBoundsCache() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sampler = BackgroundContrastSampler(capacity: 2)
        let file = root.appendingPathComponent("same-path.png")
        let region = CGRect(x: 0, y: 0, width: 1, height: 1), viewport = CGSize(width: 2, height: 2)
        try writeContrastPNG(contrastImage(pixels: Array(repeating: .black, count: 4)), to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: file.path)
        let old = await sampler.snapshot(imagePath: file.path)
        try writeContrastPNG(contrastImage(pixels: Array(repeating: .white, count: 4)), to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: file.path)
        let updated = await sampler.snapshot(imagePath: file.path)
        XCTAssertEqual(old?.palette(in: region, viewport: viewport, imageOffsetY: 0).usesLightText, true)
        XCTAssertEqual(updated?.palette(in: region, viewport: viewport, imageOffsetY: 0).usesLightText, false)
        for index in 0..<3 {
            let extra = root.appendingPathComponent("extra-\(index).png")
            try writeContrastPNG(contrastImage(pixels: Array(repeating: .black, count: 4)), to: extra)
            _ = await sampler.snapshot(imagePath: extra.path)
        }
        let count = await sampler.cachedSnapshotCount
        XCTAssertEqual(count, 2)
    }

    func testBackgroundContrastSamplerCancellationAndCorruptImageReturnNoPalette() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sampler = BackgroundContrastSampler()
        let file = root.appendingPathComponent("corrupt.webp")
        try Data("not an image".utf8).write(to: file)
        let corrupt = await sampler.snapshot(imagePath: file.path)
        XCTAssertNil(corrupt)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await sampler.snapshot(imagePath: file.path)
        }
        let result = await cancelled.value
        let count = await sampler.cachedSnapshotCount
        XCTAssertNil(result)
        XCTAssertEqual(count, 0)
    }

    func testBackgroundContrastPaletteCacheReusesNormalizedRegionsAndSnapshotCopies() async {
        let snapshot = BackgroundContrastSnapshot(
            image: contrastImage(pixels: [.white, .white, .black, .black]), theme: nil
        )
        let viewport = CGSize(width: 200, height: 200)
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let expected = snapshot.palette(in: full, viewport: viewport)
        let copy = snapshot
        await Task.detached {
            DispatchQueue.concurrentPerform(iterations: 30) { index in
                let region = index.isMultiple(of: 2) ? full : CGRect(x: 1, y: 1, width: -1, height: -1)
                _ = copy.palette(in: region, viewport: viewport)
            }
        }.value
        XCTAssertEqual(copy.palette(in: CGRect(x: -1, y: -1, width: 3, height: 3), viewport: viewport), expected)
        XCTAssertEqual(snapshot.paletteCache.calculationCount, 1)
        XCTAssertEqual(snapshot.paletteCache.cachedPaletteCount, 1)
        XCTAssertEqual(snapshot, copy)
        XCTAssertEqual(snapshot.identity, copy.identity)
        // Accessibility uses a geometry-independent constant rather than
        // polluting or accidentally retrieving the normal artwork palette.
        XCTAssertEqual(snapshot.palette(in: full, viewport: viewport, increasedContrast: true), .opaqueDark)
        XCTAssertEqual(snapshot.palette(in: full, viewport: viewport, reduceTransparency: true), .opaqueDark)
        XCTAssertEqual(snapshot.paletteCache.calculationCount, 1)
    }

    func testBackgroundContrastPaletteCacheSeparatesGeometryAndEvictsLeastRecentlyUsedRegions() {
        let cache = BackgroundPaletteCache(capacity: 2)
        let snapshot = BackgroundContrastSnapshot(
            image: contrastImage(pixels: [.white, .white, .black, .black]), theme: nil, paletteCache: cache
        )
        let top = CGRect(x: 0, y: 0, width: 1, height: 0.4)
        let bottom = CGRect(x: 0, y: 0.6, width: 1, height: 0.4)
        let viewport = CGSize(width: 200, height: 200)
        let upper = snapshot.palette(in: top, viewport: viewport, imageOffsetY: 0)
        let lower = snapshot.palette(in: bottom, viewport: viewport, imageOffsetY: 0)
        XCTAssertFalse(upper.usesLightText)
        XCTAssertTrue(lower.usesLightText)
        _ = snapshot.palette(in: top, viewport: viewport, imageOffsetY: 0) // Keep top most recent.
        _ = snapshot.palette(in: top, viewport: CGSize(width: 400, height: 200), imageOffsetY: 0)
        XCTAssertEqual(cache.calculationCount, 3)
        XCTAssertEqual(cache.cachedPaletteCount, 2)
        _ = snapshot.palette(in: top, viewport: viewport, imageOffsetY: 0)
        XCTAssertEqual(cache.calculationCount, 3)
        _ = snapshot.palette(in: bottom, viewport: viewport, imageOffsetY: 0)
        XCTAssertEqual(cache.calculationCount, 4, "The least recently used lower region was evicted")
        _ = snapshot.palette(in: bottom, viewport: viewport, imageOffsetY: -16)
        XCTAssertEqual(cache.calculationCount, 5, "Artwork offset is part of the cache key")
        XCTAssertEqual(cache.cachedPaletteCount, 2)
        XCTAssertEqual(snapshot.palette(in: top, viewport: viewport, imageOffsetY: .nan), .fallback)
        XCTAssertEqual(cache.calculationCount, 5)
    }

    func testBackgroundContrastPalettePersistsAcrossSamplerInstancesAndInvalidatesChangedLayers() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("palettes", isDirectory: true)
        let imageURL = root.appendingPathComponent("image.png"), themeURL = root.appendingPathComponent("theme.png")
        let black = contrastImage(pixels: Array(repeating: .black, count: 4))
        let white = contrastImage(pixels: Array(repeating: .white, count: 4))
        try writeContrastPNG(black, to: imageURL)
        try writeContrastPNG(white, to: themeURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: themeURL.path)
        let firstSampler = BackgroundContrastSampler(paletteCacheDirectory: directory)
        let firstResult = await firstSampler.snapshot(imagePath: imageURL.path, themePath: themeURL.path)
        let first = try XCTUnwrap(firstResult)
        let region = CGRect(x: 0, y: 0, width: 1, height: 1), viewport = CGSize(width: 200, height: 200)
        let firstPalette = first.palette(in: region, viewport: viewport, imageOffsetY: 0)
        XCTAssertFalse(firstPalette.usesLightText)
        await first.paletteCache.flushPersistence()

        let reopenedSampler = BackgroundContrastSampler(paletteCacheDirectory: directory)
        let reopenedResult = await reopenedSampler.snapshot(imagePath: imageURL.path, themePath: themeURL.path)
        let reopened = try XCTUnwrap(reopenedResult)
        XCTAssertEqual(reopened.identity, first.identity)
        XCTAssertEqual(reopened.palette(in: region, viewport: viewport, imageOffsetY: 0), firstPalette)
        XCTAssertEqual(reopened.paletteCache.calculationCount, 0, "A new sampler restores the saved colors")

        try writeContrastPNG(black, to: themeURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: themeURL.path)
        let changedResult = await reopenedSampler.snapshot(imagePath: imageURL.path, themePath: themeURL.path)
        let changed = try XCTUnwrap(changedResult)
        XCTAssertNotEqual(changed.identity, first.identity)
        XCTAssertEqual(changed.paletteCache.cachedPaletteCount, 0)
        XCTAssertTrue(changed.palette(in: region, viewport: viewport, imageOffsetY: 0).usesLightText)
        await changed.paletteCache.flushPersistence()

        try writeContrastPNG(white, to: imageURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: imageURL.path)
        let newImageResult = await reopenedSampler.snapshot(imagePath: imageURL.path, themePath: themeURL.path)
        let newImage = try XCTUnwrap(newImageResult)
        XCTAssertNotEqual(newImage.identity, changed.identity, "Image changes invalidate saved colors even with an opaque Theme")
        XCTAssertEqual(newImage.paletteCache.cachedPaletteCount, 0)
    }

    func testBackgroundContrastPaletteDiskCacheRejectsCorruptAndOutdatedArchives() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = contrastImage(pixels: Array(repeating: .white, count: 4))
        let cache = BackgroundPaletteCache.restored(image: image, theme: nil, directory: directory)
        let snapshot = BackgroundContrastSnapshot(image: image, theme: nil, paletteCache: cache)
        let region = CGRect(x: 0, y: 0, width: 1, height: 1), viewport = CGSize(width: 200, height: 200)
        _ = snapshot.palette(in: region, viewport: viewport)
        await cache.flushPersistence()
        let file = directory.appendingPathComponent(snapshot.identity + ".json")
        let data = try Data(contentsOf: file)
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        archive["version"] = -1
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        XCTAssertEqual(BackgroundPaletteCache.restored(image: image, theme: nil, directory: directory).cachedPaletteCount, 0)
        try Data("not json".utf8).write(to: file)
        XCTAssertEqual(BackgroundPaletteCache.restored(image: image, theme: nil, directory: directory).cachedPaletteCount, 0)
        archive = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try XCTUnwrap(archive["entries"] as? [[String: Any]])
        var key = try XCTUnwrap(entries[0]["key"] as? [String: Any])
        key["viewportWidth"] = 0
        entries[0]["key"] = key
        archive["entries"] = entries
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        XCTAssertEqual(BackgroundPaletteCache.restored(image: image, theme: nil, directory: directory).cachedPaletteCount, 0)
    }

    func testBackgroundContrastPaletteDiskCacheBoundsSavedBackgrounds() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<10 {
            let image = contrastImage(pixels: Array(repeating: .init(Double(index) / 10, 0.2, 0.3), count: 4))
            let cache = BackgroundPaletteCache.restored(image: image, theme: nil, directory: directory)
            let snapshot = BackgroundContrastSnapshot(image: image, theme: nil, paletteCache: cache)
            _ = snapshot.palette(in: CGRect(x: 0, y: 0, width: 1, height: 1), viewport: CGSize(width: 200, height: 200))
            await cache.flushPersistence()
        }
        let archives = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertEqual(archives.count, BackgroundPaletteCache.maximumBackgrounds)
    }
}
