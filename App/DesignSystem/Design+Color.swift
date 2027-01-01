import SwiftUI
import FileManagerCore

extension Design {
    /// The accent the owner chose. Reading it in a view's body also redraws that view when it changes.
    static var accent: Color { Color(uiColor: uiAccent) }
    static var uiAccent: UIColor { AppearanceStore.shared.accent.uiColor }
    /// Text and symbols on a fill of `accent` or a status color.
    static let onAccent = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark && $0.accessibilityContrast == .high ? .black : .white })
    /// Supporting *words*, not disabled controls. Opaque on the app's light and dark panels,
    /// including the tinted backgrounds, so their readability doesn't depend on what's behind them.
    static let detailInk = Color(uiColor: Palette(light: 0x535B68, dark: 0xACB5C4, lightHigh: 0x343C49, darkHigh: 0xE1E6ED).uiColor)

    /// Behind everything, as the owner chose (`AppBackground`); a view that reads it follows. Pages lay their light on it (`pageBackground`).
    static var canvas: Color { Color(uiColor: uiCanvas) }
    /// Cards and rows on the canvas.
    static var panel: Color { Color(uiColor: uiPanel) }
    /// Something inside a panel: one shade deeper.
    static var inset: Color { Color(uiColor: uiInset) }
    static var uiCanvas: UIColor { AppearanceStore.shared.background.shades.canvas }
    static var uiPanel: UIColor { AppearanceStore.shared.background.shades.panel }
    static var uiInset: UIColor { AppearanceStore.shared.background.shades.inset }
    /// Quiet controls in content: chips, fields, tracks.
    static let fill = Color(uiColor: .tertiarySystemFill)
    static let hairline = Color(uiColor: .separator)
    /// The fine line around a card.
    static var border: Color {
        let edge = AppearanceStore.shared.background.edge
        return Color(uiColor: UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark, high = traits.accessibilityContrast == .high
            return dark ? UIColor.white.withAlphaComponent(high ? 0.5 : edge) : UIColor(rgb: 0x1C2340).withAlphaComponent(high ? 0.5 : 0.10)
        })
    }

    /// Status colors, readable as text on `canvas` and `panel` in light, dark and increased contrast.
    static let success = Color(uiColor: Palette.green.uiColor)
    static let warning = Color(uiColor: Palette.orange.uiColor)
    static let danger = Color(uiColor: Palette.red.uiColor)

    /// Every topic has one color, everywhere: a kind of file, a page of Settings, a tool.
    enum Topic: String, CaseIterable, Sendable {
        case accent, pictures, videos, music, documents, text, web, archives, downloads, tools, storage, security, calm
        var color: Color { self == .accent ? Design.accent : Color(uiColor: Self.colors[self] ?? .systemGray) }
        private static let colors: [Topic: UIColor] = [
            .pictures: Palette.teal.uiColor, .videos: Palette.purple.uiColor, .music: Palette.pink.uiColor, .documents: Palette.orange.uiColor,
            .text: Palette.blue.uiColor, .web: Palette.sky.uiColor, .archives: Palette.amber.uiColor, .downloads: Palette.green.uiColor,
            .tools: Palette.orange.uiColor, .storage: Palette.teal.uiColor, .security: Palette.indigo.uiColor, .calm: Palette.graphite.uiColor]
    }
    static func color(_ kind: FileKind) -> Color {
        switch kind {
        case .folder: return Color(uiColor: Palette.sky.uiColor)
        case .image: return Topic.pictures.color
        case .video: return Topic.videos.color
        case .audio: return Topic.music.color
        case .pdf: return Topic.documents.color
        case .text: return Topic.text.color
        case .html: return Topic.web.color
        case .archive: return Topic.archives.color
        case .document: return Topic.calm.color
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
        static let sky = Palette(light: 0x0B6E99, dark: 0x2E9ED1, lightHigh: 0x08526F, darkHigh: 0x6CC0E6)
        static let amber = Palette(light: 0x8A5A06, dark: 0xC98A1B, lightHigh: 0x664205, darkHigh: 0xE6AE4F)
        static let graphite = Palette(light: 0x5C6A7F, dark: 0x7C8CA4, lightHigh: 0x454F5F, darkHigh: 0xA3AEBF)
    }
}

extension UIColor {
    static func adaptive(light: UInt32, dark: UInt32) -> UIColor { UIColor { UIColor(rgb: $0.userInterfaceStyle == .dark ? dark : light) } }
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}
