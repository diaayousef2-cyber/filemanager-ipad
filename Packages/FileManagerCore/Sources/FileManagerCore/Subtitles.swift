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
    // Rendering can happen on every playback tick. A subtitle overlay cannot usefully show
    // an unbounded number of simultaneous paragraphs; clip text, never the active-time search.
    private static let displayByteLimit = 16_384
    private static let block = 32

    /// Sorted by start time (stable for equal starts). Ordinary nonoverlapping tracks need no index.
    public let cues: [SubtitleCue]
    private let leafBase: Int
    private let endTree: [Double]

    public init(cues input: [SubtitleCue]) {
        var kept: [SubtitleCue] = []
        kept.reserveCapacity(min(input.count, Self.cueLimit))
        var ordered = true
        for var cue in input {
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.start < TimeText.limit,
                  cue.end > cue.start, !cue.text.isEmpty else { continue }
            cue.end = min(cue.end, TimeText.limit)
            if let last = kept.last, last.start > cue.start { ordered = false }
            kept.append(cue)
            if kept.count == Self.cueLimit { break }
        }
        if !ordered { kept.sort { $0.start < $1.start } } // Swift's stable sort preserves source order for ties.
        cues = kept
        var priorEnd = -Double.infinity
        let overlapping = kept.contains { cue in
            defer { priorEnd = max(priorEnd, cue.end) }
            return cue.start < priorEnd
        }
        guard overlapping else { endTree = []; leafBase = 0; return }
        var base = 1
        let blocks = (kept.count + Self.block - 1) / Self.block
        while base < blocks { base <<= 1 }
        var maxima = [Double](repeating: -.infinity, count: 2 * base)
        for (i, cue) in kept.enumerated() {
            let index = base + i / Self.block
            maxima[index] = max(maxima[index], cue.end)
        }
        if base > 1 {
            for i in stride(from: base - 1, through: 1, by: -1) { maxima[i] = max(maxima[2*i], maxima[2*i+1]) }
        }
        leafBase = base; endTree = maxima
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.cues == rhs.cues }

    /// Same chronological order as the source. Lookup prunes blocks whose last cue already
    /// expired, even when an earlier cue is still active. `until` is the first possible visual
    /// change; a player can reuse the result for forward playback until that instant.
    public func display(at time: Double) -> (text: String?, until: Double) {
        guard time.isFinite else { return (nil, time) }
        let upper = firstStart(after: time)
        var until = upper < cues.count ? cues[upper].start : .infinity
        guard upper > 0 else { return (nil, until) }
        var text = "", used = 0, clipped = false
        func include(_ cue: SubtitleCue) {
            guard cue.end > time else { return }
            until = min(until, cue.end)
            let separator = used == 0 ? 0 : 1
            let space = Self.displayByteLimit - used - separator
            if space >= 0, cue.text.utf8.count <= space {
                if used == 0 { text = cue.text } else { text.append("\n"); text.append(cue.text) }
                used += separator + cue.text.utf8.count
            } else {
                if space > 0 {
                    if used != 0 { text.append("\n") }
                    text.append(contentsOf: subtitlePrefix(cue.text[...], bytes: space))
                }
                text = String(subtitlePrefix(text[...], bytes: Self.displayByteLimit - 3)) + "…"; clipped = true
            }
        }
        if leafBase == 0 {
            include(cues[upper - 1])
        } else {
            func visit(_ node: Int, _ start: Int, _ width: Int) {
                guard !clipped, start < upper, endTree[node] > time else { return }
                if node >= leafBase {
                    for i in start..<min(upper, start + Self.block) where !clipped { include(cues[i]) }
                } else {
                    let half = width / 2
                    visit(node * 2, start, half)
                    visit(node * 2 + 1, start + half, half)
                }
            }
            visit(1, 0, leafBase * Self.block)
        }
        return (text.isEmpty ? nil : text, until)
    }

    public func text(at time: Double) -> String? { display(at: time).text }

    private func firstStart(after time: Double) -> Int {
        var low = 0, high = cues.count
        while low < high { let mid = (low + high) / 2; if cues[mid].start <= time { low = mid + 1 } else { high = mid } }
        return low
    }

    /// Start of the next cue strictly after `time`, for "next line" navigation.
    public func nextStart(after time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let i = firstStart(after: time)
        return i < cues.count ? cues[i].start : nil
    }

    public static func parse(_ text: String, format: SubtitleFormat? = nil) throws -> SubtitleTrack {
        guard text.utf8.count <= inputLimit else { throw FMError.tooLarge }
        let content = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
        let chosen = format ?? detect(String(subtitlePrefix(content, bytes: 16_384)))
        let cues: [SubtitleCue]
        switch chosen {
        case .ass: cues = parseASS(content)
        case .srt, .vtt: cues = parseBlocks(content, vtt: chosen == .vtt)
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

    static func parseBlocks(_ text: Substring, vtt: Bool) -> [SubtitleCue] {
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
        for raw in SubtitleLines(text) {
            guard cues.count < cueLimit else { break }
            if raw.isEmpty { flush(); skipping = false; blockStart = true; continue }
            let line = String(subtitlePrefix(raw, bytes: 16 * textLimit).prefix(4 * textLimit))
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

    static func parseASS(_ text: Substring) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var inEvents = false
        var fields = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"]
        for raw in SubtitleLines(text) where !raw.isEmpty {
            guard cues.count < cueLimit else { break }
            let line = subtitlePrefix(raw, bytes: 16 * textLimit).trimmingCharacters(in: .whitespaces)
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

// A UTF-8 byte boundary that never cuts a Unicode scalar. Slices avoid copying the rest of a long callback/line.
func subtitlePrefix(_ value: Substring, bytes: Int) -> Substring {
    guard bytes > 0 else { return value.prefix(0) }
    let view = value.utf8
    guard var end = view.index(view.startIndex, offsetBy: bytes, limitedBy: view.endIndex), end != view.endIndex else { return value }
    while end > view.startIndex, view[end] & 0xC0 == 0x80 { view.formIndex(before: &end) }
    return value[..<end]
}

struct SubtitleLines: Sequence, IteratorProtocol {
    private let text: Substring
    private var cursor: String.Index
    init(_ text: Substring) { self.text = text; cursor = text.startIndex }
    mutating func next() -> Substring? {
        guard cursor < text.endIndex else { return nil }
        let bytes = text.utf8
        let start = cursor, stop = bytes[cursor...].firstIndex { $0 == 10 || $0 == 13 } ?? text.endIndex
        cursor = stop
        if cursor < bytes.endIndex {
            let first = bytes[cursor]; bytes.formIndex(after: &cursor)
            if first == 13, cursor < bytes.endIndex, bytes[cursor] == 10 { bytes.formIndex(after: &cursor) }
            // SRT, VTT and ASS assign no additional meaning to a second empty line.
            if start == stop {
                while cursor < bytes.endIndex, bytes[cursor] == 10 || bytes[cursor] == 13 { bytes.formIndex(after: &cursor) }
            }
        }
        return text[start..<stop]
    }
}
