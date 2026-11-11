import Foundation

nonisolated struct BackgroundContrastMediaKey: Hashable, Sendable {
    let image: String
    let theme: String?

    init?(_ media: BackgroundMedia?) {
        guard let media, !media.imagePath.isEmpty else { return nil }
        image = media.imagePath
        theme = media.themePath.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func preloadOrder(selected: BackgroundMedia?, available: [BackgroundMedia]) -> [Self] {
        let selectedKey = Self(selected)
        let sorted = available.compactMap { Self($0) }.sorted {
            ($0.image, $0.theme ?? "") < ($1.image, $1.theme ?? "")
        }
        var seen = Set<Self>()
        return ([selectedKey].compactMap { $0 } + sorted).filter { seen.insert($0).inserted }
    }
}

/// Keep decoded snapshots for all nearby game choices, so a selection change
/// does not replace known ink with fallback white while an actor responds.
nonisolated struct BackgroundContrastLibrary {
    private let capacity: Int
    private var snapshots: [BackgroundContrastMediaKey: BackgroundContrastSnapshot] = [:]
    private var recent: [BackgroundContrastMediaKey] = []
    var count: Int { snapshots.count }

    init(capacity: Int = 8) { self.capacity = max(1, capacity) }

    func snapshot(for key: BackgroundContrastMediaKey) -> BackgroundContrastSnapshot? { snapshots[key] }

    mutating func insert(_ snapshot: BackgroundContrastSnapshot, for key: BackgroundContrastMediaKey) {
        snapshots[key] = snapshot
        recent.removeAll { $0 == key }
        recent.append(key)
        while recent.count > capacity { snapshots.removeValue(forKey: recent.removeFirst()) }
    }

    mutating func remove(_ key: BackgroundContrastMediaKey) {
        snapshots.removeValue(forKey: key)
        recent.removeAll { $0 == key }
    }
}
