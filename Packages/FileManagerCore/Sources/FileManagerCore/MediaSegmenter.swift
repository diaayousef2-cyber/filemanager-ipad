import Foundation

/// The media is encrypted for a key system: nothing of it is kept.
public struct ProtectedMedia: LocalizedError {
    public init() {}
    public var errorDescription: String? { "This video is protected by DRM and can’t be saved." }
}

/// Cuts the bytes a page's player hands to one of its buffers (Media Source Extensions) into whole pieces: the
/// header that describes a quality, and segments with their place on the timeline. Works on the container alone,
/// MP4 fragments or WebM clusters, whatever the site and however the player cuts its appends.
public struct MediaSegmenter: Sendable {
    public enum Container: String, Codable, Sendable { case mp4, webm }
    public struct Header: Codable, Hashable, Sendable {
        public var container: Container
        public var width: Int, height: Int
        public var video: Bool, audio: Bool
    }
    public enum Piece: Sendable {
        case header(Header, Data)
        case segment(Data, start: Double, end: Double)
    }
    /// A single box or cluster larger than this is refused.
    static let limit = 256 * 1_048_576

    private var buffer = Data()
    private var container: Container?
    /// Bytes of something unneeded still to come.
    private var skipping: Int64 = 0

    // MP4
    private struct Track: Sendable { var scale: Double, video: Bool, duration: UInt32 }
    private var tracks: [UInt32: Track] = [:]
    private var kind = Data(), fragment = Data()
    private var times: (start: Double, end: Double)?
    private var ends: [UInt32: Double] = [:]

    // WebM
    private var opening = Data(), openingInfo: Header?, scale = 1_000_000.0, picture: UInt64?
    private var open: Data?

    public init() {}

    /// The player gave up what it was in the middle of (`abort()`).
    public mutating func reset() {
        buffer = Data(); skipping = 0; kind = Data(); fragment = Data(); times = nil; open = nil
    }

    /// `offset`: what the player adds to every time (`timestampOffset`); written into the pieces.
    public mutating func append(_ data: Data, offset: Double = 0) throws -> [Piece] {
        guard data.count <= Self.limit - buffer.count else { throw FMError.tooLarge }
        guard offset.isFinite, abs(offset) < 1e9 else { throw FMError.invalidData }
        buffer.append(data)
        var result: [Piece] = [], at = 0
        defer { if at > 0 { buffer = at == buffer.count ? Data() : buffer.subdata(in: (buffer.startIndex + at)..<buffer.endIndex) } }
        while at < buffer.count {
            if skipping > 0 { let step = min(skipping, Int64(buffer.count - at)); skipping -= step; at += Int(step); continue }
            let rest = buffer[(buffer.startIndex + at)...]
            if fragment.isEmpty, open == nil {
                guard rest.count >= 8 else { break }
                container = rest.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) ? .webm : container ?? .mp4
            }
            let used = container == .webm ? try element(rest, offset, &result) : try box(rest, offset, &result)
            guard let used else { break }
            at += used
        }
        return result
    }

    /// Nothing more comes: a cluster without a size ends here.
    public mutating func finish(offset: Double = 0) throws -> [Piece] {
        guard let body = open else { return [] }
        open = nil
        return try cluster(body, offset).map { [$0] } ?? []
    }

    // MARK: MP4

    private mutating func box(_ data: Data, _ offset: Double, _ result: inout [Piece]) throws -> Int? {
        guard data.count >= 8 else { return nil }
        var reader = MP4ByteReader(data.prefix(16))
        var size = Int64(try reader.u32()), head = 8
        let type = try reader.fourCC()
        guard type.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) else { throw FMError.invalidData }
        if size == 1 { guard data.count >= 16 else { return nil }; size = Int64(bitPattern: try reader.u64()); head = 16 }
        guard size >= Int64(head) else { throw FMError.invalidData }
        let wanted = ["ftyp", "moov", "moof", "mdat"].contains(type) || !fragment.isEmpty
        guard wanted else {
            // Indexes, events and padding between segments.
            guard size <= DownloadPolicy.maximum else { throw FMError.tooLarge }
            let step = min(size, Int64(data.count)); skipping = size - step; return Int(step)
        }
        guard size <= Int64(Self.limit) else { throw FMError.tooLarge }
        guard Int64(data.count) >= size else { return nil }
        let whole = data.subdata(in: data.startIndex..<(data.startIndex + Int(size)))
        switch type {
        case "ftyp": kind = whole; fragment = Data()
        case "moov":
            fragment = Data()
            guard kind.count <= Self.limit - whole.count else { throw FMError.tooLarge }
            result.append(.header(try describe(whole.dropFirst(head)), kind + whole)); kind = Data()
        case "moof":
            guard !tracks.isEmpty else { throw FMError.invalidData }
            var moved = whole
            times = try measure(&moved, head: head, offset: offset); fragment = moved
        case "mdat" where !fragment.isEmpty:
            guard whole.count <= Self.limit - fragment.count else { throw FMError.tooLarge }
            fragment.append(whole)
            if let times, times.end > times.start { result.append(.segment(fragment, start: times.start, end: times.end)) }
            fragment = Data(); times = nil
        default: if !fragment.isEmpty {
            guard whole.count <= Self.limit - fragment.count else { throw FMError.tooLarge }
            fragment.append(whole)
        }
        }
        return Int(size)
    }

    /// The boxes directly inside `data`, with the place of their bodies in it.
    private static func boxes(_ data: Data) throws -> [(type: String, body: Range<Int>)] {
        var result: [(String, Range<Int>)] = [], at = data.startIndex
        while at + 8 <= data.endIndex {
            var reader = MP4ByteReader(data[at..<min(data.endIndex, at + 16)])
            var size = Int(try reader.u32()), head = 8
            let type = try reader.fourCC()
            if size == 1 { size = Int(clamping: try reader.u64()); head = 16 } else if size == 0 { size = data.endIndex - at }
            guard size >= head, size <= data.endIndex - at, result.count < 10_000 else { throw FMError.invalidData }
            result.append((type, (at + head)..<(at + size)))
            at += size
        }
        return result
    }

    private mutating func describe(_ moov: Data) throws -> Header {
        var header = Header(container: .mp4, width: 0, height: 0, video: false, audio: false)
        tracks = [:]; ends = [:]
        let parts = try Self.boxes(moov)
        guard !parts.contains(where: { $0.type == "pssh" }) else { throw ProtectedMedia() }
        for part in parts where part.type == "trak" {
            var id: UInt32 = 0, scale: UInt32 = 0, handler = "", width = 0, height = 0
            for item in try Self.boxes(moov[part.body]) {
                if item.type == "tkhd" {
                    var reader = MP4ByteReader(moov[item.body])
                    let version = try reader.u8(); _ = try reader.u24()
                    if version == 1 { _ = try reader.u64(); _ = try reader.u64() } else { _ = try reader.u64() }
                    id = try reader.u32()
                    guard item.body.count >= 8 else { throw FMError.invalidData }
                    var size = MP4ByteReader(moov[(item.body.upperBound - 8)..<item.body.upperBound])
                    width = Int(try size.u32() >> 16); height = Int(try size.u32() >> 16)
                } else if item.type == "mdia" {
                    for field in try Self.boxes(moov[item.body]) {
                        var reader = MP4ByteReader(moov[field.body])
                        if field.type == "mdhd" {
                            let version = try reader.u8(); _ = try reader.u24()
                            if version == 1 { _ = try reader.u64(); _ = try reader.u64() } else { _ = try reader.u64() }
                            scale = try reader.u32()
                        } else if field.type == "hdlr" { _ = try reader.u64(); handler = try reader.fourCC() }
                        else if field.type == "minf" { try Self.refuseEncrypted(moov[field.body]) }
                    }
                }
            }
            guard id > 0, scale > 0, tracks.count < 32 else { throw FMError.invalidData }
            tracks[id] = Track(scale: Double(scale), video: handler == "vide", duration: 0)
            if handler == "vide" { header.video = true; header.width = max(header.width, width); header.height = max(header.height, height) }
            if handler == "soun" { header.audio = true }
        }
        for part in parts where part.type == "mvex" {
            for item in try Self.boxes(moov[part.body]) where item.type == "trex" {
                var reader = MP4ByteReader(moov[item.body])
                _ = try reader.u32(); let id = try reader.u32(); _ = try reader.u32()
                tracks[id]?.duration = try reader.u32()
            }
        }
        guard header.video || header.audio else { throw FMError.invalidData }
        return header
    }
    private static func refuseEncrypted(_ minf: Data) throws {
        for part in try boxes(minf) where part.type == "stbl" {
            for item in try boxes(minf[part.body]) where item.type == "stsd" && item.body.count > 8 {
                for entry in try boxes(minf[(item.body.lowerBound + 8)..<item.body.upperBound]) where entry.type.hasPrefix("enc") { throw ProtectedMedia() }
            }
        }
    }

    /// When a fragment plays; moves its times by `offset`.
    private mutating func measure(_ moof: inout Data, head: Int, offset: Double) throws -> (start: Double, end: Double) {
        var found: (start: Double, end: Double)?, pictures = false, patches: [(place: Int, bytes: Data)] = []
        let body = moof[(moof.startIndex + head)...]
        for part in try Self.boxes(body) where part.type == "traf" {
            var samples = 0
            var id: UInt32 = 0, usual: UInt32?, base: UInt64?, total: UInt64 = 0, stamp: (place: Int, wide: Bool)?
            for item in try Self.boxes(body[part.body]) {
                var reader = MP4ByteReader(body[item.body])
                switch item.type {
                case "tfhd":
                    _ = try reader.u8(); let flags = try reader.u24(); id = try reader.u32()
                    if flags & 0x01 != 0 { _ = try reader.u64() }
                    if flags & 0x02 != 0 { _ = try reader.u32() }
                    if flags & 0x08 != 0 { usual = try reader.u32() }
                case "tfdt":
                    let wide = try reader.u8() == 1; _ = try reader.u24()
                    base = wide ? try reader.u64() : UInt64(try reader.u32()); stamp = (item.body.lowerBound + 4, wide)
                case "trun":
                    _ = try reader.u8(); let flags = try reader.u24(), count = Int(try reader.u32())
                    guard count <= 1_000_000 - samples else { throw FMError.tooLarge }; samples += count
                    if flags & 0x01 != 0 { _ = try reader.u32() }
                    if flags & 0x04 != 0 { _ = try reader.u32() }
                    let each = usual ?? tracks[id]?.duration ?? 0
                    if flags & 0x100 == 0 { total += UInt64(each) * UInt64(count) } else {
                        for _ in 0..<count {
                            total += UInt64(try reader.u32())
                            for bit: UInt32 in [0x200, 0x400, 0x800] where flags & bit != 0 { _ = try reader.u32() }
                        }
                    }
                case "senc": throw ProtectedMedia()
                default: break
                }
            }
            guard let track = tracks[id] else { continue }
            var start = (base.map { Double($0) / track.scale + offset }) ?? ends[id] ?? offset
            if let base, let stamp, offset != 0 {
                let moved = (Double(base) + offset * track.scale).rounded()
                guard moved.isFinite, moved > -track.scale, moved < 9e18 else { throw FMError.invalidData }
                let value = UInt64(max(0, moved))
                if stamp.wide { patches.append((stamp.place, withUnsafeBytes(of: value.bigEndian) { Data($0) })) }
                else { guard let small = UInt32(exactly: value) else { throw FMError.invalidData }; patches.append((stamp.place, withUnsafeBytes(of: small.bigEndian) { Data($0) })) }
                start = Double(value) / track.scale
            }
            let end = start + Double(total) / track.scale
            ends[id] = end
            if found == nil || track.video && !pictures { found = (start, end); pictures = track.video }
        }
        for patch in patches { moof.replaceSubrange(patch.place..<(patch.place + patch.bytes.count), with: patch.bytes) }
        guard let found, found.start.isFinite, found.end.isFinite else { throw FMError.invalidData }
        return found
    }

    // MARK: WebM

    private static let anySize = Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    private static let top: Set<UInt64> = [EBML.header, EBML.segment, EBML.info, EBML.tracks, EBML.cluster, 0x114D9B74, 0x1C53BB6B, 0x1254C367, 0x1043A770, 0x1941A469]

    private mutating func element(_ data: Data, _ offset: Double, _ result: inout [Piece]) throws -> Int? {
        guard let head = try EBML.head(Data(data.prefix(12))) else { return nil }
        if let body = open {
            // Inside a cluster that did not say how long it is.
            if Self.top.contains(head.id) {
                open = nil
                if let piece = try cluster(body, offset) { result.append(piece) }
                return try element(data, offset, &result)
            }
            let size = Int64(head.length) + head.known()
            guard Int64(body.count) + size <= Int64(Self.limit) else { throw FMError.tooLarge }
            guard Int64(data.count) >= size else { return nil }
            open?.append(data.prefix(Int(size)))
            return Int(size)
        }
        if head.id == EBML.segment {
            guard opening.count <= Self.limit - 4 - Self.anySize.count else { throw FMError.tooLarge }
            opening.append(Data([0x18, 0x53, 0x80, 0x67])); opening.append(Self.anySize)
            return head.length
        }
        if head.id == EBML.cluster, head.size == nil { try announce(&result); open = Data(); return head.length }
        let size = Int64(head.length) + head.known()
        guard [EBML.header, EBML.info, EBML.tracks, EBML.cluster].contains(head.id) else {
            let step = min(size, Int64(data.count)); skipping = size - step; return Int(step)
        }
        guard size <= Int64(Self.limit) else { throw FMError.tooLarge }
        guard Int64(data.count) >= size else { return nil }
        let whole = data.subdata(in: data.startIndex..<(data.startIndex + Int(size))), body = whole.subdata(in: head.length..<whole.count)
        switch head.id {
        case EBML.header: opening = whole; openingInfo = nil; scale = 1_000_000; picture = nil
        case EBML.info:
            for field in try EBML.fields(body) where field.id == EBML.timeScale { scale = Double(try field.integer()) }
            guard (1_000...1_000_000_000).contains(scale) else { throw FMError.invalidData }
            guard whole.count <= Self.limit - opening.count else { throw FMError.tooLarge }
            opening.append(whole)
        case EBML.tracks:
            var header = Header(container: .webm, width: 0, height: 0, video: false, audio: false)
            for field in try EBML.fields(body) where field.id == EBML.entry {
                let entry = try WebMTrackEntry(field.body)
                guard !entry.encoded else { throw ProtectedMedia() }
                if entry.kind == .video { header.video = true; header.width = max(header.width, entry.width); header.height = max(header.height, entry.height); picture = picture ?? entry.number }
                if entry.kind == .audio { header.audio = true }
            }
            guard header.video || header.audio else { throw FMError.invalidData }
            guard whole.count <= Self.limit - opening.count else { throw FMError.tooLarge }
            openingInfo = header; opening.append(whole)
        default:
            try announce(&result)
            if let piece = try cluster(body, offset) { result.append(piece) }
        }
        return Int(size)
    }

    /// The header goes out once, in front of the first cluster after it.
    private mutating func announce(_ result: inout [Piece]) throws {
        guard let info = openingInfo else { if opening.isEmpty { return }; throw FMError.invalidData }
        result.append(.header(info, opening)); opening = Data(); openingInfo = nil
    }

    private func cluster(_ body: Data, _ offset: Double) throws -> Piece? {
        struct Span { var first = Int64.max, last = Int64.min, count = 0, length: Int64 = 0 }
        // The pictures tell the time; sound alone (at the end) does where there are none.
        var base: UInt64 = 0, pictures = Span(), all = Span(), rest = Data()
        for field in try EBML.fields(body) {
            if field.id == EBML.clusterTime { base = try field.integer(); continue }
            var block = field.id == EBML.simpleBlock ? field.body : nil, own: Int64 = 0
            if field.id == EBML.blockGroup {
                for item in try EBML.fields(field.body) {
                    if item.id == EBML.block { block = item.body }
                    if item.id == EBML.blockLength { own = Int64(min(1 << 40, try item.integer())) }
                }
            }
            rest.append(Self.element(field.id, field.body))
            guard let block, let (number, size) = EBML.size(block, at: 0), block.count > size + 2 else { continue }
            let relative = Int64(Int16(bitPattern: UInt16(block[block.startIndex + size]) << 8 | UInt16(block[block.startIndex + size + 1])))
            func note(_ span: inout Span) {
                span.first = min(span.first, relative); span.count += 1
                if relative >= span.last { span.last = relative; span.length = own }
            }
            note(&all)
            if number == picture { note(&pictures) }
        }
        let span = pictures.count > 0 ? pictures : all
        guard span.count > 0, base < 1 << 46 else { return nil }
        let first = span.first, last = span.last, count = span.count
        var length = span.length
        let moved = (Double(base) + offset * 1e9 / scale).rounded()
        guard moved > -1e6, moved < 1e15 else { throw FMError.invalidData }
        let time = UInt64(max(0, moved))
        if length == 0 { length = count > 1 ? max(1, (last - first) / Int64(count - 1)) : Int64(max(1, 0.02 * 1e9 / scale)) }
        var data = Data([0x1F, 0x43, 0xB6, 0x75]), inner = Self.element(EBML.clusterTime, withUnsafeBytes(of: time.bigEndian) { Data($0) })
        inner.append(rest)
        data.append(Self.size(inner.count)); data.append(inner)
        let unit = scale / 1e9
        return .segment(data, start: Double(Int64(time) + first) * unit, end: Double(Int64(time) + last + length) * unit)
    }

    private static func size(_ count: Int) -> Data { withUnsafeBytes(of: (UInt64(1) << 56 | UInt64(count)).bigEndian) { Data($0) } }
    private static func element(_ id: UInt64, _ body: Data) -> Data {
        var data = Data()
        for shift in stride(from: 24, through: 0, by: -8) { let byte = UInt8(truncatingIfNeeded: id >> UInt64(shift)); if !data.isEmpty || byte != 0 { data.append(byte) } }
        data.append(size(body.count)); data.append(body)
        return data
    }
}

/// What has been collected of one track of a player, in the order it came. The bytes are in a spool; this knows
/// where, for which time, and in which quality, so a download can be stopped, continued and put in order.
public struct CapturedTrack: Codable, Sendable {
    public struct Header: Codable, Sendable { public var info: MediaSegmenter.Header; public var offset: Int64; public var length: Int }
    public struct Segment: Codable, Sendable { public var header: Int; public var offset: Int64; public var length: Int; public var start: Double; public var end: Double }
    public private(set) var headers: [Header] = []
    public private(set) var segments: [Segment] = []
    /// Bytes of the spool that belong to it.
    public private(set) var length: Int64 = 0
    private var current: Int?
    // Derived from accepted segments, never journalled. The common chronological stream
    // needs neither a growing scan on append nor repeated sorts to tell the UI its progress.
    private var chronological = true, contiguous = true
    private var furthestEnd = -Double.infinity, lastEnd = 0.0, linearSeconds = 0.0
    private var bestHeader: Int?, minHeight = Int.max

    private mutating func note(_ segment: Segment) {
        let info = headers[segment.header].info
        if let bestHeader, headers[bestHeader].info.container != info.container { chronological = false }
        // What is within the rounding of two times is no overlap.
        if let last = segments.last, segment.start < last.start || segment.start < furthestEnd - Self.slack(last) { chronological = false }
        if segment.start > lastEnd + Self.tolerance { contiguous = false }
        if bestHeader.map({ headers[$0].info.height < info.height }) ?? true { bestHeader = segment.header }
        minHeight = min(minHeight, info.height)
        furthestEnd = max(furthestEnd, segment.end); lastEnd = max(lastEnd, segment.end)
        linearSeconds += segment.end - segment.start
    }
    /// Gaps shorter than this are rounding, not missing media.
    public static let tolerance = 0.2
    /// Two pieces may overlap this much: a twentieth of a second, and never half of a piece. (Some players hand
    /// over every picture by itself.)
    private static func slack(_ segment: Segment) -> Double { min(0.05, (segment.end - segment.start) / 2) }

    public init() {}

    private enum CodingKeys: String, CodingKey { case headers, segments, length, current }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        length = try c.decode(Int64.self, forKey: .length)
        guard (0...DownloadPolicy.maximum).contains(length) else { throw FMError.invalidData }
        var headerList = try c.nestedUnkeyedContainer(forKey: .headers)
        guard headerList.count.map({ $0 <= 500_000 }) != false else { throw FMError.tooLarge }
        if let count = headerList.count { headers.reserveCapacity(count) }
        while !headerList.isAtEnd {
            guard headers.count < 500_000 else { throw FMError.tooLarge }
            headers.append(try headerList.decode(Header.self))
        }
        current = try c.decodeIfPresent(Int.self, forKey: .current)
        guard current.map(headers.indices.contains) != false else { throw FMError.invalidData }
        var list = try c.nestedUnkeyedContainer(forKey: .segments)
        guard list.count.map({ $0 <= 500_000 }) != false else { throw FMError.invalidData }
        if let count = list.count { segments.reserveCapacity(count) }
        var header = 0, next: Int64 = 0
        // Headers and media are appended to one spool, interleaved. Check both sorted
        // sequences in one linear pass without allocating another array or reading the payload.
        func valid(_ h: Header) -> Bool {
            h.length > 0 && h.offset == next && Int64(h.length) <= length - next &&
                (0...Int.max / 10).contains(h.info.height) && h.info.width >= 0
        }
        while !list.isAtEnd {
            guard segments.count < 500_000 else { throw FMError.invalidData }
            let s = try list.decode(Segment.self)
            while header < headers.count && headers[header].offset < s.offset {
                let h = headers[header]; guard valid(h) else { throw FMError.invalidData }
                next += Int64(h.length); header += 1
            }
            guard s.header >= 0, s.header < header, s.offset == next, s.length > 0,
                  Int64(s.length) <= length - next, s.start.isFinite, s.end.isFinite, s.start < s.end,
                  max(abs(s.start), abs(s.end)) < Double(Int.max) / 16 else { throw FMError.invalidData }
            next += Int64(s.length); note(s); segments.append(s)
        }
        while header < headers.count {
            let h = headers[header]; guard valid(h) else { throw FMError.invalidData }
            next += Int64(h.length); header += 1
        }
        guard next == length else { throw FMError.invalidData }
    }

    /// Notes a piece; false when it is there already, in the same or a better quality, and need not be written.
    public mutating func add(_ piece: MediaSegmenter.Piece) -> Bool {
        add(piece, writing: { _ in })
    }

    /// Decide once, then write before publishing offsets. A thrown write leaves the in-memory
    /// index untouched without copying its (potentially large) segment array for rollback.
    public mutating func add(_ piece: MediaSegmenter.Piece, writing: (Data) throws -> Void) rethrows -> Bool {
        switch piece {
        case .header(let info, let data):
            guard headers.count < 500_000, !data.isEmpty, Int64(data.count) <= DownloadPolicy.maximum - length,
                  (0...Int.max / 10).contains(info.height), info.width >= 0 else { return false }
            try writing(data)
            headers.append(Header(info: info, offset: length, length: data.count)); current = headers.count - 1
            length += Int64(data.count)
            return true
        case .segment(let data, let start, let end):
            guard let current, end.isFinite, start.isFinite, end > start, max(abs(start), abs(end)) < Double(Int.max) / 16,
                  !data.isEmpty, Int64(data.count) <= DownloadPolicy.maximum - length, segments.count < 500_000 else { return false }
            let height = headers[current].info.height, container = headers[current].info.container
            var open = start
            if start < furthestEnd {
                for known in segments where known.end > start && known.start < end && headers[known.header].info.container == container && headers[known.header].info.height >= height {
                    if known.start <= open + 0.05 { open = max(open, known.end) }
                }
            }
            guard open < end - min(0.05, (end - start) / 2) else { return false }
            try writing(data)
            let segment = Segment(header: current, offset: length, length: data.count, start: start, end: end)
            note(segment); segments.append(segment); length += Int64(data.count)
            return true
        }
    }

    public var container: MediaSegmenter.Container? {
        if chronological { return bestHeader.map { headers[$0].info.container } }
        var seconds: [MediaSegmenter.Container: Double] = [:]
        for segment in segments { seconds[headers[segment.header].info.container, default: 0] += segment.end - segment.start }
        return seconds.max { $0.value < $1.value }?.key
    }
    public var info: MediaSegmenter.Header? {
        if chronological { return bestHeader.map { headers[$0].info } }
        return ordered().lazy.map { headers[$0.header].info }.max { $0.height < $1.height }
    }

    /// The pieces to use, in time order, without overlap; the better picture where there are two.
    public func ordered() -> [Segment] {
        if chronological { return segments }
        guard let container else { return [] }
        var result: [Segment] = []
        for segment in segments.filter({ headers[$0.header].info.container == container }).sorted(by: { ($0.start, $0.offset) < ($1.start, $1.offset) }) {
            while let last = result.last, segment.start < last.end - Self.slack(last) {
                guard headers[segment.header].info.height > headers[last.header].info.height, segment.start <= last.start + 0.05 || segment.end >= last.end else { break }
                result.removeLast()
            }
            if let last = result.last, segment.start < last.end - Self.slack(last) { continue }
            result.append(segment)
        }
        return result
    }
    /// What is missing before `duration`.
    public func gaps(until duration: Double) -> [Range<Double>] {
        if chronological && contiguous { return duration.isFinite && duration > lastEnd + Self.tolerance ? [lastEnd..<duration] : [] }
        var result: [Range<Double>] = [], at = 0.0
        for segment in ordered() {
            if segment.start > at + Self.tolerance, segment.start > at { result.append(at..<segment.start) }
            at = max(at, segment.end)
        }
        if duration.isFinite, duration > at + Self.tolerance { result.append(at..<duration) }
        return result
    }
    /// Parts in a smaller picture than the rest: players begin small and get better once they know the network.
    public func weak() -> [Range<Double>] {
        if chronological, let bestHeader, minHeight * 10 >= headers[bestHeader].info.height * 9 { return [] }
        let parts = ordered(), best = parts.map { headers[$0.header].info.height }.max() ?? 0
        var result: [Range<Double>] = []
        for part in parts where headers[part.header].info.height * 10 < best * 9 {
            if let last = result.last, part.start < last.upperBound + Self.tolerance { result[result.count - 1] = last.lowerBound..<max(last.upperBound, part.end) }
            else { result.append(part.start..<part.end) }
        }
        return result
    }
    public var seconds: Double { chronological ? linearSeconds : ordered().reduce(0) { $0 + $1.end - $1.start } }

    /// The parts of the spool that make one readable stream: a header in front of every change of quality.
    public func slices() -> [(offset: Int64, length: Int)] {
        var result: [(Int64, Int)] = [], header = -1
        for segment in ordered() {
            if segment.header != header { header = segment.header; result.append((headers[header].offset, headers[header].length)) }
            result.append((segment.offset, segment.length))
        }
        return result
    }
}

/// Parts of a stored stream, read one after another. Going back opens the stream again: what a player loaded
/// out of order is little.
public final class SliceSource: MediaByteSource {
    private let open: () throws -> MediaByteSource
    private let slices: [(offset: Int64, length: Int)]
    private var source: MediaByteSource?, position: Int64 = 0
    private var index = 0, used = 0
    public init(_ slices: [(offset: Int64, length: Int)], open: @escaping () throws -> MediaByteSource) { self.slices = slices; self.open = open }

    public func read(_ count: Int) throws -> Data {
        while index < slices.count, used == slices[index].length { index += 1; used = 0 }
        guard index < slices.count, count > 0 else { return Data() }
        let wanted = slices[index].offset + Int64(used)
        if source == nil || wanted < position { source = try open(); position = 0 }
        guard let source else { throw FMError.invalidData }
        while position < wanted {
            let skipped = try source.read(Int(min(4 * 1_048_576, wanted - position)))
            guard !skipped.isEmpty else { throw FMError.invalidData }
            position += Int64(skipped.count)
        }
        let data = try source.read(min(count, slices[index].length - used))
        guard !data.isEmpty else { throw FMError.invalidData }
        used += data.count; position += Int64(data.count)
        return data
    }
}
