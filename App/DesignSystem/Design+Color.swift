import SwiftUI
import FileManagerCore

extension Design {
    /// The accent the owner chose. Reading it in a view's body also redraws that view when it changes.
    static var accent: Color { Color(uiColor: uiAccent) }
    static var uiAccent: UIColor { AppearanceStore.shared.accent.uiColor }
    /// Text and symbols on a fill of `accent` or a status color.
    static let onAccent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark && $0.accessibilityContrast == .high ? .black : .white })

    /// Behind everything.
    static let canvas = Color(uiColor: .systemGroupedBackground)
    /// Cards and rows on the canvas.
    static let panel = Color(uiColor: .secondarySystemGroupedBackground)
    /// Something inside a panel.
    static let inset = Color(uiColor: .tertiarySystemGroupedBackground)
    /// Quiet controls in content: chips, fields, tracks. `strong` for the pressed or selected state.
    static let fill = Color(uiColor: .tertiarySystemFill)
    static let strongFill = Color(uiColor: .secondarySystemFill)
    static let hairline = Color(uiColor: .separator)

    /// Status colors, readable as text on `canvas` and `panel` in light, dark and increased contrast.
    static let success = Color(uiColor: Palette.green.uiColor)
    static let warning = Color(uiColor: Palette.orange.uiColor)
    static let danger = Color(uiColor: Palette.red.uiColor)

    static func color(_ kind: FileKind) -> Color {
        switch kind {
        case .folder: return accent
        case .image: return .teal
        case .video: return .purple
        case .audio: return .pink
        case .pdf: return .orange
        case .text: return .blue
        case .html: return .cyan
        case .archive: return .brown
        case .document: return .slate
        }
    }

    /// One hue in the four appearances. Every value keeps at least 4.5:1 against the grouped backgrounds
    /// (7:1 with Increase Contrast) and carries `onAccent` on top.
    struct Palette: Sendable {
        let light: UInt32, dark: UInt32, lightHigh: UInt32, darkHigh: UInt32
        var uiColor: UIColor {
            UIColor { traits in
                let high = traits.accessibilityContrast == .high
                return UIColor(rgb: traits.userInterfaceStyle == .dark ? (high ? darkHigh : dark) : (high ? lightHigh : light))
            }
        }
        static let indigo = Palette(light: 0x5E57D8, dark: 0x827CF4, lightHigh: 0x3A32CF, darkHigh: 0xA9A4F8)
        static let blue = Palette(light: 0x0966D1, dark: 0x2A8BFA, lightHigh: 0x074D9D, darkHigh: 0x70B1FB)
        static let purple = Palette(light: 0x983BCE, dark: 0xBB64EE, lightHigh: 0x7428A0, darkHigh: 0xD196F3)
        static let pink = Palette(light: 0xCA1D5C, dark: 0xF54887, lightHigh: 0x981646, darkHigh: 0xF98BB3)
        static let red = Palette(light: 0xC82C21, dark: 0xF55246, lightHigh: 0x972119, darkHigh: 0xF99089)
        static let orange = Palette(light: 0xB14A05, dark: 0xE7620A, lightHigh: 0x853703, darkHigh: 0xF89553)
        static let green = Palette(light: 0x15793F, dark: 0x2E9E5D, lightHigh: 0x105B2F, darkHigh: 0x39C573)
        static let teal = Palette(light: 0x0B7482, dark: 0x2A98A7, lightHigh: 0x085761, darkHigh: 0x3CBDCE)
        static let graphite = Palette(light: 0x5C6A7F, dark: 0x7C8CA4, lightHigh: 0x454F5F, darkHigh: 0xA3AEBF)
    }
}

extension UIColor {
    fileprivate convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
extension Color { static let slate = Color(red: 0.42, green: 0.48, blue: 0.58) }
