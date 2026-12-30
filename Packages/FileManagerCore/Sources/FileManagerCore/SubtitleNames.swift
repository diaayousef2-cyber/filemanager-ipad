import Foundation

/// Which files beside a video or a song hold its subtitles or lyrics, by their names:
/// `Film.srt`, `Film.en.srt`, `Film (Arabic).ass`, `Song.lrc` — but not `Film 2.srt` for `Film.mp4`.
public enum SubtitleNames {
    private static let flags: Set<String> = ["forced", "sdh", "cc", "hi", "full", "sub", "subs", "subtitle", "subtitles", "lyrics", "signs", "songs", "default", "commentary"]
    private static let languages: Set<String> = {
        let english = Locale(identifier: "en")
        var names: Set<String> = []
        for code in ["ar", "bg", "bn", "ca", "cs", "da", "de", "el", "en", "es", "et", "fa", "fi", "fr", "he", "hi", "hr", "hu", "id", "is", "it", "ja", "ko", "lt", "lv", "ms", "nl", "no", "pl", "pt", "ro", "ru", "sk", "sl", "sr", "sv", "ta", "te", "th", "tl", "tr", "uk", "ur", "vi", "zh"] {
            if let name = english.localizedString(forLanguageCode: code)?.lowercased() { names.insert(name) }
        }
        return names
    }()
    private static let separators = CharacterSet(charactersIn: " ._-()[]")

    private static func split(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), name[name.index(after: dot)...].lowercased())
    }

    /// What a name says beyond the media's own ("en", "Arabic"), or nil when it belongs to something else.
    private static func extra(_ stem: String, media: String) -> String? {
        let low = stem.lowercased(), base = media.lowercased()
        guard low.hasPrefix(base) else { return nil }
        let rest = String(low.dropFirst(base.count))
        guard let first = rest.unicodeScalars.first else { return "" }
        guard separators.contains(first) else { return nil }
        let words = rest.components(separatedBy: separators).filter { !$0.isEmpty }
        guard let word = words.first else { return "" }
        // "Film 2" and "Film.2" are other films.
        if word.allSatisfy(\.isNumber) { return nil }
        // After a plain space any other title could go on ("Film Noir"): only a language or a note counts.
        if first == " ", rest.dropFirst().first.map({ !"([-".contains($0) }) ?? false,
           !words.allSatisfy({ flags.contains($0) || languages.contains($0) || (2...3).contains($0.count) && $0.allSatisfy(\.isLetter) }) { return nil }
        return words.joined(separator: " ")
    }

    /// The likeliest first: the media's own name, then by name. `whole`: everything in the folder belongs
    /// to the media (a saved stream). Lyrics (`lrc`) belong to sound only.
    public static func matching(_ names: [String], media: String, lyrics: Bool, whole: Bool = false, limit: Int = 32) -> [String] {
        let base = split(media).stem
        var found: [(name: String, exact: Bool)] = []
        for name in names {
            let parts = split(name)
            guard let format = SubtitleFormat.from(extension: parts.ext), format != .lrc || lyrics, name != media else { continue }
            if let more = extra(parts.stem, media: base) { found.append((name, more.isEmpty)) } else if whole { found.append((name, false)) }
        }
        found.sort { $0.exact != $1.exact ? $0.exact : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return found.prefix(max(0, limit)).map(\.name)
    }

    /// "English · SRT", or the file's name where it says no more than the media's.
    public static func title(_ name: String, media: String, locale: Locale = .current) -> String {
        let parts = split(name), kind = " · " + parts.ext.uppercased()
        guard let more = extra(parts.stem, media: split(media).stem), !more.isEmpty else { return parts.stem + kind }
        let words = more.split(separator: " ").map { word -> String in
            let text = String(word)
            if (2...3).contains(text.count), !flags.contains(text), let language = locale.localizedString(forLanguageCode: text), language.lowercased() != text { return language.capitalized(with: locale) }
            return flags.contains(text) && text.count <= 3 ? text.uppercased() : text.capitalized(with: locale)
        }
        return words.joined(separator: " ") + kind
    }
}
