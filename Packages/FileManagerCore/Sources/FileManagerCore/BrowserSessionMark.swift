import Foundation

/// What a browsing session is known by in the bars: the first letter of its name, or a symbol or emoji chosen for it.
public enum BrowserSessionMark: Equatable, Sendable {
    /// `number`: its place among the sessions with the same letter; nil when it is the only one.
    case letter(String, number: Int?)
    case symbol(String)
    case emoji(String)

    /// The session there is from the start shows a person until something is chosen for it.
    public static let first = "Everyday", standard = BrowserSessionMark.symbol("person.crop.circle.fill")
    /// Stored where a letter was chosen on purpose.
    public static let letterChosen = "letter"
    /// As stored with the session; nil: the letter.
    public var stored: String? {
        switch self {
        case .letter: nil
        case .symbol(let name): "symbol:" + name
        case .emoji(let text): "emoji:" + text
        }
    }
    /// What was chosen; nil for the letter, and for anything that is neither.
    public static func chosen(_ stored: String?) -> BrowserSessionMark? {
        guard let stored else { return nil }
        if stored.hasPrefix("symbol:") {
            let name = String(stored.dropFirst(7))
            return name.isEmpty || name.count > 60 ? nil : .symbol(name)
        }
        if stored.hasPrefix("emoji:") { return emoji(in: String(stored.dropFirst(6))).map { .emoji($0) } }
        return nil
    }

    /// The first letter or digit of a name, without vowel signs; a name of emojis alone shows its first.
    public static func letter(of name: String) -> String {
        let first = name.first { character in character.isNumber && !isEmoji(character) || character.isLetter && character != "\u{0640}" }
        guard let first else { return emoji(in: name) ?? name.first { !$0.isWhitespace }.map(String.init) ?? "?" }
        // Harakat and the like say nothing on a sign; hamza and madda are written into their letter.
        let bare = String(first).precomposedStringWithCanonicalMapping.unicodeScalars.filter { $0.properties.generalCategory != .nonspacingMark }
        let text = String(String.UnicodeScalarView(bare))
        return (text.isEmpty ? String(first) : text).uppercased()
    }

    /// The marks of all sessions, in their order. Only those that show a letter count as having the same one.
    public static func marks(_ sessions: [(name: String, stored: String?)]) -> [BrowserSessionMark] {
        let found = sessions.map { chosen($0.stored) ?? ($0.stored == nil && $0.name == first ? standard : .letter(letter(of: $0.name), number: nil)) }
        var counts: [String: Int] = [:], seen: [String: Int] = [:]
        for case .letter(let letter, _) in found { counts[letter, default: 0] += 1 }
        return found.map { mark in
            guard case .letter(let letter, _) = mark, counts[letter, default: 0] > 1 else { return mark }
            seen[letter, default: 0] += 1
            return .letter(letter, number: seen[letter])
        }
    }

    /// The last emoji of what was typed: a new one replaces the one before it.
    public static func emoji(in text: String) -> String? { text.last(where: isEmoji).map(String.init) }
    private static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }
        // Digits, # and * have the property too, but are pictures only with the sign that makes them so.
        return first.properties.isEmojiPresentation || first.properties.isEmoji && (scalars.contains { $0.value == 0xFE0F } || scalars.count > 1 && scalars.contains { $0.properties.isEmojiPresentation || $0.value == 0x200D })
    }
}
