import Foundation

/// Requested per-game renderer, applied when the next game session starts.
/// Synthesized RawRepresentable decoding rejects unknown stored values.
nonisolated public enum GraphicsBackend: String, Codable, Sendable, CaseIterable, Identifiable {
    case dxmt
    case gptk

    public static let defaultBackend: GraphicsBackend = .dxmt

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dxmt: return "DXMT"
        case .gptk: return "GPTK（D3DMetal）"
        }
    }
}
