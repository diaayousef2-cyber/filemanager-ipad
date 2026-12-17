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
            let shift = shifts[region] ?? shifts[0] ?? 0
            var offset = 0.0
            let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n\n")
            for block in blocks {
                let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                if let header = lines.first(where: { $0.hasPrefix("X-TIMESTAMP-MAP=") }), mapped {
                    var mpegts = 0.0, local = 0.0
                    for field in header.dropFirst("X-TIMESTAMP-MAP=".count).split(separator: ",") {
                        let parts = field.split(separator: ":", maxSplits: 1)
                        guard parts.count == 2 else { continue }
                        if parts[0] == "MPEGTS", let value = Double(parts[1]) { mpegts = value / 90_000 }
                        if parts[0] == "LOCAL", let value = time(String(parts[1])) { local = value }
                    }
                    offset = mpegts - local + shift
                }
                guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
                let parts = lines[timing].components(separatedBy: "-->")
                guard parts.count == 2, let start = time(parts[0].trimmingCharacters(in: .whitespaces)) else { continue }
                let rest = parts[1].trimmingCharacters(in: .whitespaces)
                let endText = rest.split(separator: " ", maxSplits: 1).first.map(String.init) ?? rest
                guard let end = time(endText) else { continue }
                let settings = rest.dropFirst(endText.count).trimmingCharacters(in: .whitespaces)
                let body = lines[(timing + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty, cues.count < maximumCues else { continue }
                // HLS cues map through X-TIMESTAMP-MAP; DASH cues sit on the stream's own timeline
                // and move with the video by their region's shift.
                let shiftUsed = mapped ? offset : shift
                cues.append(Cue(start: start + shiftUsed, end: end + shiftUsed, settings: settings, text: body))
            }
        }
        return cues
    }

    /// Cues of a TTML (IMSC, SMPTE-TT, DFXP) document.
    public static func ttml(_ data: Data, offset: Double = 0) -> [Cue] {
        guard data.count <= 32 * 1_048_576 else { return [] }
        let reader = TTMLReader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        _ = parser.parse()
        return reader.cues.map { Cue(start: $0.start + offset, end: $0.end + offset, settings: "", text: $0.text) }
    }

    /// Cues of `wvtt` samples (ISO/IEC 14496-30): `vttc` boxes with `payl` text and `sttg` settings.
    public static func wvttSample(_ data: Data, start: Double, end: Double) -> [Cue] {
        guard let boxes = try? MP4ByteReader.children(data) else { return [] }
        var cues: [Cue] = []
        for (type, payload) in boxes where type == "vttc" {
            guard let parts = try? MP4ByteReader.children(payload) else { continue }
            let text = parts.first { $0.type == "payl" }.map { String(decoding: $0.payload, as: UTF8.self) } ?? ""
            let settings = parts.first { $0.type == "sttg" }.map { String(decoding: $0.payload, as: UTF8.self) } ?? ""
            if !text.isEmpty { cues.append(Cue(start: start, end: end, settings: settings, text: text)) }
        }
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
        let cues = StreamPayload.sniff(data).kind == .ttml ? ttml(data) : webVTT([(String(decoding: data, as: UTF8.self), 0)], shifts: [:], mapped: true)
        let kept = automatic ? unrolled(cues) : cues
        return kept.isEmpty ? nil : document(kept)
    }

    /// One WebVTT document: cues sorted, repeats joined, nothing before zero.
    public static func document(_ cues: [Cue]) -> String {
        var seen = Set<String>()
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
            let key = "\(Int(cue.start * 1000))|\(Int(cue.end * 1000))|\(cue.text)"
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
            output += stamp(cue.start) + " --> " + stamp(cue.end) + (settings.isEmpty ? "" : " " + settings) + "\n" + text + "\n\n"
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
        return String(format: "%02d:%02d:%02d.%03d", total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, total % 1000)
    }
}

private final class TTMLReader: NSObject, XMLParserDelegate {
    var cues: [SubtitleMerge.Cue] = []
    private var frameRate = 30.0, tickRate = 0.0
    private var current: (start: Double, end: Double, text: String)?
    private var depth = 0

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if local == "tt" {
            if let rate = attributes.first(where: { $0.key.hasSuffix("frameRate") })?.value, let value = Double(rate), value > 0 { frameRate = value }
            if let rate = attributes.first(where: { $0.key.hasSuffix("tickRate") })?.value, let value = Double(rate), value > 0 { tickRate = value }
        }
        if local == "p" {
            guard let begin = attributes["begin"].flatMap(time) else { current = nil; return }
            let end = attributes["end"].flatMap(time) ?? attributes["dur"].flatMap(time).map { begin + $0 } ?? begin + 3
            current = (begin, end, "")
            depth = 0
        } else if local == "br", current != nil {
            current?.text += "\n"
        } else if local == "span" { depth += 1 }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard current != nil, (current?.text.utf8.count ?? 0) < 4096 else { return }
        current?.text += string.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if local == "p", let cue = current {
            let text = cue.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
            if !text.isEmpty, cues.count < SubtitleMerge.maximumCues { cues.append(SubtitleMerge.Cue(start: cue.start, end: cue.end, settings: "", text: text)) }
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
