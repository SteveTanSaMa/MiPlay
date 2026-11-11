import CoreGraphics

/// A drag edits a local draft. Only a drop inside the game rail commits it.
nonisolated struct GameRailDragSession: Equatable {
    static let slotSize: CGFloat = 64
    static let spacing: CGFloat = 12
    static let topInset: CGFloat = 10
    static let stride = slotSize + spacing

    let type: GameType
    let originalOrder: [GameType]
    let startIndex: Int
    private(set) var order: [GameType]
    private(set) var translation: CGSize = .zero

    init?(type: GameType, order: [GameType]) {
        let normalized = GameRailOrder.normalized(order.map(\.rawValue))
        guard let index = normalized.firstIndex(of: type) else { return nil }
        self.type = type
        self.originalOrder = normalized
        self.order = normalized
        self.startIndex = index
    }

    mutating func update(translation: CGSize) {
        guard translation.width.isFinite, translation.height.isFinite else { return }
        self.translation = translation
        let destination = min(CGFloat(order.count - 1), max(0,
            (CGFloat(startIndex) + translation.height / Self.stride).rounded()))
        order = originalOrder.filter { $0 != type }
        order.insert(type, at: Int(destination))
    }

    /// Compensate for the slot moving beneath the pointer when items swap.
    var offset: CGSize {
        let index = order.firstIndex(of: type) ?? startIndex
        return CGSize(width: translation.width,
                      height: translation.height + CGFloat(startIndex - index) * Self.stride)
    }

    func acceptsDrop(at point: CGPoint) -> Bool {
        let height = CGFloat(order.count) * Self.slotSize + CGFloat(order.count - 1) * Self.spacing
        // A small horizontal margin tolerates a natural mouse arc; the settings
        // button below the games is outside the reorder destination.
        return point.x.isFinite && point.y.isFinite
            && (-32...Self.slotSize + 32).contains(point.x)
            && (Self.topInset...Self.topInset + height).contains(point.y)
    }
}
