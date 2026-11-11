import Foundation
import ImageIO
import SwiftUI

/// sRGB values stay independent of SwiftUI so sampling and contrast calculations
/// can run off the main actor. Contrast uses linear-light relative luminance.
nonisolated struct BackgroundContrastRGB: Sendable, Equatable, Codable {
    let red: Double
    let green: Double
    let blue: Double

    init(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
    }

    static let black = Self(0, 0, 0)
    static let white = Self(1, 1, 1)

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    var luminance: Double {
        func linear(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func mixed(with other: Self, amount: Double) -> Self {
        let amount = min(1, max(0, amount))
        return Self(red + (other.red - red) * amount,
                    green + (other.green - green) * amount,
                    blue + (other.blue - blue) * amount)
    }

    func contrast(against other: Self) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

/// The estimated surface is the sampled still plus a deliberately light tint.
/// Native glass refraction and a moving video cannot be guaranteed pixel-for-
/// pixel; mixed light/dark regions request a stronger opposing text outline.
nonisolated struct BackgroundContrastPalette: Sendable, Equatable, Codable {
    let foreground: BackgroundContrastRGB
    let secondaryForeground: BackgroundContrastRGB
    let tint: BackgroundContrastRGB
    let tintOpacity: Double
    let outline: BackgroundContrastRGB
    let shadow: BackgroundContrastRGB
    let shadowOpacity: Double
    let usesLightText: Bool
    let requiresStrongOutline: Bool
    let representativeContrast: Double
    let minimumContrast: Double

    static let fallback = Self(
        foreground: .white, secondaryForeground: .init(0.92, 0.92, 0.92),
        tint: .black, tintOpacity: 0.18, outline: .black, shadow: .black,
        shadowOpacity: 0.75, usesLightText: true, requiresStrongOutline: true,
        representativeContrast: 21, minimumContrast: 1
    )

    static var opaqueDark: Self {
        let surface = BackgroundContrastRGB(0.08, 0.08, 0.08)
        let secondary = BackgroundContrastRGB(0.92, 0.92, 0.92)
        let ratio = secondary.contrast(against: surface)
        return Self(foreground: .white, secondaryForeground: secondary,
                    tint: surface, tintOpacity: 1, outline: .white, shadow: .black,
                    shadowOpacity: 0, usesLightText: true, requiresStrongOutline: false,
                    representativeContrast: ratio, minimumContrast: ratio)
    }
}

/// Premultiplied RGBA thumbnail, with rows in image coordinates (top to bottom).
nonisolated struct BackgroundContrastImage: Sendable, Equatable {
    let width: Int
    let height: Int
    let rgba: [UInt8]

    init(width: Int, height: Int, rgba: [UInt8]) {
        precondition(width > 0 && height > 0 && rgba.count == width * height * 4)
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    func composited(at point: CGPoint, viewport: CGSize, offsetY: CGFloat,
                    over background: BackgroundContrastRGB) -> BackgroundContrastRGB {
        let scale = max(viewport.width / CGFloat(width), viewport.height / CGFloat(height))
        let renderedWidth = CGFloat(width) * scale, renderedHeight = CGFloat(height) * scale
        let x = (point.x - (viewport.width - renderedWidth) / 2) / renderedWidth
        let y = (point.y - (viewport.height - renderedHeight) / 2 - offsetY) / renderedHeight
        guard x >= 0, y >= 0, x < 1, y < 1 else { return background }
        let index = (min(height - 1, Int(y * CGFloat(height))) * width
                     + min(width - 1, Int(x * CGFloat(width)))) * 4
        let alpha = Double(rgba[index + 3]) / 255
        return BackgroundContrastRGB(
            Double(rgba[index]) / 255 + background.red * (1 - alpha),
            Double(rgba[index + 1]) / 255 + background.green * (1 - alpha),
            Double(rgba[index + 2]) / 255 + background.blue * (1 - alpha)
        )
    }
}

nonisolated struct BackgroundContrastSnapshot: Sendable, Equatable {
    let image: BackgroundContrastImage
    let theme: BackgroundContrastImage?
    let paletteCache: BackgroundPaletteCache
    /// Stable across launches; changes when either sampled layer or the
    /// contrast algorithm changes, independently of a file's path.
    let identity: String

    init(image: BackgroundContrastImage, theme: BackgroundContrastImage?,
         paletteCache: BackgroundPaletteCache = BackgroundPaletteCache()) {
        self.image = image
        self.theme = theme
        self.paletteCache = paletteCache
        self.identity = paletteCache.contentIdentity
            ?? BackgroundPaletteCache.contentIdentity(image: image, theme: theme)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.image == rhs.image && lhs.theme == rhs.theme
    }

    /// `region` is relative to the actual background canvas, not to the source
    /// image. Each layer uses the same aspect-fill and -16 pt shift as
    /// BackgroundScene; a transparent Theme is composited before analysis.
    func palette(in region: CGRect, viewport: CGSize, imageOffsetY: CGFloat = -16,
                 increasedContrast: Bool = false,
                 reduceTransparency: Bool = false) -> BackgroundContrastPalette {
        if increasedContrast || reduceTransparency { return .opaqueDark }
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0,
              imageOffsetY.isFinite,
              region.origin.x.isFinite, region.origin.y.isFinite,
              region.width.isFinite, region.height.isFinite else { return .fallback }
        let region = region.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !region.isNull, !region.isEmpty else { return .fallback }

        let key = BackgroundPaletteCache.Key(region: region, viewport: viewport, imageOffsetY: imageOffsetY)
        return paletteCache.palette(for: key) {
            sampledPalette(in: region, viewport: viewport, imageOffsetY: imageOffsetY)
        }
    }

    private func sampledPalette(in region: CGRect, viewport: CGSize, imageOffsetY: CGFloat) -> BackgroundContrastPalette {
        var samples: [BackgroundContrastRGB] = []
        samples.reserveCapacity(64)
        for row in 0..<8 {
            for column in 0..<8 {
                let point = CGPoint(
                    x: (region.minX + region.width * (CGFloat(column) + 0.5) / 8) * viewport.width,
                    y: (region.minY + region.height * (CGFloat(row) + 0.5) / 8) * viewport.height
                )
                let base = image.composited(at: point, viewport: viewport, offsetY: imageOffsetY, over: .black)
                samples.append(theme?.composited(at: point, viewport: viewport, offsetY: imageOffsetY, over: base) ?? base)
            }
        }

        // Trim isolated highlights/shadows when choosing the representative hue.
        // Keep all samples for the low-contrast warning so fine busy detail is
        // never hidden by this robust averaging step.
        let sorted = samples.sorted { $0.luminance < $1.luminance }
        let middle = sorted.dropFirst(6).dropLast(6)
        let count = Double(middle.count)
        let representative = BackgroundContrastRGB(
            middle.reduce(0) { $0 + $1.red } / count,
            middle.reduce(0) { $0 + $1.green } / count,
            middle.reduce(0) { $0 + $1.blue } / count
        )
        let light = candidate(light: true, representative: representative, samples: samples)
        let dark = candidate(light: false, representative: representative, samples: samples)
        if light.representativeContrast < 4.5 { return dark }
        if dark.representativeContrast < 4.5 { return light }
        // Prefer the candidate with the best local worst-case contrast. Close
        // results keep the launcher's familiar light ink instead of switching
        // polarity for tiny changes to the sampled region.
        return dark.minimumContrast > light.minimumContrast * 1.08 ? dark : light
    }

    private func candidate(light: Bool, representative: BackgroundContrastRGB,
                           samples: [BackgroundContrastRGB]) -> BackgroundContrastPalette {
        let tint: BackgroundContrastRGB = light ? .black : .white
        let opacity = light ? 0.18 : 0.12
        let surface = representative.mixed(with: tint, amount: opacity)
        let pole: BackgroundContrastRGB = light ? .white : .black
        let foreground = corrected(representative.mixed(with: pole, amount: 0.92),
                                   toward: pole, on: surface)
        let secondary = corrected(representative.mixed(with: pole, amount: 0.82),
                                  toward: pole, on: surface)
        let representativeRatio = min(foreground.contrast(against: surface), secondary.contrast(against: surface))
        let minimumRatio = samples.map { sample in
            let tinted = sample.mixed(with: tint, amount: opacity)
            return min(foreground.contrast(against: tinted), secondary.contrast(against: tinted))
        }.min() ?? representativeRatio
        let strongOutline = minimumRatio < 4.5
        return BackgroundContrastPalette(
            foreground: foreground, secondaryForeground: secondary,
            tint: tint, tintOpacity: opacity,
            outline: light ? .black : .white, shadow: light ? .black : .white,
            shadowOpacity: strongOutline ? 0.85 : 0.4,
            usesLightText: light, requiresStrongOutline: strongOutline,
            representativeContrast: representativeRatio, minimumContrast: minimumRatio
        )
    }

    private func corrected(_ ink: BackgroundContrastRGB, toward pole: BackgroundContrastRGB,
                           on surface: BackgroundContrastRGB) -> BackgroundContrastRGB {
        guard ink.contrast(against: surface) < 4.5 else { return ink }
        guard pole.contrast(against: surface) >= 4.5 else { return pole }
        var lower = 0.0, upper = 1.0
        for _ in 0..<16 {
            let middle = (lower + upper) / 2
            if ink.mixed(with: pole, amount: middle).contrast(against: surface) >= 4.5 { upper = middle }
            else { lower = middle }
        }
        return ink.mixed(with: pole, amount: upper)
    }
}

/// Decodes at most a 192 px thumbnail per image, not the full wallpaper. Cache
/// keys include file version metadata and are bounded independently of history
/// retention. Callers still guard their own selected-background generation.
actor BackgroundContrastSampler {
    static let shared = BackgroundContrastSampler(paletteCacheDirectory: BackgroundPaletteCache.defaultDirectory)

    nonisolated private struct FileVersion: Hashable, Sendable {
        let path: String
        let size: Int
        let modified: Date
    }
    nonisolated private struct Key: Hashable, Sendable {
        let image: FileVersion
        let theme: FileVersion?
    }
    private let capacity: Int
    private let paletteCacheDirectory: URL?
    private var snapshots: [Key: BackgroundContrastSnapshot] = [:]
    private var recent: [Key] = []
    var cachedSnapshotCount: Int { snapshots.count }

    init(capacity: Int = 8, paletteCacheDirectory: URL? = nil) {
        self.capacity = max(1, capacity)
        self.paletteCacheDirectory = paletteCacheDirectory
    }

    func snapshot(imagePath: String, themePath: String? = nil) async -> BackgroundContrastSnapshot? {
        guard !Task.isCancelled else { return nil }
        do {
            let key = try await Self.runDetached {
                Key(image: try Self.version(at: imagePath),
                    theme: themePath.flatMap { try? Self.version(at: $0) })
            }
            try Task.checkCancellation()
            if let cached = snapshots[key] {
                touch(key)
                return cached
            }
            let paletteCacheDirectory = self.paletteCacheDirectory
            let decoded = try await Self.runDetached {
                let image = try Self.decode(at: key.image.path)
                let theme = key.theme.flatMap { try? Self.decode(at: $0.path) }
                try Task.checkCancellation()
                let cache = paletteCacheDirectory.map {
                    BackgroundPaletteCache.restored(image: image, theme: theme, directory: $0)
                } ?? BackgroundPaletteCache()
                return BackgroundContrastSnapshot(image: image, theme: theme, paletteCache: cache)
            }
            try Task.checkCancellation()
            snapshots[key] = decoded
            touch(key)
            while recent.count > capacity { snapshots.removeValue(forKey: recent.removeFirst()) }
            return decoded
        } catch { return nil }
    }

    private func touch(_ key: Key) {
        recent.removeAll { $0 == key }
        recent.append(key)
    }

    nonisolated private static func version(at path: String) throws -> FileVersion {
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize,
              let modified = values.contentModificationDate else { throw CocoaError(.fileReadCorruptFile) }
        return FileVersion(path: url.path, size: size, modified: modified)
    }

    nonisolated private static func decode(at path: String) throws -> BackgroundContrastImage {
        try Task.checkCancellation()
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, options as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 192,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drew = bytes.withUnsafeMutableBytes { storage -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: storage.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                            | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { throw CocoaError(.fileReadCorruptFile) }
        return BackgroundContrastImage(width: width, height: height, rgba: bytes)
    }

    nonisolated private static func runDetached<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let task = Task.detached(priority: .utility) { try operation() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
