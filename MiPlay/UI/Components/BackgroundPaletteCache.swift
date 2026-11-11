import Foundation
import CryptoKit
import CoreGraphics

/// Small, immutable-image palette results. The lock protects memoization only;
/// loading, encoding and writing the optional disk cache run on a utility queue.
nonisolated final class BackgroundPaletteCache: @unchecked Sendable {
    nonisolated struct Key: Hashable, Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        let viewportWidth: Double
        let viewportHeight: Double
        let imageOffsetY: Double

        init(region: CGRect, viewport: CGSize, imageOffsetY: CGFloat) {
            x = region.minX; y = region.minY
            width = region.width; height = region.height
            viewportWidth = viewport.width; viewportHeight = viewport.height
            self.imageOffsetY = imageOffsetY
        }

        var isValid: Bool {
            [x, y, width, height, viewportWidth, viewportHeight, imageOffsetY].allSatisfy(\.isFinite)
                && width > 0 && height > 0 && viewportWidth > 0 && viewportHeight > 0
                && x >= 0 && y >= 0 && x + width <= 1.000000001 && y + height <= 1.000000001
        }
    }

    nonisolated private struct Entry: Codable {
        let key: Key
        let palette: BackgroundContrastPalette
    }

    nonisolated private struct Archive: Codable {
        let version: Int
        let identity: String
        let entries: [Entry]
    }

    /// Increment whenever the sampling or contrast algorithm changes.
    static let algorithmVersion = 1
    static let maximumBackgrounds = 8
    static let maximumArchiveBytes = 1_048_576
    private static let ioQueue = DispatchQueue(label: "dev.miplay.background-palettes", qos: .utility)

    private let capacity: Int
    private let identity: String?
    private let fileURL: URL?
    private let lock = NSLock()
    private var values: [Key: BackgroundContrastPalette] = [:]
    private var recent: [Key] = []
    private var saveScheduled = false
    private var dirty = false
    private var computations = 0

    var contentIdentity: String? { identity }

    init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
        self.identity = nil
        self.fileURL = nil
    }

    private init(capacity: Int, identity: String, fileURL: URL) {
        self.capacity = max(1, capacity)
        self.identity = identity
        self.fileURL = fileURL
    }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiPlay/BackgroundPalettes", isDirectory: true)
    }

    /// Called while the sampler is decoding off the main actor, before the
    /// snapshot is exposed to views. No file reads occur from palette(in:).
    static func restored(image: BackgroundContrastImage, theme: BackgroundContrastImage?,
                         directory: URL, capacity: Int = 256) -> BackgroundPaletteCache {
        let identity = contentIdentity(image: image, theme: theme)
        let url = directory.appendingPathComponent(identity + ".json")
        let cache = BackgroundPaletteCache(capacity: capacity, identity: identity, fileURL: url)
        for entry in readEntries(at: url, identity: identity).suffix(cache.capacity) {
            cache.values[entry.key] = entry.palette
            cache.recent.removeAll { $0 == entry.key }
            cache.recent.append(entry.key)
        }
        return cache
    }

    private static func readEntries(at url: URL, identity: String) -> [Entry] {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= maximumArchiveBytes,
              let data = try? Data(contentsOf: url),
              let archive = try? JSONDecoder().decode(Archive.self, from: data),
              archive.version == algorithmVersion, archive.identity == identity else { return [] }
        return archive.entries.filter { $0.key.isValid && $0.palette.isValidCacheValue }
    }

    static func contentIdentity(image: BackgroundContrastImage, theme: BackgroundContrastImage?) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("MiPlay.BackgroundPalette.\(algorithmVersion)".utf8))
        for layer in [Optional(image), theme] {
            guard let layer else { hasher.update(data: Data([0])); continue }
            hasher.update(data: Data([1]))
            hasher.update(data: Data("\(layer.width)x\(layer.height):".utf8))
            hasher.update(data: Data(layer.rgba))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func palette(for key: Key, compute: () -> BackgroundContrastPalette) -> BackgroundContrastPalette {
        lock.lock()
        if let cached = values[key] {
            touch(key)
            lock.unlock()
            return cached
        }
        // Keep duplicate simultaneous requests from calculating the same 64
        // samples twice. Computation neither suspends nor re-enters this cache.
        let palette = compute()
        computations += 1
        values[key] = palette
        touch(key)
        while recent.count > capacity { values.removeValue(forKey: recent.removeFirst()) }
        dirty = true
        let shouldSchedule = fileURL != nil && !saveScheduled
        if shouldSchedule { saveScheduled = true }
        lock.unlock()
        if shouldSchedule {
            Self.ioQueue.asyncAfter(deadline: .now() + 0.5) { [self] in persistIfNeeded() }
        }
        return palette
    }

    var cachedPaletteCount: Int { lock.withLock { values.count } }
    var calculationCount: Int { lock.withLock { computations } }

    func flushPersistence() async {
        await withCheckedContinuation { continuation in
            Self.ioQueue.async { [self] in
                persistIfNeeded()
                continuation.resume()
            }
        }
    }

    private func touch(_ key: Key) {
        recent.removeAll { $0 == key }
        recent.append(key)
    }

    private func persistIfNeeded() {
        lock.lock()
        saveScheduled = false
        guard dirty, let identity, let fileURL else { lock.unlock(); return }
        dirty = false
        let entries = recent.compactMap { key in values[key].map { Entry(key: key, palette: $0) } }
        lock.unlock()
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Concurrent image requests can briefly own separate snapshots of
            // the same content. Preserve their disjoint regions when flushing.
            let newKeys = Set(entries.map(\.key))
            let prior = Self.readEntries(at: fileURL, identity: identity).filter { !newKeys.contains($0.key) }
            let combined = Array((prior + entries).suffix(capacity))
            let archive = Archive(version: Self.algorithmVersion, identity: identity, entries: combined)
            let data = try JSONEncoder().encode(archive)
            guard data.count <= Self.maximumArchiveBytes else { return }
            try data.write(to: fileURL, options: .atomic)
            Self.prune(directory: directory)
        } catch {
            // This is disposable presentation data. A cache failure must never
            // interrupt launch or replace the already computed colors.
        }
    }

    private static func prune(directory: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        let archives = files.compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "json", url.deletingPathExtension().lastPathComponent.count == 64,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (url, _) in archives.dropFirst(maximumBackgrounds) { try? FileManager.default.removeItem(at: url) }
    }
}

private extension BackgroundContrastPalette {
    nonisolated var isValidCacheValue: Bool {
        let colors = [foreground, secondaryForeground, tint, outline, shadow]
        return colors.allSatisfy { color in
            [color.red, color.green, color.blue].allSatisfy { $0.isFinite && (0...1).contains($0) }
        } && [tintOpacity, shadowOpacity].allSatisfy { $0.isFinite && (0...1).contains($0) }
            && [representativeContrast, minimumContrast].allSatisfy { $0.isFinite && (1...21.00001).contains($0) }
    }
}
