import AppKit
import SwiftUI

/// Dark values come from the Settings frames. The light appearance uses macOS surfaces and labels.
enum SettingsPalette {
    static let canvas = adaptive(0x222328, light: NSColor(white: 0.95, alpha: 1))
    static let card = adaptive(0x2B2D32, light: .controlBackgroundColor)
    static let divider = adaptive(0x393B41, light: .separatorColor)
    static let label = adaptive(0xDFDFDF, light: .labelColor)
    static let disabledSwitchLabel = adaptive(0x838384, light: .secondaryLabelColor)
    static let secondary = adaptive(0x9D9D9D, light: .secondaryLabelColor)
    static let link = adaptive(0x719AF4, light: .linkColor)
    static let control = adaptive(0x4B4B4C, light: NSColor.black.withAlphaComponent(0.09))
    private static let switchOn = adaptive(0x0A70F3, light: .systemBlue)
    private static let switchOff = adaptive(0x4B4B4C, light: NSColor.black.withAlphaComponent(0.35))
    static let disabledSwitchThumb = adaptive(0x969697, light: .systemGray)
    static let sidebarTop = adaptive(0x333640, light: NSColor(white: 0.95, alpha: 1))
    static let sidebarMiddle = adaptive(0x2E3139, light: NSColor(white: 0.93, alpha: 1))
    static let sidebarBottom = adaptive(0x2A2D34, light: NSColor(white: 0.91, alpha: 1))
    static let sidebarLabel = adaptive(0xB6BCC9, light: .labelColor)
    static let sidebarHeader = adaptive(0x949BA9, light: .secondaryLabelColor)
    static let selectedLabel = adaptive(0xBDD8FF, light: .labelColor)
    static let selection = adaptive(0x638DB5, light: .selectedContentBackgroundColor).opacity(0.28)

    static func switchTrack(isOn: Bool, isEnabled: Bool) -> Color {
        let track = isOn ? switchOn : switchOff
        return isEnabled ? track : track.opacity(isOn ? 0.42 : 0.5)
    }

    private static func adaptive(_ rgb: Int, light: NSColor) -> Color {
        let dark = NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}
