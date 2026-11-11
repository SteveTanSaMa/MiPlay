/// Presentation order is independent of the installed library and selection.
nonisolated enum GameRailOrder {
    /// Retain known user choices once, then append newly supported games in
    /// catalog order. Invalid or retired identifiers never create empty slots.
    static func normalized(_ rawValues: [String], catalog: [GameType] = GameType.allCases) -> [GameType] {
        let available = Set(catalog)
        var seen = Set<GameType>()
        return (rawValues.compactMap(GameType.init(rawValue:)) + catalog).filter {
            available.contains($0) && seen.insert($0).inserted
        }
    }
}
