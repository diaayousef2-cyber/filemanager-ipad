import SwiftUI
import FileManagerCore

/// What everything in the app lies on, chosen in Settings > Appearance. This is the one place that decides: `Design.canvas`,
/// `.panel`, `.inset` and `PageBackground` follow it, and every screen uses those. Photos and films keep their own black.
enum AppBackground: String, CaseIterable, Identifiable, Sendable {
    case standard, black, gray, blue, teal, purple, rose
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: "Standard"
        case .black: "Pure Black"
        case .gray: "Dark Gray"
        case .blue: "Blue"
        case .teal: "Teal"
        case .purple: "Purple"
        case .rose: "Rose"
        }
    }
    /// Page, card, and what lies in a card. Text and every topic color keep at least 4.5:1 on the first two.
    struct Shades: @unchecked Sendable { let canvas: UIColor, panel: UIColor, inset: UIColor }
    var shades: Shades { Self.table[self] ?? Self.usual }

    /// Light falls on the page from above. The plain ones draw nothing but their color: on pure black the pixels stay off.
    var lit: Bool { self != .black && self != .gray }
    /// The color of that light; nil: the topic of the page.
    var light: Color? {
        switch self {
        case .standard, .black, .gray: nil
        case .blue: Design.Topic.text.color
        case .teal: Design.Topic.pictures.color
        case .purple: Design.Topic.videos.color
        case .rose: Design.Topic.music.color
        }
    }
    /// How strong the fine line around a card is in dark: on black it is what tells the card from the page.
    var edge: CGFloat { self == .black ? 0.17 : self == .gray ? 0.12 : 0.09 }

    private static let usual = Shades(canvas: .adaptive(light: 0xF2F3F9, dark: 0x0D0F16), panel: .adaptive(light: 0xFFFFFF, dark: 0x181B25), inset: .adaptive(light: 0xEBEDF5, dark: 0x222633))
    private static let table: [AppBackground: Shades] = [
        .standard: usual,
        .black: Shades(canvas: .adaptive(light: 0xFFFFFF, dark: 0x000000), panel: .adaptive(light: 0xF3F4F8, dark: 0x101216), inset: .adaptive(light: 0xE7E9F0, dark: 0x1D2026)),
        .gray: Shades(canvas: .adaptive(light: 0xECEDEF, dark: 0x17181B), panel: .adaptive(light: 0xFFFFFF, dark: 0x212326), inset: .adaptive(light: 0xF0F1F3, dark: 0x2D2F33)),
        .blue: Shades(canvas: .adaptive(light: 0xEBF2FB, dark: 0x0B1420), panel: .adaptive(light: 0xFFFFFF, dark: 0x142031), inset: .adaptive(light: 0xE6EEF9, dark: 0x1F2E42)),
        .teal: Shades(canvas: .adaptive(light: 0xEAF4F4, dark: 0x09171A), panel: .adaptive(light: 0xFFFFFF, dark: 0x122428), inset: .adaptive(light: 0xE3F0F1, dark: 0x1B343A)),
        .purple: Shades(canvas: .adaptive(light: 0xF3EEFA, dark: 0x14101F), panel: .adaptive(light: 0xFFFFFF, dark: 0x1F192F), inset: .adaptive(light: 0xEEE8F7, dark: 0x2D2542)),
        .rose: Shades(canvas: .adaptive(light: 0xFAEFF3, dark: 0x1B0E14), panel: .adaptive(light: 0xFFFFFF, dark: 0x28171F), inset: .adaptive(light: 0xF7E8ED, dark: 0x3B242E))]
}

extension Design {
    /// The colors of folders, as on a computer: clear and fresh, the front of the folder in exactly this color.
    static func color(_ tone: FolderTone) -> Color { Color(uiColor: tones[tone] ?? .systemGray) }
    private static let tones: [FolderTone: UIColor] = [
        .blue: .adaptive(light: 0x57A9DF, dark: 0x57A9DF), .yellow: .adaptive(light: 0xF5C04A, dark: 0xEFBC4B),
        .sky: .adaptive(light: 0x3F82E6, dark: 0x4A89E8), .lagoon: .adaptive(light: 0x2FB5B4, dark: 0x35AEAF),
        .sage: .adaptive(light: 0x58B965, dark: 0x55B163), .sand: .adaptive(light: 0xF39B3D, dark: 0xEC9740),
        .clay: .adaptive(light: 0xEC6A5A, dark: 0xE56A5C), .rose: .adaptive(light: 0xEE7FAE, dark: 0xE67BA9),
        .lavender: .adaptive(light: 0x9B7FE6, dark: 0x9A80E2), .slate: .adaptive(light: 0x8E99A8, dark: 0x7F8A99)]
}
