import Foundation

/// The same single timeline for WebM and MKV clips, which Apple's decoder does not open and VLC
/// would have to seek or open again at every turn. The packets are kept as they are; every pass
/// has its own cluster times (`Stamp`).
extension RepeatMovie {
    /// Any clip this can repeat, by what the file is rather than what it is called. WebM and MKV
    /// keep their own compressed sound.
    public static func make(_ data: Data, expectedDuration: Double, maximumRepeats: Int = 1800, omitAudio: Bool = false, replacingAudio pcm: PCM? = nil) throws -> RepeatMovie {
        guard isMatroska(data) else {
            return try build(data, expectedDuration: expectedDuration, maximumRepeats: maximumRepeats, omitAudio: omitAudio, replacingAudio: pcm)
        }
        guard data.startIndex == 0, data.count <= byteLimit, expectedDuration.isFinite, expectedDuration > 0, expectedDuration <= longest + slack, maximumRepeats >= 2 else { throw invalid() }
        return try matroska(data, expectedDuration: expectedDuration, maximumRepeats: maximumRepeats, omitAudio: omitAudio)
    }
    public static func isMatroska(_ data: Data) -> Bool { data.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) }

    private enum ID {
        static let segment: UInt64 = 0x18538067, info: UInt64 = 0x1549A966, tracks: UInt64 = 0x1654AE6B, cluster: UInt64 = 0x1F43B675
        static let scale: UInt64 = 0x2AD7B1, duration: UInt64 = 0x4489, entry: UInt64 = 0xAE, number: UInt64 = 0xD7, type: UInt64 = 0x83
        static let codec: UInt64 = 0x86, codecData: UInt64 = 0x63A2, frame: UInt64 = 0x23E383, encodings: UInt64 = 0x6D80
        static let time: UInt64 = 0xE7, simple: UInt64 = 0xA3, group: UInt64 = 0xA0, block: UInt64 = 0xA1, blockTime: UInt64 = 0x9B, reference: UInt64 = 0xFB
        /// Elements that begin at the top of the segment: one of these ends a cluster of unknown size.
        static let top: Set<UInt64> = [info, tracks, cluster, 0x114D9B74, 0x1C53BB6B, 0x1254C367, 0x1043A770, 0x1941A469]
    }

    private struct Element { let id: UInt64; let start: Int; let body: Range<Int> }

    /// A variable-length number: an id keeps its length marker, a size does not. Nil size: unknown.
    private static func number(_ data: Data, at offset: Int, end: Int, id: Bool) throws -> (value: UInt64?, length: Int) {
        guard offset < end else { throw invalid() }
        let first = data[offset], length = first.leadingZeroBitCount + 1
        guard length <= (id ? 4 : 8), length <= end - offset else { throw invalid() }
        var value = id ? UInt64(first) : UInt64(first) & (UInt64(0xFF) >> UInt64(length))
        for i in 1..<max(1, length) { value = value << 8 | UInt64(data[offset + i]) }
        if !id, value == (UInt64(1) << UInt64(7 * length)) - 1 { return (nil, length) }
        return (value, length)
    }

    private static func elements(_ data: Data, _ range: Range<Int>, topLevel: Bool = false) throws -> [Element] {
        var list: [Element] = [], at = range.lowerBound
        while at < range.upperBound {
            guard list.count < 100_000 else { throw invalid() }
            let id = try number(data, at: at, end: range.upperBound, id: true), size = try number(data, at: at + id.length, end: range.upperBound, id: false)
            let body = at + id.length + size.length
            let stop: Int
            if let value = size.value {
                guard value <= UInt64(range.upperBound - body) else { throw invalid() }
                stop = body + Int(value)
            } else if topLevel, id.value == ID.cluster {
                // Written live: the cluster ends where the next element of the segment begins.
                var next = body
                while next < range.upperBound {
                    let inner = try number(data, at: next, end: range.upperBound, id: true)
                    if let value = inner.value, ID.top.contains(value) { break }
                    guard let length = try number(data, at: next + inner.length, end: range.upperBound, id: false).value else { throw invalid() }
                    let head = inner.length + (try number(data, at: next + inner.length, end: range.upperBound, id: false).length)
                    guard length <= UInt64(range.upperBound - next - head) else { throw invalid() }
                    next += head + Int(length)
                }
                stop = next
            } else { stop = range.upperBound }
            list.append(Element(id: id.value ?? 0, start: at, body: body..<stop))
            at = stop
        }
        return list
    }

    private static func integer(_ data: Data, _ range: Range<Int>) throws -> UInt64 {
        guard range.count <= 8 else { throw invalid() }
        return data[range].reduce(0) { $0 << 8 | UInt64($1) }
    }
    private static func element(_ id: UInt64, _ body: Data) -> Data {
        var data = Data()
        for shift in stride(from: 24, through: 0, by: -8) { let byte = UInt8(truncatingIfNeeded: id >> UInt64(shift)); if !data.isEmpty || byte != 0 { data.append(byte) } }
        // Sizes are written in full so the place of everything after them is known beforehand.
        data.append(contentsOf: withUnsafeBytes(of: (UInt64(1) << 56 | UInt64(body.count)).bigEndian, Array.init)); data.append(body)
        return data
    }

    private struct Packet { let raw: Range<Int>; let track: UInt64; let time: Int64; let length: Int64?; let sync: Bool; let data: Range<Int> }
    private struct Track { let entry: Range<Int>; let start: Int; let number: UInt64; let codec: String; let record: Data; let frame: Double? }

    private static func matroska(_ data: Data, expectedDuration: Double, maximumRepeats: Int, omitAudio: Bool) throws -> RepeatMovie {
        let root = try elements(data, 0..<data.count)
        guard root.count >= 2, let segment = root.first(where: { $0.id == ID.segment }) else { throw invalid() }
        let parts = try elements(data, segment.body, topLevel: true)
        guard let info = parts.first(where: { $0.id == ID.info }), let table = parts.first(where: { $0.id == ID.tracks }) else { throw invalid() }
        var scale: UInt64 = 1_000_000
        for item in try elements(data, info.body) where item.id == ID.scale { scale = try integer(data, item.body) }
        guard scale >= 1_000, scale <= 100_000_000 else { throw invalid() }
        let second = 1_000_000_000 / Double(scale)

        var video: [Track] = [], sound: [Track] = []
        for item in try elements(data, table.body) where item.id == ID.entry {
            var number: UInt64 = 0, type: UInt64 = 0, codec = "", record = Data(), frame: Double?
            for field in try elements(data, item.body) {
                switch field.id {
                case ID.number: number = try integer(data, field.body)
                case ID.type: type = try integer(data, field.body)
                case ID.codec: codec = String(decoding: data[field.body], as: UTF8.self)
                case ID.codecData: record = data.subdata(in: field.body)
                case ID.frame: frame = Double(try integer(data, field.body)) / Double(scale)
                case ID.encodings: throw invalid()   // compressed or encrypted packets
                default: break
                }
            }
            let track = Track(entry: item.body, start: item.start, number: number, codec: codec, record: record, frame: frame)
            switch type { case 1: video.append(track); case 2: sound.append(track); default: throw invalid() }
        }
        guard video.count == 1, let picture = video.first else { throw invalid() }
        let kept = Set([picture.number] + (omitAudio ? [] : sound.map(\.number)))

        // Every packet, cluster by cluster.
        var clusters: [(time: Int64, packets: [Packet])] = [], total = 0
        for part in parts where part.id == ID.cluster {
            var time: Int64?, packets: [Packet] = []
            for item in try elements(data, part.body) {
                if item.id == ID.time { guard let value = Int64(exactly: try integer(data, item.body)), value < 1 << 40 else { throw invalid() }; time = value; continue }
                guard item.id == ID.simple || item.id == ID.group else { continue }
                guard let time else { throw invalid() }
                var body = item.body, length: Int64?, sync = true
                if item.id == ID.group {
                    let fields = try elements(data, item.body)
                    guard let block = fields.first(where: { $0.id == ID.block }) else { throw invalid() }
                    body = block.body
                    if let span = fields.first(where: { $0.id == ID.blockTime }) { length = Int64(exactly: try integer(data, span.body)) }
                    sync = !fields.contains { $0.id == ID.reference }
                }
                let track = try number(data, at: body.lowerBound, end: body.upperBound, id: false), head = body.lowerBound + track.length
                guard let value = track.value, body.upperBound - head > 3 else { throw invalid() }
                if item.id == ID.simple { sync = data[head + 2] & 0x80 != 0 }
                guard kept.contains(value) else { continue }
                let relative = Int64(Int16(bitPattern: UInt16(data[head]) << 8 | UInt16(data[head + 1])))
                packets.append(Packet(raw: item.start..<item.body.upperBound, track: value, time: time + relative, length: length, sync: sync, data: (head + 3)..<body.upperBound))
            }
            if let time, !packets.isEmpty { clusters.append((time, packets)); total += packets.count }
            guard total <= 100_000 else { throw invalid() }
        }
        let shown = clusters.flatMap { $0.packets.filter { $0.track == picture.number } }
        let times = shown.map(\.time).sorted()
        guard let first = times.first, let last = times.last, times.count > 1, let opening = shown.first, opening.sync,
              zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else { throw invalid() }
        if picture.codec == "V_MPEG4/ISO/AVC" || picture.codec == "V_MPEGH/ISO/HEVC" {
            guard ClipStart.clean(data.subdata(in: opening.data), hevc: picture.codec.hasSuffix("HEVC"), record: picture.record) else { throw invalid() }
        }
        // Millisecond times wobble around the real frame length: the average is closer than the last step.
        let step = picture.frame ?? shown.first { $0.time == last }?.length.map(Double.init) ?? Double(last - first) / Double(times.count - 1)
        var units = (Double(last - first) + step).rounded()
        let rest = (expectedDuration * second).rounded()
        guard units / second <= longest, units <= rest + (slack * second) else { throw invalid() }
        if rest > units + slack * second { units = rest }   // the last picture waits for the sound
        guard units >= 1 else { throw invalid() }
        let period = UInt64(units), base = clusters.map(\.time).min() ?? 0

        // One pass: the clusters again, each with a time that moves on from pass to pass.
        var payload = Data(), stamps: [Stamp] = []
        for cluster in clusters {
            var body = Data([UInt8(ID.time), 0x88]) + Data(count: 8)
            for packet in cluster.packets {
                // Sound past the end of the pass would play over the next one.
                if packet.track != picture.number, Double(packet.time - first) >= units - 1 { continue }
                body.append(data[packet.raw])
            }
            let written = element(ID.cluster, body)
            stamps.append(Stamp(offset: payload.count + 12 + 2, first: UInt64(cluster.time - base)))
            payload.append(written)
        }
        let repeats = min(maximumRepeats, maxSamples / total, Int(3600 * second / units))
        guard repeats >= 2, payload.count <= byteLimit else { throw invalid() }

        var facts = element(ID.scale, Data(withUnsafeBytes(of: scale.bigEndian, Array.init)))
        facts.append(element(ID.duration, Data(withUnsafeBytes(of: (units * Double(repeats)).bitPattern.bigEndian, Array.init))))
        for name: UInt64 in [0x4D80, 0x5741] { facts.append(element(name, Data("File Manager".utf8))) }
        var entries = Data()
        for track in video + (omitAudio ? [] : sound) { entries.append(element(ID.entry, data.subdata(in: track.entry))) }
        let head = element(ID.info, facts) + element(ID.tracks, entries)
        var header = data.subdata(in: 0..<segment.start)
        header.append(contentsOf: [0x18, 0x53, 0x80, 0x67])
        header.append(contentsOf: withUnsafeBytes(of: (UInt64(1) << 56 | (UInt64(head.count) + UInt64(payload.count) * UInt64(repeats))).bigEndian, Array.init))
        header.append(head)
        return RepeatMovie(header: header, payload: payload, duration: units / second, sourceDuration: expectedDuration, repeats: repeats,
                           omitsAudio: omitAudio && !sound.isEmpty, stamps: stamps, stampStep: period)
    }
}
