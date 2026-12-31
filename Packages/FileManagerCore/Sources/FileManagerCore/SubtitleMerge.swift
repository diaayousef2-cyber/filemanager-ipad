import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Joins downloaded subtitle pieces into one WebVTT file on the saved video's timeline: HLS WebVTT
/// segments (with `X-TIMESTAMP-MAP`), whole WebVTT or TTML files, and TTML or WebVTT samples
/// carried in fragmented MP4. Repeated cues (a cue split over segments is sent twice) are joined.
public enum SubtitleMerge {
    public struct Cue: Hashable, Sendable {
        public var start: Double
        public var end: Double
        public var settings: String
        public var text: String
    }

    public static let maximumCues = 100_000
    /// The latest time a cue may have (one year, in seconds).
    public static let maximumTime: Double = 366 * 86_400

    /// WebVTT pieces in order, each with its discontinuity region. `shifts` are the seconds the
    /// video moved each region by (`MP4Muxer.Summary.regionShifts`); `mapped` says whether the
    /// pieces carry MPEG-TS timestamps (HLS) or are already on the presentation timeline (DASH).
    public static func webVTT(_ pieces: [(text: String, region: Int)], shifts: [Int: Double], mapped: Bool) -> [Cue] {
        var cues: [Cue] = []
        for (text, region) in pieces {
            let finished = try? enumerateVTT(text, region: region, shifts: shifts, mapped: mapped, checked: false) { cue in
                if cues.count == maximumCues { return false }
                cues.append(cue); return true
            }
            if finished != true { break }
        }
        return cues
    }

    /// A once-through walk of one VTT/SRT piece. No table of all blocks, normalized document
    /// copy, or duplicated array of lines. A storage caller can reject a quota before publication.
    @discardableResult
    static func enumerateVTT(_ text: String, region: Int, shifts: [Int: Double], mapped: Bool, checked: Bool,
                             yield: (Cue) throws -> Bool) throws -> Bool {
        let shift = shifts[region] ?? shifts[0] ?? 0
        var offset = 0.0, timing: (Double, Double, String)?, body = ""
        var header = false, inHeader = false, metadata = false, identifier = false, timed = false, first = true
        func flush() throws -> Bool {
            defer { timing = nil; body = ""; metadata = false; identifier = false; inHeader = false }
            guard let (start, end, settings) = timing else {
                if checked, identifier { throw FMError.invalidData }
                return true
            }
            let content = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return true }
            let delta = mapped ? offset : shift
            return try yield(Cue(start: start + delta, end: end + delta, settings: settings, text: content))
        }
        let content = text.hasPrefix("\u{feff}") ? text.dropFirst() : text[...]
        for raw in SubtitleLines(content) {
            if raw.isEmpty { if !(try flush()) { return false }; continue }
            if first {
                first = false
                if raw.hasPrefix("WEBVTT"), raw.dropFirst(6).first.map({ $0 == " " || $0 == "\t" }) ?? true {
                    header = true; inHeader = true; continue
                }
            }
            if timing != nil { if !body.isEmpty { body.append("\n") }; body.append(contentsOf: raw); continue }
            if metadata { continue }
            // Header and timestamps cannot usefully occupy a whole caption paragraph.
            guard raw.utf8.count <= 16_384 else { if checked { throw FMError.tooLarge }; continue }
            if inHeader, !raw.contains("-->") {
                guard mapped, raw.hasPrefix("X-TIMESTAMP-MAP=") else { continue }
                var mpegts: Double?, local: Double?
                for field in raw.dropFirst("X-TIMESTAMP-MAP=".count).split(separator: ",") {
                    let parts = field.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    if parts[0] == "MPEGTS", let value = UInt64(parts[1]), value < 1 << 33 { mpegts = Double(value) / 90_000 }
                    if parts[0] == "LOCAL", let value = time(String(parts[1])) { local = value }
                }
                if let mpegts, let local {
                    offset = mpegts - local + shift
                    // The 33-bit clock has turned over since the video began (after 26 hours).
                    let turn = Double(UInt64(1) << 33) / 90_000
                    if mpegts + shift < -turn / 2 { offset += turn }
                }
                else if checked { throw FMError.invalidData }
                continue
            }
            inHeader = false
            if !identifier, raw == "STYLE" || raw == "REGION" || raw == "NOTE" || raw.hasPrefix("NOTE ") || raw.hasPrefix("NOTE\t") {
                metadata = true; continue
            }
            guard let arrow = raw.range(of: "-->") else {
                if checked, identifier { throw FMError.invalidData }
                identifier = true; continue
            }
            let lhs = raw[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            let rhs = raw[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            let fields = rhs.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard let endText = fields.first, let start = time(lhs), let end = time(String(endText)), end > start else {
                if checked { throw FMError.invalidData }
                continue
            }
            let settings = fields.count == 2 ? fields[1].trimmingCharacters(in: .whitespaces) : ""
            timing = (start, end, settings); timed = true
        }
        let finished = try flush()
        if checked, !header, !timed { throw FMError.invalidData }
        return finished
    }

    /// Disk publication is stricter than the tolerant viewing API: don't discard a later unreadable
    /// piece or substitute replacement characters in the only saved copy of an external caption.
    static func checkedText(_ payload: Data, kind: StreamPayload, region: Int, shifts: [Int: Double], hls: Bool,
                            yield: (Cue) throws -> Void) throws {
        // UTF-16LE starts FF FE, which is also a possible compressed-audio marker.
        // In a selected subtitle track its explicit text BOM takes precedence over sniffing.
        let utf16 = payload.starts(with: [0xff, 0xfe]) || payload.starts(with: [0xfe, 0xff])
        switch utf16 ? .other : kind {
        case .ttml:
            try checkedTTML(payload, offset: hls ? 0 : (shifts[region] ?? shifts[0] ?? 0)).forEach(yield)
        case .webVTT, .other:
            guard payload.count <= 16 * 1_048_576 else { throw FMError.tooLarge }
            let text: String?
            if utf16 { text = String(data: payload, encoding: .utf16) }
            else { text = String(data: payload, encoding: .utf8) }
            guard let text else { throw FMError.invalidData }
            // The UTF-16 BOM can look like packed audio or an unknown binary type. Once the
            // text is decoded, use its XML opening rather than that original byte classification.
            let opening = text.prefix(256).drop(while: \.isWhitespace)
            if (utf16 && opening.hasPrefix("<")) || (kind == .other && opening.hasPrefix("<?xml")) {
                try checkedTTML(payload, offset: hls ? 0 : (shifts[region] ?? shifts[0] ?? 0)).forEach(yield)
            } else {
                try enumerateVTT(text, region: region, shifts: shifts, mapped: hls, checked: true) { cue in try yield(cue); return true }
            }
        default: throw FMError.unsupported("The selected subtitle data is not a supported text format.")
        }
    }

    /// Cues of a TTML (IMSC, SMPTE-TT, DFXP) document.
    public static func ttml(_ data: Data, offset: Double = 0) -> [Cue] {
        (try? checkedTTML(data, offset: offset, requireComplete: false)) ?? []
    }

    static func checkedTTML(_ data: Data, offset: Double, requireComplete: Bool = true) throws -> [Cue] {
        guard data.count <= 32 * 1_048_576 else { throw FMError.tooLarge }
        guard offset.isFinite else { throw FMError.invalidData }
        let reader = TTMLReader(offset: offset)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let parsed = parser.parse()
        guard !reader.exceededCueLimit, !requireComplete || !reader.lostText else { throw FMError.tooLarge }
        guard parsed, parser.parserError == nil, reader.recognized else { throw FMError.invalidData }
        return reader.cues
    }

    /// Cues of `wvtt` samples (ISO/IEC 14496-30): `vttc` boxes with `payl` text and `sttg` settings.
    static func checkedWVTT(_ data: Data, start: Double, end: Double) throws -> [Cue] {
        var scan = MP4ByteReader(data), recognized = false, count = 0
        var cues: [Cue] = []
        while scan.remaining > 0 {
            let (type, size, header) = try scan.boxHeader()
            let length = Int(size) - header
            count += 1; guard count <= maximumCues else { throw FMError.tooLarge }
            if type == "vtte" { guard length == 0 else { throw FMError.invalidData }; recognized = true; continue }
            guard type == "vttc" else { try scan.skip(length); continue }
            var parts = MP4ByteReader(try scan.bytes(length))
            var text: String?, settings = "", inner = 0
            while parts.remaining > 0 {
                let (kind, size, header) = try parts.boxHeader()
                let n = Int(size) - header
                inner += 1; guard inner <= 10_000 else { throw FMError.tooLarge }
                if kind == "payl" || kind == "sttg" {
                    guard let value = String(data: try parts.bytes(n), encoding: .utf8) else { throw FMError.invalidData }
                    if kind == "payl" { guard text == nil else { throw FMError.invalidData }; text = value }
                    else { settings = value }
                } else { try parts.skip(n) }
            }
            guard let text else { throw FMError.invalidData }
            recognized = true
            if !text.isEmpty { cues.append(Cue(start: start, end: end, settings: settings, text: text)) }
        }
        guard recognized else { throw FMError.invalidData }
        return cues
    }

    /// Machine captions scroll: each cue repeats the line above its new one, word times inside.
    /// Every line is kept once, without the markup.
    public static func unrolled(_ cues: [Cue]) -> [Cue] {
        guard cues.contains(where: { $0.text.contains("<c>") }) else { return cues }
        var last = "", result: [Cue] = []
        for cue in cues {
            let lines = cue.text.replacingOccurrences(of: "<[^>]{0,80}>", with: "", options: .regularExpression)
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let fresh = lines.drop { $0 == last }
            guard let newest = fresh.last else { continue }
            last = newest
            result.append(Cue(start: cue.start, end: cue.end, settings: "", text: fresh.joined(separator: "\n")))
        }
        return result
    }

    /// Captions saved from an address of their own: WebVTT, SubRip or TTML, timed from the video's start.
    public static func standalone(_ data: Data, automatic: Bool) -> String? {
        var cues: [Cue] = []
        do {
            try checkedText(data, kind: StreamPayload.sniff(data).kind, region: 0, shifts: [:], hls: true) {
                guard cues.count < maximumCues else { throw FMError.tooLarge }; cues.append($0)
            }
        } catch { return nil }
        return document(automatic ? unrolled(cues) : cues)
    }

    /// One WebVTT document: cues sorted, repeats joined, nothing before zero.
    public static func document(_ cues: [Cue]) -> String {
        // Text storage is shared with the cue. No joined copy of every caption string in a key.
        struct Identity: Hashable { var start, end: Int; var settings, text: String }
        var seen = Set<Identity>()
        var output = "WEBVTT\n\n"
        var merged: [Cue] = []
        // Times come from the network: anything not finite or beyond a year is dropped before
        // it is turned into integers below.
        let sane = cues.filter { $0.start.isFinite && $0.end.isFinite && $0.start > -maximumTime && $0.end <= maximumTime }
        for cue in sane.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            guard cue.end > 0, cue.end > cue.start else { continue }
            // The same text continuing across a segment boundary becomes one cue.
            if let last = merged.last, last.text == cue.text, last.settings == cue.settings, cue.start <= last.end + 0.05 {
                merged[merged.count - 1].end = max(last.end, cue.end); continue
            }
            let key = Identity(start: Int((max(0, cue.start) * 1000).rounded()), end: Int((cue.end * 1000).rounded()), settings: cue.settings, text: cue.text)
            guard seen.insert(key).inserted else { continue }
            merged.append(Cue(start: max(0, cue.start), end: cue.end, settings: cue.settings, text: cue.text))
        }
        for cue in merged {
            // In WebVTT a line holding "-->" starts a new cue and a blank line ends one: cue text
            // (and settings) from other formats may contain both, so they are made safe here.
            let settings = cue.settings.replacingOccurrences(of: "-->", with: "").replacingOccurrences(of: "\n", with: " ")
            let text = cue.text.replacingOccurrences(of: "-->", with: "→").split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
            guard !text.isEmpty else { continue }
            let latest = Int(maximumTime * 1000)
            let begin = min(Int((cue.start * 1000).rounded()), latest - 1)
            let end = max(begin + 1, Int((cue.end * 1000).rounded()))
            output += stamp(milliseconds: begin) + " --> " + stamp(milliseconds: end) + (settings.isEmpty ? "" : " " + settings) + "\n" + text + "\n\n"
        }
        return output
    }

    static func time(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        let seconds = parts.last.flatMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
        let minutes = Double(parts[parts.count - 2])
        let hours = parts.count == 3 ? Double(parts[0]) : 0
        guard let seconds, let minutes, let hours, seconds.isFinite, minutes.isFinite, hours.isFinite else { return nil }
        let value = hours * 3600 + minutes * 60 + seconds
        return value.isFinite && abs(value) <= maximumTime ? value : nil
    }

    static func stamp(_ value: Double) -> String {
        let total = Int((min(max(0, value.isFinite ? value : 0), maximumTime) * 1000).rounded())
        return stamp(milliseconds: total)
    }

    private static func stamp(milliseconds total: Int) -> String {
        return String(format: "%02d:%02d:%02d.%03d", total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, total % 1000)
    }
}

private final class TTMLReader: NSObject, XMLParserDelegate {
    var cues: [SubtitleMerge.Cue] = []
    private(set) var exceededCueLimit = false, recognized = false, lostText = false
    private let offset: Double
    init(offset: Double) { self.offset = offset; super.init() }
    private var frameRate = 30.0, tickRate = 0.0
    private var current: (start: Double, end: Double, text: String)?
    private var textBytes = 0, textClipped = false
    private static let textBudget = 4096

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if local == "tt" {
            recognized = true
            if let rate = attributes.first(where: { $0.key.hasSuffix("frameRate") })?.value, let value = Double(rate), value.isFinite, value > 0 { frameRate = value }
            if let rate = attributes.first(where: { $0.key.hasSuffix("tickRate") })?.value, let value = Double(rate), value.isFinite, value > 0 { tickRate = value }
        }
        if local == "p" {
            guard let raw = attributes["begin"].flatMap(time) else { current = nil; return }
            let rawEnd = attributes["end"].flatMap(time) ?? attributes["dur"].flatMap(time).map { raw + $0 } ?? raw + 3
            // Epoch-based TTML can be decades from zero before the DASH period shift.
            let begin = raw + offset, end = rawEnd + offset
            guard begin.isFinite, end.isFinite, begin > -SubtitleMerge.maximumTime, end <= SubtitleMerge.maximumTime, begin < end else { current = nil; return }
            current = (begin, end, "")
            textBytes = 0; textClipped = false
        } else if local == "br" { append("\n", lineBreak: true) }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { append(string, lineBreak: false) }
    func parser(_ parser: XMLParser, foundCDATA bytes: Data) {
        if let text = String(data: bytes, encoding: .utf8) { append(text, lineBreak: false) }
        else { lostText = true }
    }
    private func append(_ string: String, lineBreak: Bool) {
        guard current != nil, !string.isEmpty else { return }
        if textClipped { lostText = true; return }
        let piece = subtitlePrefix(string[...], bytes: Self.textBudget - textBytes)
        let count = piece.utf8.count
        if count < string.utf8.count { lostText = true; textClipped = true }
        else { textClipped = textBytes + count == Self.textBudget }
        textBytes += count
        if !piece.isEmpty {
            current?.text += lineBreak ? "\n" : String(piece).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if local == "p", let cue = current {
            let text = cue.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
            if !text.isEmpty {
                if cues.count < SubtitleMerge.maximumCues { cues.append(SubtitleMerge.Cue(start: cue.start, end: cue.end, settings: "", text: text)) }
                else { exceededCueLimit = true; parser.abortParsing() }
            }
            current = nil
        }
    }
    private func time(_ value: String) -> Double? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("ms"), let number = Double(text.dropLast(2)) { return number / 1000 }
        if text.hasSuffix("s"), let number = Double(text.dropLast()) { return number }
        if text.hasSuffix("m"), let number = Double(text.dropLast()) { return number * 60 }
        if text.hasSuffix("h"), let number = Double(text.dropLast()) { return number * 3600 }
        if text.hasSuffix("t"), let number = Double(text.dropLast()) { return number / (tickRate > 0 ? tickRate : 10_000_000) }
        if text.hasSuffix("f"), let number = Double(text.dropLast()) { return number / frameRate }
        let parts = text.split(separator: ":")
        if parts.count == 4, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]), let f = Double(parts[3]) {
            return h * 3600 + m * 60 + s + f / frameRate
        }
        return SubtitleMerge.time(text)
    }
}
