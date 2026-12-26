import Foundation

/// What a finished video carries besides pictures and sound.
public struct MP4Extras: Sendable {
    public struct Text: Sendable {
        public var cues: [SubtitleCue]
        /// As the manifest says it ("en", "pt-BR").
        public var language: String?
        public var name: String?
        /// Shown without being asked for (signs, foreign dialogue).
        public var forced: Bool
        public init(cues: [SubtitleCue], language: String? = nil, name: String? = nil, forced: Bool = false) {
            self.cues = cues; self.language = language; self.name = name; self.forced = forced
        }
    }
    public var texts: [Text]
    public var title: String?
    public var artist: String?
    /// A JPEG or PNG picture; anything else is left out.
    public var artwork: Data?
    public init(texts: [Text] = [], title: String? = nil, artist: String? = nil, artwork: Data? = nil) {
        self.texts = texts; self.title = title; self.artist = artist; self.artwork = artwork
    }

    public static func isPicture(_ data: Data) -> Bool { pictureType(data) != nil }
    private static func pictureType(_ data: Data) -> UInt32? {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return 13 }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return 14 }
        return nil
    }

    /// `udta` with the title, artist and cover, as iTunes writes them; empty when there is nothing to say.
    var metadata: Data {
        func item(_ name: [UInt8], type: UInt32, _ value: Data) -> Data {
            let data = BoxWriter.box("data") { box in box.u32(type); box.u32(0); box.bytes(value) }
            var box = BoxWriter()
            box.u32(UInt32(8 + data.count)); box.bytes(Data(name)); box.bytes(data)
            return box.data
        }
        var list = Data()
        // Four bytes that are not text: the first is the copyright sign of an old character set.
        if let title, !title.isEmpty { list += item([0xA9, 0x6E, 0x61, 0x6D], type: 1, Data(title.utf8.prefix(1_000))) }
        if let artist, !artist.isEmpty { list += item([0xA9, 0x41, 0x52, 0x54], type: 1, Data(artist.utf8.prefix(1_000))) }
        if let artwork, artwork.count <= 16 * 1_048_576, let type = Self.pictureType(artwork) { list += item(Array("covr".utf8), type: type, artwork) }
        guard !list.isEmpty else { return Data() }
        let handler = BoxWriter.full("hdlr") { box in box.u32(0); box.fourCC("mdir"); box.fourCC("appl"); box.zeros(9) }
        return BoxWriter.box("udta", BoxWriter.full("meta") { box in box.bytes(handler); box.bytes(BoxWriter.box("ilst", list)) })
    }
}

/// One subtitle track as 3GPP timed text (`tx3g`), which Apple's player and every other one reads: a run of
/// samples without a gap, empty ones between the cues.
struct MP4TextSamples {
    private(set) var runs: [(duration: UInt32, size: UInt32)] = []
    private(set) var data = Data()
    private var duration: Int64 = 0
    private let text: MP4Extras.Text

    init(_ text: MP4Extras.Text) {
        self.text = text
        var active: [SubtitleCue] = [], now: Int64 = 0
        func ticks(_ seconds: Double) -> Int64 { seconds.isFinite ? Int64((min(max(0, seconds), 366 * 86_400) * 1000).rounded()) : 0 }
        // Cues that overlap are shown together: the text changes whenever one begins or ends.
        let cues = text.cues.prefix(100_000).filter { ticks($0.end) > ticks($0.start) && !$0.text.isEmpty }.sorted { $0.start < $1.start }
        var next = 0
        while next < cues.count || !active.isEmpty {
            let begins = next < cues.count ? ticks(cues[next].start) : Int64.max
            let ends = active.map { ticks($0.end) }.min() ?? Int64.max
            let change = min(begins, ends)
            if change > now { append(active.map(\.text).joined(separator: "\n"), for: change - now); now = change }
            active.removeAll { ticks($0.end) <= now }
            while next < cues.count, ticks(cues[next].start) <= now {
                if ticks(cues[next].end) > now, active.count < 8 { active.append(cues[next]) }
                next += 1
            }
        }
        if data.count == runs.count * 2 { runs = []; data = Data() }
    }

    private mutating func append(_ string: String, for length: Int64) {
        let bytes = Data(subtitlePrefix(string[...], bytes: 4_000).utf8)
        data.append(contentsOf: [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)]); data.append(bytes)
        runs.append((UInt32(clamping: length), UInt32(bytes.count + 2))); duration += length
    }

    func trak(id: UInt32, offset: Int64, movieDuration: Int64) -> Data {
        let shown = UInt64(max(0, duration))
        let tkhd = BoxWriter.full("tkhd", version: 1, flags: text.forced ? 3 : 2) { box in
            box.u64(0); box.u64(0); box.u32(id); box.u32(0); box.u64(shown)
            box.zeros(8); box.u16(0); box.u16(2); box.u16(0); box.u16(0)
            for value: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] { box.u32(value) }
            box.u32(0); box.u32(0)
        }
        let mdhd = BoxWriter.full("mdhd", version: 1) { box in
            box.u64(0); box.u64(0); box.u32(1000); box.u64(shown)
            let letters = Array(MediaLanguage.code(text.language).utf8)
            box.u16(letters.count == 3 ? (UInt16(letters[0] &- 0x60) & 0x1F) << 10 | (UInt16(letters[1] &- 0x60) & 0x1F) << 5 | (UInt16(letters[2] &- 0x60) & 0x1F) : 0x55C4)
            box.u16(0)
        }
        let hdlr = BoxWriter.full("hdlr") { box in
            box.u32(0); box.fourCC("sbtl"); box.zeros(12); box.bytes(Data((text.name ?? "Subtitles").utf8.prefix(200))); box.u8(0)
        }
        let entry = BoxWriter.box("tx3g") { box in
            box.zeros(6); box.u16(1)
            box.u32(0); box.u8(1); box.u8(0xFF); box.u32(0)
            box.zeros(8)
            box.u16(0); box.u16(0); box.u16(1); box.u8(0); box.u8(18); box.u32(0xFFFF_FFFF)
            box.bytes(BoxWriter.box("ftab") { font in font.u16(1); font.u16(1); font.u8(10); font.bytes(Data("Sans-Serif".utf8)) })
        }
        let stsd = BoxWriter.full("stsd") { box in box.u32(1); box.bytes(entry) }
        let stts = BoxWriter.full("stts") { box in box.u32(UInt32(runs.count)); for run in runs { box.u32(1); box.u32(run.duration) } }
        let stsc = BoxWriter.full("stsc") { box in box.u32(1); box.u32(1); box.u32(UInt32(runs.count)); box.u32(1) }
        let stsz = BoxWriter.full("stsz") { box in box.u32(0); box.u32(UInt32(runs.count)); for run in runs { box.u32(run.size) } }
        let co64 = BoxWriter.full("co64") { box in box.u32(1); box.u64(UInt64(offset)) }
        let dinf = BoxWriter.box("dinf", BoxWriter.full("dref") { box in box.u32(1); box.bytes(BoxWriter.full("url ", flags: 1) { _ in }) })
        let stbl = BoxWriter.box("stbl", stsd + stts + stsc + stsz + co64)
        let minf = BoxWriter.box("minf", BoxWriter.full("nmhd") { _ in } + dinf + stbl)
        return BoxWriter.box("trak", tkhd + BoxWriter.box("mdia", mdhd + hdlr + minf))
    }
}
