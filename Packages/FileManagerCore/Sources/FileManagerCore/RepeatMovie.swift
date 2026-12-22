import Foundation

/// A bounded, seekable ISO-BMFF movie that contains many consecutive passes of
/// one short clip. Only its sample tables are expanded; the compressed mdat is
/// retained once and addressed modulo its length. No re-encoding or disk I/O.
/// Unsupported edit lists, tracks and sample tables deliberately fall back to
/// ordinary VLC playback instead of producing a subtly different movie.
public struct RepeatMovie: Sendable {
    public let header: Data
    public let payload: Data
    public let duration: Double
    /// Full source duration (including any muted audio tail), restored when
    /// returning from the visual-only repeat to the original movie.
    public let sourceDuration: Double
    public let repeats: Int
    /// True only when an explicitly muted playback opted to omit audio.
    public let omitsAudio: Bool
    public var length: UInt64 { UInt64(header.count) + UInt64(payload.count) * UInt64(repeats) }

    /// One decoded, edit-applied audio pass. Only used when compressed audio's
    /// encoder priming or trailing padding would otherwise force a per-pass seek.
    public struct PCM: Sendable {
        public let bytes: Data
        public let rate: Int
        public let channels: Int
        public init?(bytes: Data, rate: Int, channels: Int) {
            guard (8_000...48_000).contains(rate), (1...2).contains(channels),
                  !bytes.isEmpty, bytes.count % (channels * 2) == 0,
                  bytes.count <= (3 * rate + 1) * channels * 2 else { return nil }
            self.bytes = bytes; self.rate = rate; self.channels = channels
        }
    }

    public static let byteLimit = 32 * 1_048_576
    private static let maxSamples = 1_000_000
    private static let headerLimit = 16 * 1_048_576

    private struct Box {
        let type: String
        let body: Data
        let offset: Int
    }
    private static func invalid() -> FMError { .invalidData }
    private static func uint(_ data: Data, _ offset: Int, _ width: Int = 4) throws -> UInt64 {
        guard offset >= 0, width > 0, width <= 8, offset <= data.count - width else { throw invalid() }
        return data.withUnsafeBytes { raw in
            switch width {
            case 4: return UInt64(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            case 8: return UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
            default:
                var value: UInt64 = 0
                for i in offset..<(offset + width) { value = (value << 8) | UInt64(raw[i]) }
                return value
            }
        }
    }
    private static func int(_ data: Data, _ offset: Int, _ width: Int = 4) throws -> Int {
        guard let value = Int(exactly: try uint(data, offset, width)) else { throw invalid() }
        return value
    }
    private static func append(_ value: UInt64, width: Int = 4, to data: inout Data) throws {
        guard width > 0, width <= 8, width == 8 || value < (UInt64(1) << (width * 8)) else { throw invalid() }
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0.suffix(width)) }
    }
    private static func patch(_ data: inout Data, _ offset: Int, _ value: UInt64, _ width: Int = 4) throws {
        guard width > 0, width <= 8, offset >= 0, offset <= data.count - width,
              width == 8 || value < (UInt64(1) << (width * 8)) else { throw invalid() }
        data.withUnsafeMutableBytes { destination in
            withUnsafeBytes(of: value.bigEndian) { source in
                _ = memcpy(destination.baseAddress!.advanced(by: offset), source.baseAddress!.advanced(by: 8 - width), width)
            }
        }
    }
    private static func box(_ type: String, _ body: Data) throws -> Data {
        guard type.utf8.count == 4 else { throw invalid() }
        var data = Data(); try append(UInt64(body.count + 8), to: &data); data.append(contentsOf: type.utf8); data.append(body)
        return data
    }
    private static func boxes(_ data: Data) throws -> [Box] {
        var list: [Box] = [], offset = 0
        while offset < data.count {
            guard data.count - offset >= 8, list.count < 1024 else { throw invalid() }
            let size = try int(data, offset)
            let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let header = size == 1 ? 16 : 8
            let length = size == 0 ? data.count - offset : (size == 1 ? try int(data, offset + 8, 8) : size)
            guard length >= header, length <= data.count - offset else { throw invalid() }
            list.append(Box(type: type, body: data.subdata(in: (offset + header)..<(offset + length)), offset: offset + header))
            offset += length
        }
        return list
    }
    private static func one(_ boxes: [Box], _ type: String) throws -> Box {
        let matches = boxes.filter { $0.type == type }
        guard matches.count == 1, let first = matches.first else { throw invalid() }
        return first
    }

    private static func timeFields(_ data: Data, track: Bool = false) throws -> (scale: Int, duration: Int, width: Int) {
        switch try uint(data, 0, 1) {
        case 0: return (track ? 0 : 12, track ? 20 : 16, 4)
        case 1: return (track ? 0 : 20, track ? 28 : 24, 8)
        default: throw invalid()
        }
    }

    private static func table(_ body: Data, stride: Int) throws -> Int {
        let count = try int(body, 4)
        guard count <= maxSamples, body.count == 8 + count * stride else { throw invalid() }
        return count
    }

    /// Builds up to an hour of uninterrupted timestamps, bounded by sample count.
    /// The original duration must agree with VLC's duration; each track must
    /// have the same exact pass length (otherwise audio drift or edits can occur).
    public static func build(_ data: Data, expectedDuration: Double, maximumRepeats: Int = 1800, omitAudio: Bool = false, replacingAudio pcm: PCM? = nil) throws -> RepeatMovie {
        guard data.startIndex == 0, data.count <= byteLimit, expectedDuration.isFinite, expectedDuration > 0, expectedDuration <= 3,
              maximumRepeats >= 2, !(omitAudio && pcm != nil) else { throw invalid() }
        let root = try boxes(data)
        guard !root.contains(where: { ["moof", "mfra", "mvex"].contains($0.type) }) else { throw invalid() }
        let ftyp = try one(root, "ftyp"), moov = try one(root, "moov"), mdat = try one(root, "mdat")
        guard !mdat.body.isEmpty else { throw invalid() }
        var movie = try boxes(moov.body)
        guard !movie.contains(where: { $0.type == "mvex" }) else { throw invalid() }
        let mvhd = try one(movie, "mvhd"), mf = try timeFields(mvhd.body)
        let scale = try uint(mvhd.body, mf.scale), ticks = try uint(mvhd.body, mf.duration, mf.width)
        guard scale > 0, ticks > 0, ticks <= 3 * scale else { throw invalid() }
        let declared = Double(ticks) / Double(scale)
        guard abs(declared - expectedDuration) < (omitAudio ? 0.12 : 0.005) else { throw invalid() }
        let tracks = movie.filter { $0.type == "trak" }
        guard !tracks.isEmpty, tracks.count <= 8 else { throw invalid() }
        var totalSamples = 0, videos = 0, omittedAudio = false
        var videoPeriod: Double?
        var pcmTrack: Int?
        var omittedTracks = Set<Int>()
        for track in tracks {
            let mdia = try boxes(one(boxes(track.body), "mdia").body)
            let handler = try one(mdia, "hdlr").body
            guard handler.count >= 12 else { throw invalid() }
            let kind = String(decoding: handler[8..<12], as: UTF8.self)
            // A timecode track is not audio, picture or captions.
            // Common camera MOV/MP4 files carry these alongside the real tracks.
            // Never discard a subtitle, alternate picture or an unknown track.
            if kind == "tmcd" { omittedTracks.insert(track.offset); continue }
            guard kind == "vide" || kind == "soun" else { throw invalid() }
            if kind == "vide" {
                videos += 1
                let mdhd = try one(mdia, "mdhd").body, field = try timeFields(mdhd)
                let trackScale = try uint(mdhd, field.scale), trackTicks = try uint(mdhd, field.duration, field.width)
                guard trackScale > 0, trackTicks > 0, trackTicks <= trackScale * 3 else { throw invalid() }
                videoPeriod = Double(trackTicks) / Double(trackScale)
            }
            if kind == "soun", pcm != nil {
                guard pcmTrack == nil else { throw invalid() } // alternate tracks must survive
                pcmTrack = track.offset; continue
            }
            if kind == "soun", omitAudio { omittedAudio = true; omittedTracks.insert(track.offset); continue }
            let tables = try boxes(one(boxes(one(mdia, "minf").body), "stbl").body)
            let sizes = try one(tables, "stsz").body
            let count = try int(sizes, 8)
            guard count > 0, count <= 10_000, count <= maxSamples - totalSamples else { throw invalid() }
            totalSamples += count
        }
        guard videos == 1, totalSamples > 0, let period = videoPeriod, pcm == nil || pcmTrack != nil else { throw invalid() }
        // Movie headers are commonly rounded to milliseconds, and an AAC
        // track may extend a muted video by a partial packet. The visual
        // period is the exact video-track clock, not the rounded movie length.
        let tolerance = omittedAudio ? 0.12 : 1.0 / Double(scale) + 0.000_001
        guard abs(period - declared) <= tolerance, abs(period - expectedDuration) <= max(0.005, tolerance) else { throw invalid() }
        movie.removeAll { $0.type == "trak" && omittedTracks.contains($0.offset) }
        let repeatCount = min(maximumRepeats, maxSamples / totalSamples, Int(3600 / period))
        guard repeatCount >= 2 else { throw invalid() }
        var payload = mdat.body
        if let pcm {
            // The same stored chunk supplies each pass. Fractional sample boundaries
            // alternate floor/ceil lengths to keep the A/V clocks together indefinitely.
            let frames = Int(ceil(period * Double(pcm.rate)))
            let bytes = frames * pcm.channels * 2
            guard frames > 0, pcm.bytes.count >= bytes else { throw invalid() }
            payload.append(pcm.bytes.prefix(bytes))
        }
        let context = Context(repeats: repeatCount, period: period, movieScale: scale, payloadOffset: mdat.offset,
                              payloadCount: mdat.body.count, passBytes: payload.count)
        let prefix = try box(ftyp.type, ftyp.body)
        var fixups: [ChunkFixup] = []
        var header = prefix
        header.append(try rewriteMovie(movie, context: context, bodyStart: prefix.count + 8, pcmTrack: pcmTrack, pcm: pcm, fixups: &fixups))
        let base = header.count + 16
        guard base <= headerLimit else { throw invalid() }
        // The compressed payload address is known only after moov is complete. Do not parse,
        // validate and rebuild every expanded sample table a second time to learn that address.
        try header.withUnsafeMutableBytes { raw in
            for fixup in fixups { try fixup.fill(raw, base: base, context: context) }
        }
        try append(1, to: &header); header.append(contentsOf: "mdat".utf8)
        try append(UInt64(payload.count) * UInt64(repeatCount) + 16, width: 8, to: &header)
        guard header.count == base else { throw invalid() }
        return RepeatMovie(header: header, payload: payload, duration: period, sourceDuration: declared, repeats: repeatCount, omitsAudio: omittedAudio)
    }

    private struct Context {
        let repeats: Int
        let period: Double
        let movieScale: UInt64
        var movieDuration: UInt64 { UInt64((period * Double(movieScale) * Double(repeats)).rounded()) }
        func agrees(_ ticks: UInt64) -> Bool {
            abs(Double(ticks) / Double(movieScale) - period) <= 1.0 / Double(movieScale) + 0.000_001
        }
        let payloadOffset: Int
        let payloadCount: Int
        let passBytes: Int
        /// Include the largest legal header as a conservative address bound. A large virtual
        /// movie still uses co64 even though its single physical payload is at most 32 MiB.
        var chunkWidth: Int {
            UInt64(passBytes) * UInt64(repeats) + UInt64(headerLimit) <= UInt64(UInt32.max) ? 4 : 8
        }
    }

    /// One small patch plan per retained track, not one relocation object per virtual chunk.
    private struct ChunkFixup {
        let start: Int
        let offsets: [Int]
        func fill(_ raw: UnsafeMutableRawBufferPointer, base: Int, context: Context) throws {
            let width = context.chunkWidth, count = offsets.count * context.repeats
            guard start >= 0, start <= raw.count, count <= (raw.count - start) / width else { throw invalid() }
            var pointer = raw.baseAddress!.advanced(by: start)
            for pass in 0..<context.repeats {
                let passBase = UInt64(base) + UInt64(pass) * UInt64(context.passBytes)
                for relative in offsets {
                    let address = passBase + UInt64(relative)
                    // ISO boxes need not be word-aligned.
                    if width == 4 {
                        let value = UInt32(address).bigEndian
                        withUnsafeBytes(of: value) { _ = memcpy(pointer, $0.baseAddress!, 4) }
                    } else {
                        let value = address.bigEndian
                        withUnsafeBytes(of: value) { _ = memcpy(pointer, $0.baseAddress!, 8) }
                    }
                    pointer = pointer.advanced(by: width)
                }
            }
        }
    }

    private static func repeatDuration(_ body: Data, field: Int, width: Int, repeats: Int) throws -> Data {
        let old = try uint(body, field, width)
        let (value, overflow) = old.multipliedReportingOverflow(by: UInt64(repeats))
        guard !overflow else { throw invalid() }
        var copy = body; try patch(&copy, field, value, width); return copy
    }

    private static func rewriteMovie(_ movie: [Box], context c: Context, bodyStart: Int, pcmTrack: Int?, pcm: PCM?, fixups: inout [ChunkFixup]) throws -> Data {
        var result = Data()
        for child in movie {
            var body = child.body
            if child.type == "mvhd" {
                let f = try timeFields(body)
                try patch(&body, f.duration, c.movieDuration, f.width)
            } else if child.type == "trak", child.offset == pcmTrack, let pcm {
                body = try pcmTrackBody(child.body, pcm: pcm, context: c, bodyStart: bodyStart + result.count + 8, fixups: &fixups)
            } else if child.type == "trak" { body = try rewriteTrack(body, context: c, bodyStart: bodyStart + result.count + 8, fixups: &fixups) }
            else if child.type != "udta" { continue } // metadata is not needed for decoding
            result.append(try box(child.type, body))
        }
        return try box("moov", result)
    }

    /// A real seekable interleaved s16le audio track in the same input as the original video.
    /// No independent sound player to synchronize. Preserve the original audio identity,
    /// flags, volume and language; the decoded PCM has already had its source edits applied.
    private static func pcmTrackBody(_ input: Data, pcm: PCM, context c: Context, bodyStart: Int, fixups: inout [ChunkFixup]) throws -> Data {
        let track = try boxes(input), media = try boxes(one(track, "mdia").body)
        var tkhd = try one(track, "tkhd").body, mdhd = try one(media, "mdhd").body
        let t = try timeFields(tkhd, track: true), m = try timeFields(mdhd)
        let units = c.period * Double(pcm.rate), count = Int((units * Double(c.repeats)).rounded())
        guard count > 0, count <= Int(UInt32.max) else { throw invalid() }
        try patch(&tkhd, t.duration, c.movieDuration, t.width)
        try patch(&mdhd, m.scale, UInt64(pcm.rate))
        try patch(&mdhd, m.duration, UInt64(count), m.width)
        var out = try box("tkhd", tkhd), mdia = try box("mdhd", mdhd)
        mdia.append(try box("hdlr", one(media, "hdlr").body))
        var minf = try box("smhd", Data(count: 8))
        var dref = Data(count: 4); try append(1, to: &dref)
        dref.append(try box("url ", Data([0, 0, 0, 1])))
        minf.append(try box("dinf", box("dref", dref)))
        var entry = Data(count: 6); try append(1, width: 2, to: &entry)
        entry.append(Data(count: 8)) // QuickTime audio sample entry, version zero
        try append(UInt64(pcm.channels), width: 2, to: &entry); try append(16, width: 2, to: &entry)
        entry.append(Data(count: 4)); try append(UInt64(pcm.rate) << 16, to: &entry)
        var stsd = Data(count: 4); try append(1, to: &stsd); stsd.append(try box("sowt", entry))
        var stbl = try box("stsd", stsd), times = Data(count: 4)
        try append(1, to: &times); try append(UInt64(count), to: &times); try append(1, to: &times)
        stbl.append(try box("stts", times))
        var chunks = Data(count: 8), last = 0, lastCount = 0, runs = 0
        for pass in 1...c.repeats {
            let end = Int((units * Double(pass)).rounded()), n = end - last
            guard n > 0, n <= Int(ceil(units)) else { throw invalid() }
            if n != lastCount {
                try append(UInt64(pass), to: &chunks); try append(UInt64(n), to: &chunks); try append(1, to: &chunks)
                lastCount = n; runs += 1
            }
            last = end
        }
        try patch(&chunks, 4, UInt64(runs)); stbl.append(try box("stsc", chunks))
        var sizes = Data(count: 4); try append(UInt64(2 * pcm.channels), to: &sizes); try append(UInt64(count), to: &sizes)
        stbl.append(try box("stsz", sizes))
        // mdia, minf, stbl and chunk box headers, then chunk table version/count.
        let start = bodyStart + out.count + mdia.count + minf.count + stbl.count + 40
        var offsets = Data(count: 4); try append(UInt64(c.repeats), to: &offsets)
        offsets.append(Data(count: c.repeats * c.chunkWidth))
        fixups.append(ChunkFixup(start: start, offsets: [c.payloadCount]))
        stbl.append(try box(c.chunkWidth == 4 ? "stco" : "co64", offsets))
        minf.append(try box("stbl", stbl)); mdia.append(try box("minf", minf)); out.append(try box("mdia", mdia))
        return out
    }

    private static func rewriteTrack(_ data: Data, context c: Context, bodyStart: Int, fixups: inout [ChunkFixup]) throws -> Data {
        var result = Data()
        let children = try boxes(data)
        let tkhd = try one(children, "tkhd")
        let tf = try timeFields(tkhd.body, track: true)
        guard c.agrees(try uint(tkhd.body, tf.duration, tf.width)) else { throw invalid() }
        var mediaStart: Int64 = 0
        let editBoxes = children.filter { $0.type == "edts" }
        guard editBoxes.count <= 1 else { throw invalid() }
        if let edits = editBoxes.first {
            let edit = try one(boxes(edits.body), "elst").body
            let version = try uint(edit, 0, 1), width = version == 0 ? 4 : 8
            guard version <= 1, try int(edit, 4) == 1, edit.count == 8 + width * 2 + 4,
                  c.agrees(try uint(edit, 8, width)), try uint(edit, 8 + width * 2) == 0x10000 else { throw invalid() }
            let time = try uint(edit, 8 + width, width)
            guard time <= (width == 4 ? UInt64(Int32.max) : UInt64(Int64.max)) else { throw invalid() }
            mediaStart = Int64(time)
        }
        for child in children {
            var body = child.body
            switch child.type {
            case "tkhd": try patch(&body, tf.duration, c.movieDuration, tf.width)
            case "edts":
                let edits = try boxes(body)
                let edit = try one(edits, "elst").body
                let version = try uint(edit, 0, 1), w = version == 0 ? 4 : 8
                // Only the single rate-one edit of an untrimmed track. A
                // nonzero media start can account for reordered video frames.
                var expanded = edit
                try patch(&expanded, 8, c.movieDuration, w)
                body = try box("elst", expanded)
            case "mdia":
                let mediaStartInHeader = bodyStart + result.count + 8
                let contents = try boxes(body), mdhd = try one(contents, "mdhd"), mf = try timeFields(mdhd.body)
                let scale = try uint(mdhd.body, mf.scale), ticks = try uint(mdhd.body, mf.duration, mf.width)
                guard scale > 0, ticks > 0, ticks <= scale * 3,
                      abs(Double(ticks) / Double(scale) - c.period) < 0.000_000_01 else { throw invalid() }
                body = Data()
                for part in contents {
                    var value = part.body
                    if part.type == "mdhd" { value = try repeatDuration(value, field: mf.duration, width: mf.width, repeats: c.repeats) }
                    if part.type == "minf" {
                        let minfStart = mediaStartInHeader + body.count + 8
                        let list = try boxes(value)
                        let reference = try one(boxes(one(list, "dinf").body), "dref").body
                        guard reference.count >= 8, try int(reference, 4) == 1 else { throw invalid() }
                        let locations = try boxes(reference.subdata(in: 8..<reference.count))
                        guard locations.count == 1, let location = locations.first,
                              location.type == "url ", try uint(location.body, 0) == 1 else { throw invalid() }
                        value = Data()
                        for item in list {
                            let revised = item.type == "stbl" ? try rewriteTables(item.body, context: c, ticks: ticks, mediaStart: mediaStart,
                                bodyStart: minfStart + value.count + 8, fixups: &fixups) : item.body
                            value.append(try box(item.type, revised))
                        }
                    }
                    body.append(try box(part.type, value))
                }
            case "udta": break
            default: continue
            }
            result.append(try box(child.type, body))
        }
        return result
    }

    /// The first and last displayed samples must be exactly one pass apart,
    /// including reordered pictures. Reject hidden edits, overlaps and gaps
    /// instead of expanding them into a long timeline.
    private static func validatePresentation(_ tables: [Box], samples: Int, ticks: UInt64, mediaStart: Int64) throws {
        let time = try one(tables, "stts").body
        guard try uint(time, 0) == 0 else { throw invalid() }
        let count = try table(time, stride: 8)
        var lengths: [Int64] = []
        lengths.reserveCapacity(samples)
        for i in 0..<count {
            let n = try int(time, 8 + i * 8), delta = try uint(time, 12 + i * 8)
            guard n > 0, n <= samples - lengths.count, delta > 0 else { throw invalid() }
            lengths.append(contentsOf: repeatElement(Int64(delta), count: n))
        }
        guard lengths.count == samples, lengths.reduce(0, +) == Int64(ticks),
              mediaStart >= 0, mediaStart <= Int64(ticks) else { throw invalid() }
        var offsets: [Int64] = []
        if let composition = tables.first(where: { $0.type == "ctts" }) {
            let data = composition.body, version = try uint(data, 0, 1), runs = try table(data, stride: 8)
            guard version <= 1 else { throw invalid() }
            offsets.reserveCapacity(samples)
            for i in 0..<runs {
                let n = try int(data, 8 + i * 8), value = try uint(data, 12 + i * 8)
                guard n > 0, n <= samples - offsets.count else { throw invalid() }
                let offset = version == 0 ? Int64(value) : Int64(Int32(bitPattern: UInt32(value)))
                offsets.append(contentsOf: repeatElement(offset, count: n))
            }
            guard offsets.count == samples else { throw invalid() }
        }
        // DTS durations describe decode order. For reordered *variable*
        // frame-rate video they need not equal the displayed frame durations.
        // The actual PTS order determines presentation: preserve every PTS
        // exactly and require a unique, bounded series inside the single edit.
        var pts: [Int64] = [], decode: Int64 = 0
        pts.reserveCapacity(samples)
        for i in 0..<samples {
            pts.append(decode + (offsets.isEmpty ? 0 : offsets[i])); decode += lengths[i]
        }
        pts.sort()
        guard pts.first == mediaStart, let last = pts.last, last < mediaStart + Int64(ticks),
              zip(pts, pts.dropFirst()).allSatisfy({ $0 < $1 }) else { throw invalid() }
        // The last visible picture has a finite natural display interval;
        // don't turn an edited trailing gap into a repeated freeze.
        guard let longest = lengths.max(), mediaStart + Int64(ticks) - last <= longest * 2 else { throw invalid() }
    }

    private static func rewriteTables(_ input: Data, context c: Context, ticks: UInt64, mediaStart: Int64, bodyStart: Int, fixups: inout [ChunkFixup]) throws -> Data {
        let tables = try boxes(input)
        guard Set(tables.map(\.type)).count == tables.count,
              tables.allSatisfy({ ["stsd", "stts", "ctts", "stsc", "stsz", "stco", "co64", "stss", "sdtp"].contains($0.type) }) else { throw invalid() }
        let sizes = try one(tables, "stsz").body
        let fixed = try int(sizes, 4), samples = try int(sizes, 8)
        guard samples > 0, samples <= maxSamples / c.repeats,
              sizes.count == 12 + (fixed == 0 ? samples * 4 : 0) else { throw invalid() }
        try validatePresentation(tables, samples: samples, ticks: ticks, mediaStart: mediaStart)
        let chunkTables = tables.filter { $0.type == "stco" || $0.type == "co64" }
        guard chunkTables.count == 1, let chunks = chunkTables.first else { throw invalid() }
        let width = chunks.type == "stco" ? 4 : 8, chunkCount = try table(chunks.body, stride: width)
        let runs = try one(tables, "stsc").body, runCount = try table(runs, stride: 12)
        let desc = try one(tables, "stsd").body, descriptions = try int(desc, 4)
        guard chunkCount > 0, chunkCount <= samples, runCount > 0, runCount <= chunkCount, descriptions > 0 else { throw invalid() }
        let descriptionBoxes = try boxes(desc.subdata(in: 8..<desc.count))
        guard descriptionBoxes.count == descriptions,
              try descriptionBoxes.allSatisfy({ try uint($0.body, 6, 2) == 1 }) else { throw invalid() }
        var chunkOffsets: [Int] = [], shapes: [(first: Int, samples: Int, format: Int)] = [], sample = 0, run = 0, previousFirst = 0
        chunkOffsets.reserveCapacity(chunkCount); shapes.reserveCapacity(runCount)
        for index in 0..<runCount {
            let first = try int(runs, 8 + index * 12), count = try int(runs, 12 + index * 12), format = try int(runs, 16 + index * 12)
            guard first > previousFirst, first <= chunkCount, index != 0 || first == 1,
                  count > 0, format > 0, format <= descriptions else { throw invalid() }
            previousFirst = first
            if let last = shapes.last, last.samples == count, last.format == format { continue }
            shapes.append((first, count, format))
        }
        for index in 0..<chunkCount {
            if run + 1 < shapes.count, shapes[run + 1].first == index + 1 { run += 1 }
            let count = shapes[run].samples
            guard count <= samples - sample else { throw invalid() }
            let absolute = try int(chunks.body, 8 + index * width, width)
            guard absolute >= c.payloadOffset else { throw invalid() }
            let relative = absolute - c.payloadOffset
            var byteCount = 0
            for _ in 0..<count {
                let size = fixed == 0 ? try int(sizes, 12 + sample * 4) : fixed
                guard size > 0, size <= c.payloadCount - byteCount else { throw invalid() }
                byteCount += size; sample += 1
            }
            guard relative <= c.payloadCount - byteCount else { throw invalid() }
            chunkOffsets.append(relative)
        }
        guard sample == samples else { throw invalid() }
        var result = Data()
        for item in tables {
            var body = item.body, kind = item.type
            switch kind {
            case "stts", "ctts":
                let count = try table(body, stride: 8)
                var sum = 0, duration: UInt64 = 0
                var entries: [(UInt64, UInt64)] = []
                for i in 0..<count {
                    let n = try uint(body, 8 + i * 8), value = try uint(body, 12 + i * 8)
                    guard n > 0, n <= UInt64(samples - sum) else { throw invalid() }
                    sum += Int(n)
                    if kind == "stts" {
                        guard value > 0, n * value <= ticks - duration else { throw invalid() }
                        duration += n * value
                    }
                    if entries.last?.1 == value { entries[entries.count - 1].0 += n } else { entries.append((n, value)) }
                }
                guard sum == samples, kind != "stts" || duration == ticks,
                      let first = entries.first, let last = entries.last else { throw invalid() }
                let merges = first.1 == last.1
                let outCount = entries.count * c.repeats - (merges ? c.repeats - 1 : 0)
                guard bodyStart + result.count + 16 + outCount * 8 <= headerLimit else { throw invalid() }
                body = body.prefix(4); body.reserveCapacity(8 + outCount * 8)
                try append(UInt64(outCount), to: &body)
                func encode(_ pair: (UInt64, UInt64), to output: inout Data) throws {
                    try append(pair.0, to: &output); try append(pair.1, to: &output)
                }
                if entries.count == 1 { try encode((first.0 * UInt64(c.repeats), first.1), to: &body) }
                else if merges {
                    // Encode a pass only once; merge the adjacent equal runs at each seam.
                    var middle = Data()
                    for entry in entries.dropFirst().dropLast() { try encode(entry, to: &middle) }
                    var crossing = middle; try encode((first.0 + last.0, first.1), to: &crossing)
                    try encode(first, to: &body)
                    for _ in 1..<c.repeats { body.append(crossing) }
                    body.append(middle); try encode(last, to: &body)
                } else {
                    var pattern = Data(capacity: entries.count * 8)
                    for entry in entries { try encode(entry, to: &pattern) }
                    for _ in 0..<c.repeats { body.append(pattern) }
                }
            case "stsz":
                body = sizes.prefix(12)
                try patch(&body, 8, UInt64(samples * c.repeats))
                if fixed == 0 {
                    let pattern = sizes.dropFirst(12), size = 12 + pattern.count * c.repeats
                    guard bodyStart + result.count + 8 + size <= headerLimit else { throw invalid() }
                    body.reserveCapacity(size)
                    for _ in 0..<c.repeats { body.append(pattern) }
                }
            case "stsc":
                let first = shapes[0], last = shapes[shapes.count - 1]
                let merges = first.samples == last.samples && first.format == last.format
                let count = shapes.count * c.repeats - (merges ? c.repeats - 1 : 0)
                guard bodyStart + result.count + 16 + count * 12 <= headerLimit else { throw invalid() }
                body = runs.prefix(4); body.reserveCapacity(8 + count * 12)
                try append(UInt64(count), to: &body)
                // A normal one-run track needs just one entry, even for 1800 repeats.
                for pass in 0..<(shapes.count == 1 ? 1 : c.repeats) {
                    let start = merges && pass != 0 ? 1 : 0
                    for shape in shapes[start...] {
                        try append(UInt64(shape.first + pass * chunkCount), to: &body)
                        try append(UInt64(shape.samples), to: &body); try append(UInt64(shape.format), to: &body)
                    }
                }
            case "stco", "co64":
                let width = c.chunkWidth, count = chunkCount * c.repeats, start = bodyStart + result.count + 16
                guard start + count * width <= headerLimit else { throw invalid() }
                kind = width == 4 ? "stco" : "co64"
                body = chunks.body.prefix(4); try append(UInt64(count), to: &body)
                fixups.append(ChunkFixup(start: start, offsets: chunkOffsets))
                body.append(Data(count: count * width))
            case "stss":
                let count = try table(body, stride: 4)
                guard count > 0, try int(body, 8) == 1 else { throw invalid() }
                var keys: [Int] = [], previous = 0
                for i in 0..<count {
                    let key = try int(body, 8 + i * 4)
                    guard key > previous, key <= samples else { throw invalid() }
                    keys.append(key); previous = key
                }
                body = body.prefix(4); try append(UInt64(count * c.repeats), to: &body)
                for pass in 0..<c.repeats { for key in keys { try append(UInt64(key + pass * samples), to: &body) } }
            case "sdtp":
                guard body.count == samples + 4 else { throw invalid() }
                let original = body
                body = body.prefix(4)
                let pattern = original.dropFirst(4)
                body.reserveCapacity(4 + pattern.count * c.repeats)
                for _ in 0..<c.repeats { body.append(pattern) }
            default: break
            }
            result.append(try box(kind, body))
        }
        return result
    }

    /// Copies across header and virtual mdat boundaries without allocating a
    /// slice or materializing the repeated movie.
    public func read(offset: UInt64, into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard count > 0, offset < length else { return 0 }
        var at = offset, done = 0
        let wanted = Int(min(UInt64(count), length - offset))
        while done < wanted {
            let bytes: Data, index: Int
            if at < UInt64(header.count) { bytes = header; index = Int(at) }
            else { bytes = payload; index = Int((at - UInt64(header.count)) % UInt64(payload.count)) }
            let take = min(wanted - done, bytes.count - index)
            bytes.withUnsafeBytes { raw in buffer.advanced(by: done).update(from: raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: index), count: take) }
            done += take; at += UInt64(take)
        }
        return done
    }
}
