import Foundation

public struct SubtitleCue: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}

public enum SubtitleFormat: String, CaseIterable, Sendable {
    case srt, vtt, ass
    /// Lyrics beside a song.
    case lrc
    public static func from(extension ext: String) -> SubtitleFormat? {
        switch ext.lowercased() {
        case "srt": return .srt
        case "vtt", "webvtt": return .vtt
        case "ass", "ssa": return .ass
        case "lrc": return .lrc
        default: return nil
        }
    }
}

/// External subtitles (SubRip, WebVTT, SubStation Alpha) and timed lyrics (LRC) parsed into plain-text cues.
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

    public static func parse(_ text: String, format: SubtitleFormat? = nil) throws -> SubtitleTrack {
        guard text.utf8.count <= inputLimit else { throw FMError.tooLarge }
        let content = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
        let chosen = format ?? detect(String(subtitlePrefix(content, bytes: 16_384)))
        let cues: [SubtitleCue]
        switch chosen {
        case .ass: cues = parseASS(content)
        case .srt, .vtt: cues = parseBlocks(content, vtt: chosen == .vtt)
        case .lrc: cues = parseLyrics(content)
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
        var timing: (Double, Double)?, lines: [Substring] = [], skipping = false
        func flush(glued: Bool = false) {
            if let (start, end) = timing {
                // Without an empty line between two cues, the next one's number ends this one's text.
                if glued, !vtt, lines.count > 1, let last = lines.last, last.utf8.allSatisfy({ $0.isDigit || $0.isBlank }) { lines.removeLast() }
                let body = clean(lines, vtt: vtt)
                if !body.isEmpty { cues.append(SubtitleCue(start: start, end: end, text: body)) }
            }
            timing = nil; lines.removeAll(keepingCapacity: true)
        }
        var blockStart = true
        for raw in SubtitleLines(text) {
            guard cues.count < cueLimit else { break }
            let line = subtitlePrefix(raw, bytes: 4 * textLimit)
            if line.utf8.allSatisfy(\.isBlank) { flush(); skipping = false; blockStart = true; continue }
            if blockStart, vtt, ["WEBVTT", "NOTE", "STYLE", "REGION"].contains(where: { line.hasPrefix($0) && line.utf8.dropFirst($0.utf8.count).first?.isBlank != false }) {
                skipping = true; blockStart = false; continue
            }
            blockStart = false
            if skipping { continue }
            if let parsed = timingLine(line) { flush(glued: true); timing = parsed; continue }
            if timing != nil, lines.count < 32 { lines.append(line) }
        }
        flush()
        return cues
    }

    /// `start --> end`; WebVTT settings and SubRip positions may follow the end.
    static func timingLine(_ line: Substring) -> (Double, Double)? {
        // Nearly every line is text: the arrow decides at once.
        guard let arrow = arrow(in: line.utf8[...]) else { return nil }
        let after = line.utf8.index(arrow, offsetBy: 3), rest = line.utf8[after...]
        guard self.arrow(in: rest) == nil, let start = timestamp(line.utf8[..<arrow], alone: true), let end = timestamp(rest), end > start else { return nil }
        return (start, end)
    }
    private static func arrow(in bytes: Substring.UTF8View) -> String.Index? {
        var at = bytes.startIndex, dashes = 0
        var first = at, second = at
        while at < bytes.endIndex {
            let byte = bytes[at]
            if byte == 45 { dashes += 1; first = second; second = at }
            else if byte == 62, dashes >= 2 { return first }
            else { dashes = 0 }
            bytes.formIndex(after: &at)
        }
        return nil
    }

    /// `[h:]mm:ss[.,]fff` up to the first blank after it (`alone`: nothing else may follow), hours
    /// of any length, minutes and seconds below 60.
    static func timestamp(_ text: Substring.UTF8View, alone: Bool = false) -> Double? {
        var fields = (0, 0, 0), digits = (0, 0, 0), field = 0, fraction = 0, decimals = -1, seen = 0, done = false
        for byte in text {
            if byte.isBlank { if seen == 0 { continue }; done = true; if alone { continue }; break }
            guard !done else { return nil }
            seen += 1
            guard seen <= 20 else { return nil }
            if byte.isDigit {
                let value = Int(byte - 48)
                if decimals >= 0 { guard decimals < 3 else { return nil }; fraction = fraction * 10 + value; decimals += 1 }
                else {
                    // Check legal field widths before multiplication; corrupt long clocks must
                    // not overflow the integer before the final validation rejects the cue.
                    guard digits.2 < (field == 0 ? 6 : 2) else { return nil }
                    fields.2 = fields.2 * 10 + value; digits.2 += 1
                }
            } else if byte == 58, field < 2, decimals < 0 {
                fields = (fields.1, fields.2, 0); digits = (digits.1, digits.2, 0); field += 1
            } else if byte == 46 || byte == 44, decimals < 0 { decimals = 0 }
            else { return nil }
        }
        guard field > 0, decimals != 0, (1...2).contains(digits.2), (1...2).contains(digits.1), field == 1 || (1...6).contains(digits.0),
              fields.2 < 60, fields.1 < 60 else { return nil }
        let total = Double(fields.0 * 3600 + fields.1 * 60 + fields.2) + (decimals > 0 ? Double(fraction) / (decimals == 1 ? 10 : decimals == 2 ? 100 : 1000) : 0)
        return total <= TimeText.limit ? total : nil
    }

    // MARK: SubStation Alpha

    static func parseASS(_ text: Substring) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var inEvents = false, count = 10, start = 1, end = 2
        for raw in SubtitleLines(text) where !raw.isEmpty {
            guard cues.count < cueLimit else { break }
            let line = trim(subtitlePrefix(raw, bytes: 16 * textLimit))
            if line.utf8.first == 91 { inEvents = line.lowercased() == "[events]"; continue }
            guard inEvents else { continue }
            if hasPrefix(line, "format:") {
                let names = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if names.count >= 3, names.count <= 32, names.last == "text", let a = names.firstIndex(of: "start"), let b = names.firstIndex(of: "end") { count = names.count; start = a; end = b }
                continue
            }
            guard hasPrefix(line, "dialogue:") else { continue }
            let values = line.dropFirst(9).split(separator: ",", maxSplits: count - 1, omittingEmptySubsequences: false)
            guard values.count == count, let from = assTime(values[start]), let to = assTime(values[end]), to > from else { continue }
            let body = cleanASS(values[count - 1])
            if !body.isEmpty { cues.append(SubtitleCue(start: from, end: to, text: body)) }
        }
        return cues
    }

    /// `prefix` is lowercase ASCII. No lowercase copy of a whole line is made to compare its start.
    private static func hasPrefix(_ line: Substring, _ prefix: String) -> Bool {
        var bytes = line.utf8.makeIterator()
        return prefix.utf8.allSatisfy { wanted in bytes.next().map { ($0 >= 65 && $0 <= 90 ? $0 | 32 : $0) == wanted } ?? false }
    }

    /// `h:mm:ss.cc`: always all three fields.
    static func assTime(_ text: Substring) -> Double? {
        var colons = 0
        for byte in text.utf8 { if byte == 58 { colons += 1 } else if byte == 44 { return nil } }
        return colons == 2 ? timestamp(text.utf8[...], alone: true) : nil
    }

    static func cleanASS(_ text: Substring) -> String {
        guard text.utf8.contains(where: { $0 == 123 || $0 == 92 }) else { return finish([text]) }
        var output = "", tag = "", inTag = false, escape = false, drawing = false
        for character in text {
            if inTag {
                if character == "}" {
                    inTag = false
                    // `\p1` starts lines and curves written as numbers, `\p0` ends them.
                    for part in tag.split(separator: "\\") where part.first == "p" && part.utf8.count > 1 && part.utf8.dropFirst().allSatisfy(\.isDigit) { drawing = part.dropFirst().contains { $0 != "0" } }
                } else if tag.utf8.count < 4_096 { tag.append(character) }
                continue
            }
            if character == "{" { inTag = true; tag = ""; continue }
            if drawing { continue }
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

    // MARK: Lyrics

    /// `[mm:ss.xx]words`, also several times before one line (a chorus). A line stays until the
    /// next one, at most ten seconds; an empty one ends it.
    static func parseLyrics(_ text: Substring) -> [SubtitleCue] {
        var marks: [(time: Double, order: Int, text: String)] = [], shift = 0.0
        for raw in SubtitleLines(text) where !raw.isEmpty {
            guard marks.count < cueLimit else { break }
            var line = trim(subtitlePrefix(raw, bytes: 4 * textLimit)), times: [Double] = []
            while line.utf8.first == 91, let close = line.utf8.firstIndex(of: 93) {
                let inside = line[line.utf8.index(after: line.startIndex)..<close]
                if let time = lyricTime(inside) { times.append(time) }
                else if hasPrefix(inside, "offset:"), let value = Double(inside.dropFirst(7).trimmingCharacters(in: .whitespaces)), value.isFinite, abs(value) < 600_000 { shift = value / 1000 }
                line = line[line.utf8.index(after: close)...]
            }
            guard !times.isEmpty, times.count <= 64 else { continue }
            // Word times (`<00:12.30>`) are for karaoke.
            let body = clean([line], vtt: true)
            for time in times { marks.append((time, marks.count, body)) }
        }
        marks.sort { ($0.time, $0.order) < ($1.time, $1.order) }
        var cues: [SubtitleCue] = [], next = Double.infinity
        // Backwards, so each line knows when a later one begins (two lines may share a time).
        for index in marks.indices.reversed() {
            if index + 1 < marks.count, marks[index + 1].time > marks[index].time { next = marks[index + 1].time }
            guard !marks[index].text.isEmpty else { continue }
            // A positive offset shows the words earlier.
            let start = max(0, marks[index].time - shift)
            cues.append(SubtitleCue(start: start, end: min(start + 10, max(0, next - shift)), text: marks[index].text))
        }
        return cues.reversed()
    }
    /// Lyric files count minutes past 59 and write one to three decimals after a point or a colon.
    private static func lyricTime(_ text: Substring) -> Double? {
        let parts = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == ":" || $0 == "." })
        guard (2...3).contains(parts.count), parts.allSatisfy({ (1...4).contains($0.utf8.count) && $0.utf8.allSatisfy(\.isDigit) }),
              let minutes = Double(parts[0]), let seconds = Double(parts[1]), seconds < 60 else { return nil }
        return minutes * 60 + seconds + (parts.count == 3 ? (Double(parts[2]) ?? 0) / pow(10, Double(parts[2].utf8.count)) : 0)
    }

    // MARK: Markup

    /// The lines of a cue without tags, `{\…}` overrides and entities. Most lines have none of
    /// them and are taken as they are.
    static func clean(_ lines: [Substring], vtt: Bool) -> String {
        guard lines.contains(where: { $0.utf8.contains { $0 == 60 || $0 == 123 || $0 == 38 } }) else { return finish(lines) }
        return finish(strip(lines.joined(separator: "\n")[...], vtt: vtt))
    }

    private static func strip(_ text: Substring, vtt: Bool) -> String {
        var output = "", rest = text
        while let stop = rest.utf8.firstIndex(where: { $0 == 60 || $0 == 123 || $0 == 38 }) {
            output.append(contentsOf: rest[..<stop])
            let from = rest[stop...], bytes = from.utf8, after = bytes.index(after: stop)
            let next = after < bytes.endIndex ? bytes[after] : 0
            rest = from[after...]
            switch bytes[stop] {
            case 60:   // "<i>", "</font>", "<v Roger>", "<00:01.000>"; "I <3 you" and "a < b" are text
                let tag = next == 47 || next == 33 || (next | 32 >= 97 && next | 32 <= 122) || (vtt && next.isDigit)
                if tag, let close = bytes.firstIndex(of: 62) { rest = from[bytes.index(after: close)...] } else { output.append("<") }
            case 123:  // "{\an8}"; "{laughs}" is text
                if next == 92, let close = bytes.firstIndex(of: 125) { rest = from[bytes.index(after: close)...] } else { output.append("{") }
            default:   // one entity, decoded once: "&amp;lt;" is the text "&lt;"
                if let semicolon = bytes.prefix(12).firstIndex(of: 59), let value = entity(from[after..<semicolon]) {
                    output.append(value); rest = from[bytes.index(after: semicolon)...]
                } else { output.append("&") }
            }
        }
        output.append(contentsOf: rest)
        return output
    }

    private static func entity(_ name: Substring) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "nbsp": return " "
        case "lrm": return "\u{200E}"
        case "rlm": return "\u{200F}"
        case "quot": return "\""
        case "apos": return "'"
        default:
            guard name.utf8.first == 35 else { return nil }
            let digits = name.dropFirst(), hex = digits.utf8.first.map { $0 | 32 == 120 } == true
            guard let value = hex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits), value >= 32, let scalar = Unicode.Scalar(value) else { return nil }
            return String(scalar)
        }
    }

    static func finish(_ text: String) -> String { finish(text.split(separator: "\n")) }
    private static func finish(_ lines: [Substring]) -> String {
        var output = ""
        for line in lines {
            let trimmed = trim(line)
            if trimmed.isEmpty { continue }
            if !output.isEmpty { output.append("\n") }
            output.append(contentsOf: trimmed)
        }
        return output.utf8.count > textLimit && output.count > textLimit ? finish(String(output.prefix(textLimit))) : output
    }
    /// Plain spaces and tabs cost nothing to find; other blanks (a no-break space) are rare.
    private static func trim(_ line: Substring) -> Substring {
        let bytes = line.utf8
        var start = bytes.startIndex, end = bytes.endIndex
        while start < end, bytes[start].isBlank { bytes.formIndex(after: &start) }
        while start < end, bytes[bytes.index(before: end)].isBlank { bytes.formIndex(before: &end) }
        let plain = line[start..<end]
        guard let first = plain.utf8.first, let last = plain.utf8.last, first >= 0x80 || last >= 0x80 else { return plain }
        return Substring(plain.trimmingCharacters(in: .whitespaces))
    }
}

private extension UInt8 {
    var isDigit: Bool { self >= 48 && self <= 57 }
    var isBlank: Bool { self == 32 || self == 9 }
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
