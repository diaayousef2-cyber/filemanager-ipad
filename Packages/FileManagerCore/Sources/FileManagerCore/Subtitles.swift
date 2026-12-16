import Foundation

public struct SubtitleCue: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}

public enum SubtitleFormat: String, CaseIterable, Sendable {
    case srt, vtt, ass
    public static func from(extension ext: String) -> SubtitleFormat? {
        switch ext.lowercased() {
        case "srt": return .srt
        case "vtt", "webvtt": return .vtt
        case "ass", "ssa": return .ass
        default: return nil
        }
    }
}

/// External subtitles (SubRip, WebVTT, SubStation Alpha) parsed into plain-text cues.
/// Bounded and total: malformed input yields fewer cues, never a crash; markup is removed
/// so the app renders one consistent style.
public struct SubtitleTrack: Equatable, Sendable {
    public static let inputLimit = 8 * 1_048_576
    public static let cueLimit = 200_000
    public static let textLimit = 2_000
    /// Longest cue considered when looking backwards for overlapping cues.
    static let durationLimit = 3_600.0

    /// Sorted by start time (stable for equal starts).
    public let cues: [SubtitleCue]
    private let longest: Double

    public init(cues: [SubtitleCue]) {
        let valid = cues.filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.start <= TimeText.limit && !$0.text.isEmpty }
            .prefix(Self.cueLimit)
            .map { cue -> SubtitleCue in var cue = cue; cue.end = min(cue.end, cue.start + Self.durationLimit); return cue }
        self.cues = valid.enumerated().sorted { $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start }.map(\.element)
        longest = self.cues.reduce(0) { max($0, $1.end - $1.start) }
    }

    /// Text shown at `time`: every cue covering it, in start order, one per line.
    public func text(at time: Double) -> String? {
        guard time.isFinite, !cues.isEmpty else { return nil }
        // Last cue starting at or before `time`.
        var low = 0, high = cues.count
        while low < high { let mid = (low + high) / 2; if cues[mid].start <= time { low = mid + 1 } else { high = mid } }
        var index = low - 1, found: [String] = [], scanned = 0
        while index >= 0, cues[index].start >= time - longest, scanned < 256 {
            if cues[index].end > time { found.append(cues[index].text) }
            index -= 1; scanned += 1
        }
        return found.isEmpty ? nil : found.reversed().joined(separator: "\n")
    }

    /// Start of the next cue strictly after `time`, for "next line" navigation.
    public func nextStart(after time: Double) -> Double? {
        guard time.isFinite else { return nil }
        var low = 0, high = cues.count
        while low < high { let mid = (low + high) / 2; if cues[mid].start <= time { low = mid + 1 } else { high = mid } }
        return low < cues.count ? cues[low].start : nil
    }

    public static func parse(_ text: String, format: SubtitleFormat? = nil) throws -> SubtitleTrack {
        guard text.utf8.count <= inputLimit else { throw FMError.tooLarge }
        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        let chosen = format ?? detect(normalized)
        let cues: [SubtitleCue]
        switch chosen {
        case .ass: cues = parseASS(normalized)
        case .srt, .vtt: cues = parseBlocks(normalized, vtt: chosen == .vtt)
        }
        return SubtitleTrack(cues: cues)
    }

    static func detect(_ text: String) -> SubtitleFormat {
        let head = text.prefix(4096)
        if head.hasPrefix("WEBVTT") { return .vtt }
        if head.contains("[Script Info]") || head.contains("[Events]") || head.contains("[V4+ Styles]") || head.contains("[V4 Styles]") { return .ass }
        return .srt
    }

    // MARK: SubRip and WebVTT

    static func parseBlocks(_ text: String, vtt: Bool) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var timing: (Double, Double)?, lines: [String] = [], skipping = false
        func flush() {
            if let (start, end) = timing {
                let body = clean(lines.joined(separator: "\n"), vtt: vtt)
                if !body.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: body)) }
            }
            timing = nil; lines = []
        }
        var blockStart = true
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            guard cues.count < cueLimit else { break }
            let line = String(raw.prefix(4 * textLimit))
            if line.trimmingCharacters(in: .whitespaces).isEmpty { flush(); skipping = false; blockStart = true; continue }
            if blockStart, vtt, ["WEBVTT", "NOTE", "STYLE", "REGION"].contains(where: { line.hasPrefix($0) && (line.count == $0.count || line.dropFirst($0.count).first?.isWhitespace == true) }) {
                skipping = true; blockStart = false; continue
            }
            blockStart = false
            if skipping { continue }
            if line.contains("-->"), let parsed = timingLine(line, vtt: vtt) {
                flush(); timing = parsed; continue
            }
            if timing != nil, lines.count < 32 { lines.append(line) }
        }
        flush()
        return cues
    }

    static func timingLine(_ line: String, vtt: Bool) -> (Double, Double)? {
        let sides = line.components(separatedBy: "-->")
        guard sides.count == 2 else { return nil }
        let left = sides[0].trimmingCharacters(in: .whitespaces)
        // WebVTT cue settings follow the end time after whitespace; SRT may carry X1:… positions.
        guard let right = sides[1].trimmingCharacters(in: .whitespaces).split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
              let start = timestamp(left), let end = timestamp(String(right)), end > start else { return nil }
        return (start, end)
    }

    /// `[h:]mm:ss[.,]fff`, hours of any length, minutes and seconds below 60.
    static func timestamp(_ text: String) -> Double? {
        guard !text.isEmpty, text.utf8.count <= 20 else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let secondsPart = parts[parts.count - 1].replacingOccurrences(of: ",", with: ".")
        let fraction = secondsPart.split(separator: ".", omittingEmptySubsequences: false)
        guard fraction.count <= 2, let whole = fraction.first, (1...2).contains(whole.count), whole.allSatisfy(\.isASCIIDigit),
              let seconds = Int(whole), seconds < 60 else { return nil }
        var milliseconds = 0.0
        if fraction.count == 2 {
            let digits = fraction[1]
            guard (1...3).contains(digits.count), digits.allSatisfy(\.isASCIIDigit), let value = Double(digits) else { return nil }
            milliseconds = value / pow(10, Double(digits.count))
        }
        guard let minutesText = parts.dropLast().last, (1...2).contains(minutesText.count), minutesText.allSatisfy(\.isASCIIDigit),
              let minutes = Int(minutesText), minutes < 60 else { return nil }
        var hours = 0
        if parts.count == 3 {
            guard (1...6).contains(parts[0].count), parts[0].allSatisfy(\.isASCIIDigit), let value = Int(parts[0]) else { return nil }
            hours = value
        }
        let total = Double(hours * 3600 + minutes * 60 + seconds) + milliseconds
        return total <= TimeText.limit ? total : nil
    }

    // MARK: SubStation Alpha

    static func parseASS(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var inEvents = false
        var fields = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard cues.count < cueLimit else { break }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inEvents = line.lowercased() == "[events]"; continue }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                let names = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if names.count >= 3, names.count <= 32, names.last == "text", names.contains("start"), names.contains("end") { fields = names }
                continue
            }
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let values = line.dropFirst(9).split(separator: ",", maxSplits: fields.count - 1, omittingEmptySubsequences: false)
            guard values.count == fields.count, let startIndex = fields.firstIndex(of: "start"), let endIndex = fields.firstIndex(of: "end"),
                  let start = assTime(values[startIndex].trimmingCharacters(in: .whitespaces)),
                  let end = assTime(values[endIndex].trimmingCharacters(in: .whitespaces)), end > start else { continue }
            let body = cleanASS(String(values[values.count - 1]))
            if !body.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: body)) }
        }
        return cues
    }

    /// `h:mm:ss.cc`
    static func assTime(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, (1...4).contains(parts[0].count), parts[0].allSatisfy(\.isASCIIDigit), let hours = Int(parts[0]),
              parts[1].count == 2, parts[1].allSatisfy(\.isASCIIDigit), let minutes = Int(parts[1]), minutes < 60 else { return nil }
        let seconds = parts[2].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(seconds.count), seconds[0].count == 2, seconds[0].allSatisfy(\.isASCIIDigit), let whole = Int(seconds[0]), whole < 60 else { return nil }
        var fraction = 0.0
        if seconds.count == 2 {
            guard (1...3).contains(seconds[1].count), seconds[1].allSatisfy(\.isASCIIDigit), let value = Double(seconds[1]) else { return nil }
            fraction = value / pow(10, Double(seconds[1].count))
        }
        return Double(hours * 3600 + minutes * 60 + whole) + fraction
    }

    static func cleanASS(_ text: String) -> String {
        var output = "", depth = 0, escape = false
        for character in text {
            if depth > 0 { if character == "}" { depth -= 1 } else if character == "{" { depth += 1 }; continue }
            if character == "{" { depth = 1; continue }
            if escape {
                escape = false
                switch character {
                case "N", "n": output.append("\n")
                case "h": output.append(" ")
                default: output.append("\\"); output.append(character)
                }
                continue
            }
            if character == "\\" { escape = true; continue }
            output.append(character)
        }
        if escape { output.append("\\") }
        return finish(output)
    }

    // MARK: Markup

    /// Removes HTML-like tags, `{\…}` overrides and decodes the common entities.
    static func clean(_ text: String, vtt: Bool) -> String {
        var output = "", inTag = false, inBrace = false
        for character in text {
            if inTag { if character == ">" { inTag = false }; continue }
            if inBrace { if character == "}" { inBrace = false }; continue }
            if character == "<" { inTag = true; continue }
            if character == "{", !vtt { inBrace = true; continue }
            output.append(character)
        }
        if inTag || inBrace { output = text.filter { $0 != "<" && $0 != ">" } }
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&lrm;": "\u{200E}", "&rlm;": "\u{200F}", "&quot;": "\"", "&#39;": "'"]
        if output.contains("&") { for (entity, value) in entities { output = output.replacingOccurrences(of: entity, with: value) } }
        return finish(output)
    }

    static func finish(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        return joined.count > textLimit ? String(joined.prefix(textLimit)) : joined
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
