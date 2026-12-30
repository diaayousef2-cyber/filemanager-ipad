import SwiftUI
import UIKit

/// How texts look on the screen. The same for every file and nothing of it is written into one.
struct TextLook: Codable, Equatable {
    enum Page: String, Codable, CaseIterable { case system, white, paper, sage, gray, night }
    enum Ink: String, Codable, CaseIterable { case automatic, graphite, blue, teal, green, orange, red, pink, purple }
    enum Direction: String, Codable, CaseIterable { case automatic, left, right }
    enum Alignment: String, Codable, CaseIterable { case natural, left, center, right, justified }

    static let sizes: ClosedRange<Double> = 9...72
    /// In points at the system's usual text size; the size chosen in Settings scales it.
    var size = 17.0
    var font = TextFont.mono
    var ink = Ink.automatic
    var page = Page.system
    /// Extra room between lines, as a part of the text's size.
    var spacing = 0.15
    var direction = Direction.automatic
    var alignment = Alignment.natural
    var wraps = true
    var numbers = false
    var corrects = true
    var smart = true

    mutating func step(_ larger: Bool) {
        let step = size < 20 ? 1.0 : size < 36 ? 2 : 4
        size = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, (size + (larger ? step : -step)).rounded()))
    }

    init() {}
    /// A choice that is missing or unknown is the usual one; the others stay.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self), usual = TextLook()
        func read<T: Decodable>(_ key: CodingKeys, _ usual: T) -> T { (try? values.decodeIfPresent(T.self, forKey: key)) ?? usual }
        size = min(Self.sizes.upperBound, max(Self.sizes.lowerBound, read(.size, usual.size))); font = read(.font, usual.font)
        ink = read(.ink, usual.ink); page = read(.page, usual.page)
        spacing = min(2, max(0, read(.spacing, usual.spacing))); direction = read(.direction, usual.direction); alignment = read(.alignment, usual.alignment)
        wraps = read(.wraps, usual.wraps); numbers = read(.numbers, usual.numbers); corrects = read(.corrects, usual.corrects); smart = read(.smart, usual.smart)
    }
}

/// The chosen look, for all windows.
@MainActor @Observable final class TextLookStore {
    static let shared = TextLookStore(defaults: .standard)
    static let key = "textLook"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var saving: Task<Void, Never>?
    var look: TextLook { didSet { if look != oldValue { save() } } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        look = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(TextLook.self, from: $0) } ?? TextLook()
    }
    /// Once when a slider or a pinch has come to rest.
    private func save() {
        saving?.cancel()
        saving = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, let data = try? JSONEncoder().encode(self.look) else { return }
            self.defaults.set(data, forKey: Self.key)
        }
    }
}

/// A font of the system by its family. Letters it does not have, Arabic ones in most, come from the system's own.
struct TextFont: Codable, Hashable, Identifiable {
    let id: String
    static let system = TextFont(id: "system"), serif = TextFont(id: "serif"), rounded = TextFont(id: "rounded"), mono = TextFont(id: "mono")
    private static let latin = ["Georgia", "Palatino", "Avenir Next", "Helvetica Neue", "Verdana", "Menlo", "Courier New", "American Typewriter"]
    private static let arabic = ["Geeza Pro", "Damascus", "Al Nile", "Baghdad", "Farah", "Noto Nastaliq Urdu"]
    /// Only those this iPad has.
    @MainActor static let general = [mono, system, serif, rounded] + latin.filter(exists).map(TextFont.init)
    @MainActor static let forArabic = arabic.filter(exists).map(TextFont.init)
    private static func exists(_ family: String) -> Bool { !UIFont.fontNames(forFamilyName: family).isEmpty }

    var title: String { switch self { case .system: "System"; case .serif: "Serif"; case .rounded: "Rounded"; case .mono: "Monospaced"; default: id } }
    func font(_ size: CGFloat) -> UIFont {
        let plain = UIFont.systemFont(ofSize: size)
        func design(_ design: UIFontDescriptor.SystemDesign) -> UIFont { plain.fontDescriptor.withDesign(design).map { UIFont(descriptor: $0, size: size) } ?? plain }
        switch self {
        case .system: return plain
        case .serif: return design(.serif)
        case .rounded: return design(.rounded)
        case .mono: return .monospacedSystemFont(ofSize: size, weight: .regular)
        default: return Self.exists(id) ? UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: id]), size: size) : plain
        }
    }
    init(id: String) { self.id = id }
    init(from decoder: any Decoder) throws { id = try decoder.singleValueContainer().decode(String.self) }
    func encode(to encoder: any Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(id) }
}

extension TextLook.Page {
    var title: String { switch self { case .system: "As the App"; case .white: "White"; case .paper: "Paper"; case .sage: "Sage"; case .gray: "Dark Gray"; case .night: "Black" } }
    /// Nil: the app's own page.
    var color: UIColor? {
        switch self {
        case .system: nil
        case .white: UIColor(rgb: 0xFFFFFF)
        case .paper: UIColor(rgb: 0xFAF3E3)
        case .sage: UIColor(rgb: 0xEAF2E6)
        case .gray: UIColor(rgb: 0x25272B)
        case .night: UIColor(rgb: 0x000000)
        }
    }
    /// Inks, cursor and keyboard go with the page and not with the app.
    var style: UIUserInterfaceStyle { switch self { case .system: .unspecified; case .white, .paper, .sage: .light; case .gray, .night: .dark } }
}
extension TextLook.Ink {
    var title: String { rawValue.capitalized }
    var color: UIColor {
        switch self {
        case .automatic: .label
        case .graphite: Design.Palette.graphite.uiColor
        case .blue: Design.Palette.blue.uiColor
        case .teal: Design.Palette.teal.uiColor
        case .green: Design.Palette.green.uiColor
        case .orange: Design.Palette.orange.uiColor
        case .red: Design.Palette.red.uiColor
        case .pink: Design.Palette.pink.uiColor
        case .purple: Design.Palette.purple.uiColor
        }
    }
}
extension TextLook.Direction {
    var title: String { switch self { case .automatic: "Automatic"; case .left: "Left to Right"; case .right: "Right to Left" } }
    var symbol: String { switch self { case .automatic: "arrow.left.arrow.right"; case .left: "arrow.right"; case .right: "arrow.left" } }
}
extension TextLook.Alignment {
    var title: String { switch self { case .natural: "By Language"; case .left: "Left"; case .center: "Center"; case .right: "Right"; case .justified: "Justified" } }
    var symbol: String { switch self { case .natural: "globe"; case .left: "text.alignleft"; case .center: "text.aligncenter"; case .right: "text.alignright"; case .justified: "text.justify" } }
}

/// A look as attributes for text. Fonts and paragraph styles are never changed once made, so any thread may read them.
final class TextStyle: @unchecked Sendable {
    let font: UIFont, ink: UIColor
    private let left: NSParagraphStyle, right: NSParagraphStyle
    let look: TextLook

    @MainActor init(_ look: TextLook) {
        self.look = look
        font = look.font.font(UIFontMetrics(forTextStyle: .body).scaledValue(for: look.size)); ink = look.ink.color
        let font = font
        func paragraph(_ way: NSWritingDirection) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.baseWritingDirection = way
            // Named outright: "natural" may go by the language of the app instead of the paragraph's.
            style.alignment = switch look.alignment { case .natural: way == .rightToLeft ? .right : .left; case .left: .left; case .center: .center; case .right: .right; case .justified: .justified }
            // Between the lines and never a fixed height, which would cut Arabic marks and tall letters.
            style.lineSpacing = (font.pointSize * look.spacing).rounded()
            style.tabStops = []; style.defaultTabInterval = max(16, (" " as NSString).size(withAttributes: [.font: font]).width * 4)
            style.lineBreakMode = .byWordWrapping
            return style.copy() as! NSParagraphStyle
        }
        left = paragraph(.leftToRight); right = paragraph(.rightToLeft)
    }
    func paragraph(rightward: Bool) -> NSParagraphStyle { rightward ? right : left }
    func attributes(rightward: Bool) -> [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph(rightward: rightward)] }
    /// The whole text in this look; `runs` read from right to left.
    func dress(_ text: NSMutableAttributedString, right runs: [NSRange]) {
        text.setAttributes(attributes(rightward: look.direction == .right), range: NSRange(location: 0, length: text.length))
        guard look.direction == .automatic else { return }
        for run in runs { text.addAttribute(.paragraphStyle, value: right, range: run) }
    }
}

/// A text made ready for the screen away from the main thread; handed over once.
final class DressedText: @unchecked Sendable {
    let text: NSMutableAttributedString, outline: TextOutline, look: TextLook
    init(_ string: String, _ style: TextStyle) {
        look = style.look; outline = TextOutline(string); text = NSMutableAttributedString(string: string)
        style.dress(text, right: outline.right)
    }
}
