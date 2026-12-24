import Foundation

/// WebM and Matroska as the web's players use them: VP8, VP9 or AV1 pictures and Opus sound, read from start to
/// end without seeking. Segments and clusters may have no size (live), and a new header in between (a player
/// changed the quality) starts a new sample description. What MP4 cannot carry faithfully is refused, so the
/// original file is kept: Vorbis, laced or compressed packets, and codecs that store pictures out of order.
public final class WebMSampleSource: MediaSampleSource {
    public private(set) var tracks: [MediaTrack] = []
    private let input: BufferedByteSource
    private let regions: [Int64]
    /// Other tracks are passed over, whatever is in them.
    private let kinds: Set<MediaTrackKind>
    /// Nanoseconds of a tick.
    private var scale = 1_000_000.0
    private var cluster: Int64 = 0
    private var bindings: [UInt64: Binding] = [:]
    private var ended = false

    private struct Binding {
        var output: Int
        /// Nil until the first key frame has told what the codec data did not.
        var description: Int?
        var entry: WebMTrackEntry
    }

    static let pictureScale: UInt32 = 90_000, soundScale: UInt32 = 48_000

    public init(_ bytes: MediaByteSource, discontinuities: [Int64] = [], kinds: Set<MediaTrackKind> = [.video, .audio]) {
        input = BufferedByteSource(bytes); self.kinds = kinds
        regions = discontinuities.sorted()
    }

    public func next() throws -> MediaSample? {
        while !ended {
            guard let head = try EBML.head(input) else { ended = true; return nil }
            let position = input.position
            try input.skip(Int64(head.length))
            switch head.id {
            case EBML.segment, EBML.cluster: continue   // entered: what is inside follows
            case EBML.header:
                bindings = [:]; scale = 1_000_000; cluster = 0
                try input.skip(head.known())
            case EBML.info:
                for field in try EBML.fields(body(head)) where field.id == EBML.timeScale { scale = Double(try field.integer()) }
                guard (1_000...1_000_000_000).contains(scale) else { throw FMError.invalidData }
            case EBML.tracks: try begin(body(head))
            case EBML.clusterTime:
                guard let time = Int64(exactly: try EBML.Field(id: head.id, body: body(head)).integer()), time < 1 << 46 else { throw FMError.invalidData }
                cluster = time
            case EBML.simpleBlock:
                if let sample = try sample(body(head), sync: nil, length: nil, at: position) { return sample }
            case EBML.blockGroup:
                let fields = try EBML.fields(body(head))
                guard let block = fields.first(where: { $0.id == EBML.block }) else { continue }
                let length = try fields.first { $0.id == EBML.blockLength }?.integer()
                if let sample = try sample(block.body, sync: !fields.contains { $0.id == EBML.reference }, length: length, at: position) { return sample }
            default: try input.skip(head.known())
            }
        }
        return nil
    }

    private func body(_ head: EBML.Head) throws -> Data {
        let size = head.known()
        guard size <= 128 * 1_048_576 else { throw FMError.tooLarge }
        let data = try input.read(Int(size))
        guard data.count == Int(size) else { throw FMError.invalidData }
        return data
    }

    private func begin(_ table: Data) throws {
        bindings = [:]
        for field in try EBML.fields(table) where field.id == EBML.entry {
            let entry = try WebMTrackEntry(field.body)
            guard let kind = entry.kind, kinds.contains(kind) else { continue }
            guard !entry.encoded else { throw FMError.unsupported("This WebM file is encrypted or packed in a way that cannot be joined.") }
            guard bindings[entry.number] == nil, bindings.count < 32 else { throw FMError.invalidData }
            // The same kind of track goes on after a new header: one track with another description.
            let used = Set(bindings.values.map(\.output))
            let output = tracks.indices.first { tracks[$0].kind == kind && !used.contains($0) } ?? tracks.count
            if output == tracks.count {
                tracks.append(MediaTrack(kind: kind, timescale: kind == .audio ? Self.soundScale : Self.pictureScale, language: entry.language))
            }
            tracks[output].width = max(tracks[output].width, entry.width); tracks[output].height = max(tracks[output].height, entry.height)
            var binding = Binding(output: output, entry: entry)
            if let made = try entry.sampleEntry(firstFrame: nil) { binding.description = describe(made, output) }
            bindings[entry.number] = binding
        }
    }

    private func describe(_ entry: Data, _ output: Int) -> Int {
        if let known = tracks[output].descriptions.firstIndex(of: entry) { return known }
        tracks[output].descriptions.append(entry)
        return tracks[output].descriptions.count - 1
    }

    private func sample(_ block: Data, sync: Bool?, length: UInt64?, at position: Int64) throws -> MediaSample? {
        guard let (number, size) = EBML.size(block, at: 0), let number, block.count > size + 3 else { throw FMError.invalidData }
        guard var binding = bindings[number] else { return nil }
        let start = block.startIndex + size
        let relative = Int64(Int16(bitPattern: UInt16(block[start]) << 8 | UInt16(block[start + 1]))), flags = block[start + 2]
        guard flags & 0x06 == 0 else { throw FMError.unsupported("This WebM file packs several sounds into one block, which cannot be joined.") }
        let data = block.subdata(in: (start + 3)..<block.endIndex)
        let key = sync ?? (flags & 0x80 != 0)
        if binding.description == nil {
            // Pictures before the first key frame cannot be shown.
            guard key else { return nil }
            guard let made = try binding.entry.sampleEntry(firstFrame: data) else { throw FMError.unsupported("The format of this WebM file could not be read.") }
            binding.description = describe(made, binding.output); bindings[number] = binding
        }
        guard let description = binding.description else { return nil }
        let clock = Double(tracks[binding.output].timescale), sound = tracks[binding.output].kind == .audio
        let time = (Double(cluster + relative) * scale / 1e9 * clock).rounded()
        guard time.isFinite, abs(time) < Double(Int64(1) << 60) else { throw FMError.invalidData }
        var duration = sound ? OpusPacket.length(data) : 0
        if duration == 0, let length { duration = UInt32(clamping: Int64(min(1e9, Double(length) * scale / 1e9 * clock))) }
        var low = 0, high = regions.count
        while low < high { let middle = (low + high) / 2; if regions[middle] <= position { low = middle + 1 } else { high = middle } }
        return MediaSample(track: binding.output, dts: Int64(time), cts: 0, duration: duration, sync: sound || key, description: description, region: low, data: data)
    }
}

/// The elements of a Matroska file.
enum EBML {
    static let header: UInt64 = 0x1A45DFA3, segment: UInt64 = 0x18538067, info: UInt64 = 0x1549A966, tracks: UInt64 = 0x1654AE6B, cluster: UInt64 = 0x1F43B675
    static let timeScale: UInt64 = 0x2AD7B1, entry: UInt64 = 0xAE, clusterTime: UInt64 = 0xE7
    static let simpleBlock: UInt64 = 0xA3, blockGroup: UInt64 = 0xA0, block: UInt64 = 0xA1, blockLength: UInt64 = 0x9B, reference: UInt64 = 0xFB

    struct Head {
        var id: UInt64
        /// Nil: unknown, it ends where the next element of its level begins.
        var size: Int64?
        /// Bytes of the id and the size.
        var length: Int
        func known() -> Int64 { size ?? 0 }
    }
    struct Field {
        var id: UInt64
        var body: Data
        func integer() throws -> UInt64 { guard body.count <= 8 else { throw FMError.invalidData }; return body.reduce(0) { $0 << 8 | UInt64($1) } }
        func real() throws -> Double {
            switch body.count {
            case 0: return 0
            case 4: return Double(Float(bitPattern: UInt32(try integer())))
            case 8: return Double(bitPattern: try integer())
            default: throw FMError.invalidData
            }
        }
    }

    /// An element's id with its length marker.
    static func id(_ data: Data, at offset: Int) -> (UInt64, Int)? {
        guard offset < data.count else { return nil }
        let first = data[data.startIndex + offset], length = first.leadingZeroBitCount + 1
        guard length <= 4, offset + length <= data.count else { return nil }
        return ((0..<length).reduce(UInt64(0)) { $0 << 8 | UInt64(data[data.startIndex + offset + $1]) }, length)
    }
    /// A number without its length marker; nil inside: unknown.
    static func size(_ data: Data, at offset: Int) -> (UInt64?, Int)? {
        guard offset < data.count else { return nil }
        let first = data[data.startIndex + offset], length = first.leadingZeroBitCount + 1
        guard length <= 8, offset + length <= data.count else { return nil }
        var value = UInt64(first) & (UInt64(0xFF) >> UInt64(length))
        for index in 1..<max(1, length) { value = value << 8 | UInt64(data[data.startIndex + offset + index]) }
        return (value == (UInt64(1) << UInt64(7 * length)) - 1 ? nil : value, length)
    }
    /// The head at the start of `data`: nil when there are too few bytes to tell.
    static func head(_ data: Data) throws -> Head? {
        guard let first = data.first else { return nil }
        guard first.leadingZeroBitCount < 4 else { throw FMError.invalidData }
        guard let (id, idLength) = id(data, at: 0) else { return nil }
        guard idLength < data.count else { return nil }
        guard data[data.startIndex + idLength] != 0 else { throw FMError.invalidData }
        guard let (size, sizeLength) = size(data, at: idLength) else { return nil }
        if let size {
            guard size <= UInt64(DownloadPolicy.maximum) else { throw FMError.tooLarge }
            return Head(id: id, size: Int64(size), length: idLength + sizeLength)
        }
        guard id == segment || id == cluster else { throw FMError.invalidData }
        return Head(id: id, size: nil, length: idLength + sizeLength)
    }
    static func head(_ input: BufferedByteSource) throws -> Head? {
        let bytes = try input.peek(12)
        guard !bytes.isEmpty else { return nil }
        guard let head = try head(bytes) else { throw FMError.invalidData }
        return head
    }
    static func fields(_ data: Data) throws -> [Field] {
        var result: [Field] = [], at = 0
        while at < data.count {
            guard result.count < 10_000, let (id, idLength) = id(data, at: at), let (size, sizeLength) = size(data, at: at + idLength), let size else { throw FMError.invalidData }
            let start = at + idLength + sizeLength
            guard size <= UInt64(data.count - start) else { throw FMError.invalidData }
            result.append(Field(id: id, body: data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + Int(size)))))
            at = start + Int(size)
        }
        return result
    }
}

/// One entry of the track table, and the MP4 sample description it becomes.
struct WebMTrackEntry {
    var number: UInt64 = 0
    var type: UInt64 = 0
    var codec = ""
    var record = Data()
    var width = 0, height = 0
    var channels = 2
    var language = "und"
    /// Compressed or encrypted packets.
    var encoded = false
    var color = Color()
    struct Color { var primaries: UInt8 = 2, transfer: UInt8 = 2, matrix: UInt8 = 2, full = false }

    init(_ body: Data) throws {
        for field in try EBML.fields(body) {
            switch field.id {
            case 0xD7: number = try field.integer()
            case 0x83: type = try field.integer()
            case 0x86: codec = String(decoding: field.body.prefix(64).prefix { $0 != 0 }, as: UTF8.self)
            case 0x63A2: record = field.body
            case 0x6D80: encoded = !(try EBML.fields(field.body)).isEmpty
            case 0x22B59C: language = String(decoding: field.body.prefix(16).prefix { $0 != 0 }, as: UTF8.self)
            case 0xE0:
                for item in try EBML.fields(field.body) {
                    if item.id == 0xB0 { width = Int(clamping: try item.integer()) }
                    if item.id == 0xBA { height = Int(clamping: try item.integer()) }
                    if item.id == 0x55B0 {
                        for part in try EBML.fields(item.body) {
                            switch part.id {
                            case 0x55B1: color.matrix = UInt8(clamping: try part.integer())
                            case 0x55B9: color.full = try part.integer() == 2
                            case 0x55BA: color.transfer = UInt8(clamping: try part.integer())
                            case 0x55BB: color.primaries = UInt8(clamping: try part.integer())
                            default: break
                            }
                        }
                    }
                }
            case 0xE1: for item in try EBML.fields(field.body) where item.id == 0x9F { channels = Int(clamping: try item.integer()) }
            default: break
            }
        }
        guard number > 0, width <= 32_768, height <= 32_768, channels <= 255 else { throw FMError.invalidData }
    }

    var kind: MediaTrackKind? { type == 1 ? .video : type == 2 ? .audio : nil }

    /// The MP4 description, or nil when the first key frame is needed for it.
    func sampleEntry(firstFrame: Data?) throws -> Data? {
        let size = VideoDimensions(width: width, height: height)
        switch codec {
        case "V_VP9":
            var facts = VP9Facts(record: record)
            if facts == nil, let firstFrame { facts = VP9Facts(frame: firstFrame) }
            guard var facts else { return nil }
            if facts.level == 0 { facts.level = VP9Facts.level(width: width, height: height) }
            return SampleEntries.visual("vp09", size: size, children: [Self.vpcC(facts, color), colr])
        case "V_VP8":
            return SampleEntries.visual("vp08", size: size, children: [Self.vpcC(VP9Facts(profile: 0, level: 0, depth: 8, chroma: 1), color)])
        case "V_AV1":
            guard record.count >= 4, record.first == 0x81 else { throw FMError.unsupported("This AV1 video does not describe itself.") }
            return SampleEntries.visual("av01", size: size, children: [BoxWriter.box("av1C", record), colr])
        case "A_OPUS":
            guard let specific = OpusPacket.dOps(record, channels: channels) else { throw FMError.invalidData }
            return SampleEntries.audio("Opus", channels: channels, sampleRate: 48_000, children: [specific])
        default: throw FMError.unsupported("WebM with \(codec.split(separator: "_", maxSplits: 1).last.map(String.init) ?? "this format") cannot be joined into an MP4.")
        }
    }
    private var colr: Data {
        guard color.primaries != 2 || color.transfer != 2 || color.matrix != 2 else { return Data() }
        return BoxWriter.box("colr") { box in
            box.fourCC("nclx"); box.u16(UInt16(color.primaries)); box.u16(UInt16(color.transfer)); box.u16(UInt16(color.matrix)); box.u8(color.full ? 0x80 : 0)
        }
    }
    private static func vpcC(_ facts: VP9Facts, _ color: Color) -> Data {
        BoxWriter.full("vpcC", version: 1) { box in
            box.u8(facts.profile); box.u8(facts.level)
            box.u8(facts.depth << 4 | facts.chroma << 1 | (color.full ? 1 : 0))
            box.u8(color.primaries); box.u8(color.transfer); box.u8(color.matrix); box.u16(0)
        }
    }
}

/// What a VP9 decoder has to know beforehand.
struct VP9Facts: Equatable {
    var profile: UInt8, level: UInt8, depth: UInt8
    /// 1: 4:2:0 with chroma beside luma, 2: 4:2:2, 3: 4:4:4.
    var chroma: UInt8

    init(profile: UInt8, level: UInt8, depth: UInt8, chroma: UInt8) { self.profile = profile; self.level = level; self.depth = depth; self.chroma = chroma }

    /// WebM's codec data: a list of (id, length, value).
    init?(record: Data) {
        guard !record.isEmpty else { return nil }
        self.init(profile: 0, level: 0, depth: 8, chroma: 1)
        var at = record.startIndex, named = false
        while at + 2 < record.endIndex {
            guard record[at + 1] == 1 else { return nil }
            let value = record[at + 2]
            switch record[at] {
            case 1: guard value <= 3 else { return nil }; profile = value; named = true
            case 2: level = value
            case 3: guard [8, 10, 12].contains(value) else { return nil }; depth = value
            case 4: guard value <= 3 else { return nil }; chroma = value
            default: break
            }
            at += 3
        }
        guard named else { return nil }
    }

    /// The uncompressed header of a key frame.
    init?(frame: Data) {
        var bits = PlainBits(frame.prefix(16))
        guard bits.take(2) == 2 else { return nil }
        let low = bits.take(1), high = bits.take(1), profile = UInt8(high << 1 | low)
        if profile == 3, bits.take(1) != 0 { return nil }
        guard bits.take(1) == 0, bits.take(1) == 0 else { return nil }   // shows an earlier picture, or no key frame
        _ = bits.take(2)
        guard bits.take(24) == 0x498342 else { return nil }
        let depth: UInt8 = profile >= 2 ? (bits.take(1) == 1 ? 12 : 10) : 8
        var chroma: UInt8 = 1
        if bits.take(3) != 7 {
            _ = bits.take(1)
            if profile == 1 || profile == 3 { chroma = bits.take(1) == 0 ? 3 : bits.take(1) == 0 ? 2 : 1 }
        } else { chroma = 3 }
        guard bits.good else { return nil }
        self.init(profile: profile, level: 0, depth: depth, chroma: chroma)
    }

    /// The smallest level whose pictures are this large; the frame rate is not known here.
    static func level(width: Int, height: Int) -> UInt8 {
        let size = max(0, width) * max(0, height)
        for (limit, level) in [(36_864, 10), (73_728, 11), (122_880, 20), (245_760, 21), (552_960, 30), (983_040, 31), (2_228_224, 41), (8_912_896, 51), (35_651_584, 61)] where size <= limit { return UInt8(level) }
        return 62
    }
}

private struct PlainBits {
    private let bytes: [UInt8]
    private var bit = 0
    private(set) var good = true
    init(_ data: Data) { bytes = [UInt8](data) }
    mutating func take(_ count: Int) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<count {
            guard bit < bytes.count * 8 else { good = false; return 0 }
            value = value << 1 | UInt32(bytes[bit / 8] >> UInt8(7 - bit % 8) & 1)
            bit += 1
        }
        return value
    }
}

enum OpusPacket {
    /// Length in 48,000ths of a second (RFC 6716, 3.1); zero when it cannot be told.
    static func length(_ data: Data) -> UInt32 {
        guard let first = data.first else { return 0 }
        let config = Int(first >> 3)
        let frame: UInt32 = config < 12 ? [480, 960, 1_920, 2_880][config % 4] : config < 16 ? [480, 960][config % 2] : [120, 240, 480, 960][config % 4]
        let count: UInt32
        switch first & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default: guard data.count > 1 else { return 0 }; count = UInt32(data[data.startIndex + 1] & 0x3F)
        }
        let total = frame * count
        return total <= 5_760 ? total : 0
    }
    /// The MP4 record made from WebM's `OpusHead`, whose numbers are the other way around.
    static func dOps(_ head: Data, channels: Int) -> Data? {
        let bytes = [UInt8](head)
        guard bytes.count >= 19, bytes.starts(with: Array("OpusHead".utf8)), bytes[8] & 0xF0 == 0, bytes[9] > 0 else { return nil }
        let family = bytes[18]
        guard family == 0 ? bytes[9] <= 2 : bytes.count >= 21 + Int(bytes[9]) else { return nil }
        return BoxWriter.box("dOps") { box in
            box.u8(0); box.u8(bytes[9])
            box.u8(bytes[11]); box.u8(bytes[10])
            for index in [15, 14, 13, 12] { box.u8(bytes[index]) }
            box.u8(bytes[17]); box.u8(bytes[16]); box.u8(family)
            if family != 0 { box.bytes(Data(bytes[19..<(21 + Int(bytes[9]))])) }
        }
    }
}
