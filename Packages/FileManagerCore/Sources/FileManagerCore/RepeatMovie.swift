import Foundation

/// Many consecutive passes of one short clip as a single seekable file, so a decoder that plays it
/// never meets an end, a seek or a second input: one timeline, one decoder, no switch.
///
/// One pass is kept in memory, still compressed, and addressed again and again; only the small
/// index before it is written out for every pass. Nothing is re-encoded and nothing reaches disk.
///
/// The clip's own tables are read into plain samples and written again, so what players tolerate
/// but a strict copy would not is fine here: sound a little longer or shorter than the picture,
/// data and timecode tracks, several media blocks, extra index boxes. What would show something
/// other than the clip (a trimmed recording, a first picture that is not a clean start) is refused.
public struct RepeatMovie: Sendable {
    /// Clips up to this long play as one timeline.
    public static let longest = 30.0
    /// The whole clip stays in memory while it plays.
    public static let byteLimit = 64 * 1_048_576
    /// Sound may end this much before or after the picture without changing the length of a pass.
    static let slack = 0.15
    static let maxSamples = 1_000_000
    static let headerLimit = 16 * 1_048_576

    public let header: Data
    public let payload: Data
    /// One pass, in seconds of the picture's own clock.
    public let duration: Double
    /// The whole file's length, restored when playback returns to the file itself.
    public let sourceDuration: Double
    public let repeats: Int
    /// The clip has sound that is not in this source (only when that was asked for).
    public let omitsAudio: Bool
    public var length: UInt64 { UInt64(header.count) + UInt64(payload.count) * UInt64(repeats) }

    /// A big-endian 8-byte time inside the payload that moves on by `step` with every pass
    /// (Matroska keeps its times beside the pictures; MP4 keeps them in the index).
    struct Stamp: Sendable { let offset: Int; let first: UInt64 }
    let stamps: [Stamp]
    let stampStep: UInt64

    init(header: Data, payload: Data, duration: Double, sourceDuration: Double, repeats: Int, omitsAudio: Bool, stamps: [Stamp] = [], stampStep: UInt64 = 0) {
        self.header = header; self.payload = payload; self.duration = duration; self.sourceDuration = sourceDuration
        self.repeats = repeats; self.omitsAudio = omitsAudio; self.stamps = stamps; self.stampStep = stampStep
    }

    /// The sound of the whole file, decoded with its edits applied: 16-bit little-endian samples
    /// from the file's start. Compressed sound begins and ends with padding, which would be heard
    /// (or force a seek) at every turn.
    public struct PCM: Sendable {
        public let bytes: Data
        public let rate: Int
        public let channels: Int
        public init?(bytes: Data, rate: Int, channels: Int) {
            guard (8_000...48_000).contains(rate), (1...2).contains(channels),
                  !bytes.isEmpty, bytes.count % (channels * 2) == 0,
                  bytes.count <= (Int(RepeatMovie.longest) * rate + rate) * channels * 2 else { return nil }
            self.bytes = bytes; self.rate = rate; self.channels = channels
        }
    }

    static func invalid() -> FMError { .invalidData }

    /// An MP4 or QuickTime clip (`make` takes every kind).
    /// `expectedDuration` is the file's length as a player reports it. Without `pcm`, a clip whose
    /// sound does not fit the picture sample for sample is refused, unless `omitAudio`.
    public static func build(_ data: Data, expectedDuration: Double, maximumRepeats: Int = 1800, omitAudio: Bool = false, replacingAudio pcm: PCM? = nil) throws -> RepeatMovie {
        guard data.startIndex == 0, data.count <= byteLimit, expectedDuration.isFinite, expectedDuration > 0, expectedDuration <= longest + slack,
              maximumRepeats >= 2, !(omitAudio && pcm != nil) else { throw invalid() }
        let source = try MP4Source(data)
        let picture = try source.picture(expectedDuration: expectedDuration, held: omitAudio || pcm != nil)
        let period = Double(picture.ticks) / Double(picture.track.scale)
        var kept = [picture.track], sound = pcm
        var omitted = false
        if source.sound.isEmpty { guard pcm == nil else { throw invalid() } }
        else if omitAudio { omitted = true }
        else if pcm != nil { guard source.sound.count == 1 else { throw invalid() } }   // a second language must survive
        else {
            // The same samples again only when they are exactly as long as the picture.
            for track in source.sound {
                let ticks = track.samples.reduce(Int64(0)) { $0 + $1.duration }
                // (A last packet cut short in the index still holds a whole packet of sound.)
                guard track.plainStart, track.samples.allSatisfy({ $0.duration == track.samples[0].duration }), abs(Double(ticks) / Double(track.scale) - period) < 1e-8 else { throw invalid() }
                kept.append(track)
            }
            sound = nil
        }
        let writer = MP4RepeatWriter(source: source, tracks: kept, period: period, pictureTicks: picture.ticks,
                                     sound: try sound.map { try PCMTrack(pcm: $0, template: source.sound[0], period: period, lead: picture.lead) })
        return try writer.movie(maximumRepeats: maximumRepeats, sourceDuration: source.duration, omitsAudio: omitted)
    }

    /// Copies across header and virtual media boundaries without allocating a slice or
    /// materializing the repeated movie.
    public func read(offset: UInt64, into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard count > 0, offset < length else { return 0 }
        var at = offset, done = 0
        let wanted = Int(min(UInt64(count), length - offset))
        while done < wanted {
            let bytes: Data, index: Int
            var pass: UInt64?
            if at < UInt64(header.count) { bytes = header; index = Int(at) }
            else {
                let place = (at - UInt64(header.count)).quotientAndRemainder(dividingBy: UInt64(payload.count))
                bytes = payload; index = Int(place.remainder); pass = place.quotient
            }
            let take = min(wanted - done, bytes.count - index), target = buffer.advanced(by: done)
            bytes.withUnsafeBytes { raw in target.update(from: raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: index), count: take) }
            if let pass, !stamps.isEmpty { stamp(pass, from: index, count: take, into: target) }
            done += take; at += UInt64(take)
        }
        return done
    }

    /// Writes the times of `pass` over the bytes just copied (payload `from..<from + count`).
    private func stamp(_ pass: UInt64, from: Int, count: Int, into target: UnsafeMutablePointer<UInt8>) {
        var low = 0, high = stamps.count
        while low < high { let mid = (low + high) / 2; if stamps[mid].offset + 8 <= from { low = mid + 1 } else { high = mid } }
        while low < stamps.count, stamps[low].offset < from + count {
            let value = stamps[low].first + pass * stampStep
            for i in 0..<8 {
                let place = stamps[low].offset + i - from
                if place >= 0, place < count { target[place] = UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * i)) }
            }
            low += 1
        }
    }
}

// MARK: - Reading an MP4 or QuickTime file

/// Checked big-endian fields of a box.
private func uint(_ data: Data, _ offset: Int, _ width: Int = 4) throws -> UInt64 {
    guard offset >= 0, width > 0, width <= 8, offset <= data.count - width else { throw RepeatMovie.invalid() }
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
private func int(_ data: Data, _ offset: Int, _ width: Int = 4) throws -> Int {
    guard let value = Int(exactly: try uint(data, offset, width)) else { throw RepeatMovie.invalid() }
    return value
}
private func append(_ value: UInt64, width: Int = 4, to data: inout Data) throws {
    guard width > 0, width <= 8, width == 8 || value < (UInt64(1) << (width * 8)) else { throw RepeatMovie.invalid() }
    withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0.suffix(width)) }
}
private func patch(_ data: inout Data, _ offset: Int, _ value: UInt64, _ width: Int) throws {
    guard width == 4 || width == 8, offset >= 0, offset <= data.count - width, width == 8 || value <= UInt64(UInt32.max) else { throw RepeatMovie.invalid() }
    data.withUnsafeMutableBytes { raw in
        withUnsafeBytes(of: value.bigEndian) { raw.baseAddress!.advanced(by: offset).copyMemory(from: $0.baseAddress!.advanced(by: 8 - width), byteCount: width) }
    }
}
private func box(_ type: String, _ body: Data) throws -> Data {
    guard type.utf8.count == 4 else { throw RepeatMovie.invalid() }
    var data = Data(capacity: body.count + 8)
    try append(UInt64(body.count + 8), to: &data); data.append(contentsOf: type.utf8); data.append(body)
    return data
}

private struct Box { let type: String; let body: Data }

private func boxes(_ data: Data, keepingMedia: Bool = true) throws -> [Box] {
    var list: [Box] = [], offset = 0
    while offset < data.count {
        guard data.count - offset >= 8, list.count < 4096 else { throw RepeatMovie.invalid() }
        let size = try int(data, offset), type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
        // QuickTime ends some lists with a 32-bit zero; a size of zero otherwise runs to the end.
        let header = size == 1 ? 16 : 8
        let length = size == 0 ? data.count - offset : (size == 1 ? try int(data, offset + 8, 8) : size)
        guard length >= header, length <= data.count - offset else { throw RepeatMovie.invalid() }
        list.append(Box(type: type, body: !keepingMedia && type == "mdat" ? Data() : data.subdata(in: (offset + header)..<(offset + length))))
        offset += length
    }
    return list
}
private func one(_ boxes: [Box], _ type: String) throws -> Data {
    let matches = boxes.filter { $0.type == type }
    guard matches.count == 1, let first = matches.first else { throw RepeatMovie.invalid() }
    return first.body
}
/// Where a movie, track or media header keeps its clock and length.
private func timeFields(_ data: Data, track: Bool = false) throws -> (scale: Int, duration: Int, width: Int) {
    switch try uint(data, 0, 1) {
    case 0: return (track ? 0 : 12, track ? 20 : 16, 4)
    case 1: return (track ? 0 : 20, track ? 28 : 24, 8)
    default: throw RepeatMovie.invalid()
    }
}

/// One compressed picture or sound packet and its times, in its track's clock.
struct ClipSample {
    var at: Int
    var size: Int
    var decode: Int64
    /// Shown this long after it is decoded.
    var delay: Int64
    var duration: Int64
    var sync: Bool
    var shown: Int64 { decode + delay }
}

private struct ClipTrack {
    let header: Data      // tkhd
    let media: Data       // mdhd
    let handler: Data     // hdlr
    let mediaHeader: Box  // vmhd or smhd
    let entry: Data       // the one sample description used, with its box header
    let scale: UInt64
    var samples: [ClipSample]
    /// The time the track's edit starts showing at, and how long an empty edit delays it (seconds).
    var editStart: Int64
    let delayed: Double
    let editLength: Double?
    var plainStart: Bool { editStart == samples.first?.shown && delayed == 0 }
}

private struct MP4Source {
    let data: Data
    let type: Data
    let movieHeader: Data
    let movieScale: UInt64
    let duration: Double
    private(set) var video: ClipTrack
    private(set) var sound: [ClipTrack] = []

    init(_ data: Data) throws {
        self.data = data
        let root = try boxes(data, keepingMedia: false)
        guard !root.contains(where: { $0.type == "moof" }), root.contains(where: { $0.type == "mdat" }) else { throw RepeatMovie.invalid() }
        type = try root.contains { $0.type == "ftyp" } ? one(root, "ftyp") : Data("qt  ".utf8) + Data(count: 4) + Data("qt  ".utf8)
        let movie = try boxes(one(root, "moov"))
        guard !movie.contains(where: { $0.type == "mvex" || $0.type == "cmov" }) else { throw RepeatMovie.invalid() }
        movieHeader = try one(movie, "mvhd")
        let fields = try timeFields(movieHeader)
        movieScale = try uint(movieHeader, fields.scale)
        let ticks = try uint(movieHeader, fields.duration, fields.width)
        guard movieScale > 0, ticks > 0, Double(ticks) <= (RepeatMovie.longest + 1) * Double(movieScale) else { throw RepeatMovie.invalid() }
        duration = Double(ticks) / Double(movieScale)
        let tracks = movie.filter { $0.type == "trak" }
        guard !tracks.isEmpty, tracks.count <= 16 else { throw RepeatMovie.invalid() }
        var pictures: [ClipTrack] = [], total = 0
        for track in tracks {
            let children = try boxes(track.body), media = try boxes(one(children, "mdia"))
            let handler = try one(media, "hdlr")
            guard handler.count >= 12 else { throw RepeatMovie.invalid() }
            switch String(decoding: handler[8..<12], as: UTF8.self) {
            // Cameras store timecode and motion data beside the picture: nothing seen or heard.
            case "tmcd", "meta", "hint": continue
            case "vide": pictures.append(try Self.track(children, media: media, handler: handler, movieScale: movieScale, file: data.count))
            case "soun": sound.append(try Self.track(children, media: media, handler: handler, movieScale: movieScale, file: data.count))
            // Subtitles, a second kind of picture or something unknown must not disappear.
            default: throw RepeatMovie.invalid()
            }
            total += pictures.last?.samples.count ?? 0
            guard total <= RepeatMovie.maxSamples else { throw RepeatMovie.invalid() }
        }
        guard pictures.count == 1 else { throw RepeatMovie.invalid() }
        video = pictures[0]
    }

    private static func track(_ children: [Box], media: [Box], handler: Data, movieScale: UInt64, file: Int) throws -> ClipTrack {
        let header = try one(children, "tkhd"), mdhd = try one(media, "mdhd")
        let scale = try uint(mdhd, timeFields(mdhd).scale)
        guard scale > 0, scale <= 1_000_000_000 else { throw RepeatMovie.invalid() }
        let info = try boxes(one(media, "minf"))
        guard let mediaHeader = info.first(where: { ["vmhd", "smhd"].contains($0.type) }) else { throw RepeatMovie.invalid() }
        // Everything must be in this file.
        let reference = try one(boxes(one(info, "dinf")), "dref")
        guard reference.count >= 8, try int(reference, 4) == 1 else { throw RepeatMovie.invalid() }
        let locations = try boxes(reference.subdata(in: 8..<reference.count))
        guard locations.count == 1, ["url ", "alis"].contains(locations[0].type), try uint(locations[0].body, 0) & 1 == 1 else { throw RepeatMovie.invalid() }
        let (entry, samples) = try self.samples(boxes(one(info, "stbl")), file: file)
        // One edit that shows the media at its own speed, after at most a short wait.
        var start: Int64 = 0, delayed = 0.0, length: Double?
        if let edits = children.first(where: { $0.type == "edts" }) {
            let list = try one(boxes(edits.body), "elst"), version = try uint(list, 0, 1), width = version == 0 ? 4 : 8, count = try int(list, 4)
            guard version <= 1, count >= 1, count <= 8, list.count >= 8 + count * (width * 2 + 4) else { throw RepeatMovie.invalid() }
            for index in 0..<count {
                let at = 8 + index * (width * 2 + 4), span = try uint(list, at, width), time = try uint(list, at + width, width)
                let empty = time == (width == 4 ? UInt64(UInt32.max) : UInt64.max)
                guard length == nil else { throw RepeatMovie.invalid() }
                if empty { delayed += Double(span) / Double(movieScale); continue }
                guard try uint(list, at + width * 2) == 0x10000, time <= UInt64(Int64.max) / 2, width == 8 || time <= UInt64(Int32.max) else { throw RepeatMovie.invalid() }
                start = Int64(time); length = Double(span) / Double(movieScale)
            }
            guard length != nil, delayed <= RepeatMovie.longest else { throw RepeatMovie.invalid() }
            if length == 0 { length = nil }
        }
        return ClipTrack(header: header, media: mdhd, handler: handler, mediaHeader: mediaHeader, entry: entry, scale: scale, samples: samples, editStart: start, delayed: delayed, editLength: length)
    }

    private static func table(_ body: Data, stride: Int) throws -> Int {
        let count = try int(body, 4)
        guard count <= RepeatMovie.maxSamples, body.count >= 8 + count * stride else { throw RepeatMovie.invalid() }
        return count
    }

    /// Every sample's place and times from the index tables.
    private static func samples(_ tables: [Box], file: Int) throws -> (Data, [ClipSample]) {
        let sizes = try one(tables, "stsz"), fixed = try int(sizes, 4), count = try int(sizes, 8)
        guard count > 0, count <= 10_000, fixed != 0 || sizes.count >= 12 + count * 4 else { throw RepeatMovie.invalid() }
        var result: [ClipSample] = []
        result.reserveCapacity(count)
        let times = try one(tables, "stts")
        var decode: Int64 = 0
        for run in 0..<(try table(times, stride: 8)) {
            let n = try int(times, 8 + run * 8), delta = Int64(try uint(times, 12 + run * 8))
            guard n <= count - result.count, delta > 0 || result.count + n == count else { throw RepeatMovie.invalid() }
            for _ in 0..<n { result.append(ClipSample(at: 0, size: 0, decode: decode, delay: 0, duration: delta, sync: true)); decode += delta }
        }
        guard result.count == count else { throw RepeatMovie.invalid() }
        if tables.contains(where: { $0.type == "ctts" }) {
            let delays = try one(tables, "ctts")
            var index = 0
            for run in 0..<(try table(delays, stride: 8)) {
                // Written signed by some encoders whatever the version says.
                let n = try int(delays, 8 + run * 8), value = Int64(Int32(truncatingIfNeeded: try uint(delays, 12 + run * 8)))
                guard n <= count - index else { throw RepeatMovie.invalid() }
                for i in index..<(index + n) { result[i].delay = value }
                index += n
            }
            guard index == count else { throw RepeatMovie.invalid() }
        }
        if tables.contains(where: { $0.type == "stss" }) {
            let keys = try one(tables, "stss")
            for i in result.indices { result[i].sync = false }
            for i in 0..<(try table(keys, stride: 4)) {
                let key = try int(keys, 8 + i * 4)
                guard key >= 1, key <= count else { throw RepeatMovie.invalid() }
                result[key - 1].sync = true
            }
        }
        let wide = tables.contains { $0.type == "co64" }
        guard !(wide && tables.contains { $0.type == "stco" }) else { throw RepeatMovie.invalid() }
        let chunks = try one(tables, wide ? "co64" : "stco"), width = wide ? 8 : 4, chunkCount = try table(chunks, stride: width)
        let runs = try one(tables, "stsc"), runCount = try table(runs, stride: 12)
        guard chunkCount > 0, runCount > 0, runCount <= chunkCount, try int(runs, 8) == 1 else { throw RepeatMovie.invalid() }
        var sample = 0, run = 0, used: Int?
        for chunk in 0..<chunkCount {
            if run + 1 < runCount {
                let next = try int(runs, 8 + (run + 1) * 12)
                guard next > chunk else { throw RepeatMovie.invalid() }
                if next == chunk + 1 { run += 1 }
            }
            let inside = try int(runs, 12 + run * 12), description = try int(runs, 16 + run * 12)
            guard inside > 0, used == nil || used == description else { throw RepeatMovie.invalid() }
            used = description
            var at = try int(chunks, 8 + chunk * width, width)
            // The last chunk may promise more samples than there are.
            for _ in 0..<min(inside, count - sample) {
                let size = fixed == 0 ? try int(sizes, 12 + sample * 4) : fixed
                guard size > 0, at >= 0, at <= file, size <= file - at else { throw RepeatMovie.invalid() }
                result[sample].at = at; result[sample].size = size
                at += size; sample += 1
            }
        }
        guard sample == count, let used else { throw RepeatMovie.invalid() }
        let descriptions = try one(tables, "stsd"), many = try int(descriptions, 4)
        let list = try boxes(descriptions.subdata(in: 8..<descriptions.count))
        guard many == list.count, list.indices.contains(used - 1), try uint(list[used - 1].body, 6, 2) == 1,
              !["encv", "enca"].contains(list[used - 1].type) else { throw RepeatMovie.invalid() }
        return (try box(list[used - 1].type, list[used - 1].body), result)
    }

    /// The picture as one pass: its samples shown from time zero, `ticks` long. `lead` is where in
    /// the file's own time a pass begins. With `held`, sound that goes on after the picture keeps
    /// the last picture up until it ends.
    func picture(expectedDuration: Double, held: Bool) throws -> (track: ClipTrack, ticks: Int64, lead: Double) {
        var track = video
        let scale = Double(track.scale)
        // Shown order; two pictures for the same moment are not a clip to repeat.
        let shown = track.samples.map(\.shown).sorted()
        guard var first = shown.first, let last = shown.last, zip(shown, shown.dropFirst()).allSatisfy({ $0 < $1 }) else { throw RepeatMovie.invalid() }
        // Pictures at one steady pace, but for the first: it was put early, to begin with the sound or
        // for want of an edit list. A pass begins where it belongs, so the turn is a step like all others.
        let steps = zip(shown, shown.dropFirst()).map { $1 - $0 }, pace = Self.pace(steps.dropFirst())
        var early: Int64 = 0
        if let pace, let step = steps.first, step > pace + max(1, pace / 25), step <= pace * 5, let index = track.samples.firstIndex(where: { $0.shown == first }) {
            early = step - pace; first += early; track.samples[index].delay += early
        }
        let whole = track.samples.reduce(Int64(0)) { $0 + $1.duration }
        let longest = track.samples.map(\.duration).max() ?? 0, frame = max(1, longest)
        // How long the last picture stays: what the decode clock leaves for it, else its own length.
        var tail = whole - (last - first)
        if let pace, tail > pace, tail <= early + pace * 3 { tail = pace }
        else if tail <= 0 || tail > longest * 2 { tail = track.samples.first { $0.shown == last }.map { max(1, $0.duration) } ?? frame }
        // Pictures hidden by an edit would show up in a plain repeat.
        guard first + frame / 2 >= track.editStart, track.delayed <= RepeatMovie.slack else { throw RepeatMovie.invalid() }
        if let length = track.editLength, Double(last - track.editStart) / scale >= length + 0.5 * Double(frame) / scale { throw RepeatMovie.invalid() }
        let lead = track.delayed + max(0, Double(first - track.editStart) / scale)
        guard lead <= 0.25 + RepeatMovie.slack, track.samples[0].sync, startsCleanly(track) else { throw RepeatMovie.invalid() }
        var ticks = last - first + tail
        let period = Double(ticks) / scale, rest = expectedDuration - lead
        guard period <= rest + RepeatMovie.slack, period <= RepeatMovie.longest else { throw RepeatMovie.invalid() }
        if rest > period + RepeatMovie.slack {
            guard held, let end = track.samples.indices.last else { throw RepeatMovie.invalid() }
            ticks = Int64((rest * scale).rounded()); track.samples[end].duration += ticks - whole
        } else { let end = track.samples.count - 1; track.samples[end].duration += ticks - whole }
        guard track.samples.allSatisfy({ $0.duration > 0 }) else { throw RepeatMovie.invalid() }
        // Some files show their first picture a moment before zero: an edit cannot begin there.
        track.editStart = max(0, first)
        return (track, ticks, lead)
    }

    /// The one distance between pictures, when (nearly) all of them keep it.
    private static func pace(_ steps: ArraySlice<Int64>) -> Int64? {
        guard steps.count >= 6 else { return nil }
        let usual = steps.sorted()[steps.count / 2]
        return steps.allSatisfy { abs($0 - usual) <= max(1, usual / 25) } ? usual : nil
    }

    /// Every pass starts with this picture: it must reset the decoder, not lean on pictures before it.
    private func startsCleanly(_ track: ClipTrack) -> Bool {
        let first = track.samples[0], kind = String(decoding: track.entry[4..<8], as: UTF8.self)
        return ClipStart.clean(data.subdata(in: first.at..<(first.at + first.size)), kind: kind, configuration: track.entry)
    }
}

/// Whether a compressed picture starts a decoder afresh.
enum ClipStart {
    /// `configuration` holds the codec's `avcC` or `hvcC` record somewhere inside it.
    static func clean(_ sample: Data, kind: String, configuration: Data) -> Bool {
        let hevc = ["hvc1", "hev1", "dvh1", "dvhe"].contains(kind)
        guard hevc || ["avc1", "avc3"].contains(kind) else { return true }
        guard let record = configuration.range(of: Data((hevc ? "hvcC" : "avcC").utf8)) else { return false }
        return clean(sample, hevc: hevc, record: configuration.subdata(in: record.upperBound..<configuration.count))
    }
    static func clean(_ sample: Data, hevc: Bool, record: Data) -> Bool {
        let place = hevc ? 21 : 4
        guard record.count > place else { return false }
        let bytes = [UInt8](sample), width = Int(record[record.startIndex + place] & 3) + 1
        var at = 0
        while at + width < bytes.count {
            var size = 0
            for i in 0..<width { size = size << 8 | Int(bytes[at + i]) }
            at += width
            guard size > 0, size <= bytes.count - at else { return false }
            let type = hevc ? (bytes[at] >> 1) & 63 : bytes[at] & 31
            if hevc ? (16...20).contains(type) : type == 5 { return true }
            // A picture of another kind comes first.
            if hevc ? type < 32 : (1...4).contains(type) { return false }
            at += size
        }
        return false
    }
}

// MARK: - Writing the repeated file

/// The decoded sound of one pass, cut (or filled with silence) to the picture's length.
private struct PCMTrack {
    let template: ClipTrack
    let rate: Int
    let channels: Int
    /// Samples in a pass; the fraction is spread over the passes so sound and picture stay together.
    let units: Double
    let bytes: Data
    var stride: Int { channels * 2 }

    init(pcm: RepeatMovie.PCM, template: ClipTrack, period: Double, lead: Double) throws {
        self.template = template; rate = pcm.rate; channels = pcm.channels
        units = period * Double(pcm.rate)
        let stride = pcm.channels * 2, wanted = Int(units.rounded(.up)) * stride
        let start = min(pcm.bytes.count, Int((lead * Double(pcm.rate)).rounded()) * stride)
        let available = min(wanted, pcm.bytes.count - start)
        // A clip this much shorter than its picture was not read to its end.
        guard wanted > 0, Double(wanted - available) <= RepeatMovie.slack * Double(pcm.rate * stride) + Double(stride) else { throw RepeatMovie.invalid() }
        var bytes = pcm.bytes.subdata(in: (pcm.bytes.startIndex + start)..<(pcm.bytes.startIndex + start + available))
        if available < wanted { bytes.append(Data(count: wanted - available)) }
        self.bytes = bytes
    }
    /// Samples played by the end of `pass` passes.
    func played(_ pass: Int) -> Int { Int((units * Double(pass)).rounded()) }
}

private struct MP4RepeatWriter {
    let source: MP4Source
    let tracks: [ClipTrack]
    let period: Double
    let pictureTicks: Int64
    let sound: PCMTrack?

    /// Pictures and sound are stored in turns of at most three seconds, so a player reads forward.
    private var slices: Int { sound == nil && tracks.count == 1 ? 1 : max(1, Int((period / 3).rounded(.up))) }

    /// A run-length table of (count, value) pairs; equal neighbours join, also across passes.
    private struct Runs {
        private(set) var pairs: [(UInt64, UInt64)] = []
        mutating func add(_ count: Int, _ value: UInt64) {
            if pairs.last?.1 == value { pairs[pairs.count - 1].0 += UInt64(count) } else { pairs.append((UInt64(count), value)) }
        }
        func table(version: UInt8 = 0) throws -> Data {
            var data = Data(capacity: 8 + pairs.count * 8)
            data.append(contentsOf: [version, 0, 0, 0]); try append(UInt64(pairs.count), to: &data)
            for (count, value) in pairs { try append(count, to: &data); try append(value, to: &data) }
            return data
        }
    }

    func movie(maximumRepeats: Int, sourceDuration: Double, omitsAudio: Bool) throws -> RepeatMovie {
        let perPass = tracks.reduce(0) { $0 + $1.samples.count }
        let repeats = min(maximumRepeats, RepeatMovie.maxSamples / perPass, Int(3600 / period))
        guard repeats >= 2 else { throw RepeatMovie.invalid() }
        // One pass of media: each slice's pictures, then its sound.
        let slices = self.slices
        var payload = Data(), chunks = [[(at: Int, samples: Int)]](repeating: [], count: tracks.count), pcmChunks: [(at: Int, samples: Int)] = []
        var next = [Int](repeating: 0, count: tracks.count), pcmNext = 0
        for slice in 1...slices {
            let end = period * Double(slice) / Double(slices)
            for (index, track) in tracks.enumerated() {
                let start = next[index], at = payload.count
                while next[index] < track.samples.count, slice == slices || Double(track.samples[next[index]].decode) / Double(track.scale) < end {
                    let sample = track.samples[next[index]]
                    payload.append(source.data[sample.at..<(sample.at + sample.size)]); next[index] += 1
                }
                if next[index] > start { chunks[index].append((at, next[index] - start)) }
            }
            if let sound {
                let total = sound.bytes.count / sound.stride, stop = slice == slices ? total : min(total, Int(end * Double(sound.rate)))
                if stop > pcmNext {
                    pcmChunks.append((payload.count, stop - pcmNext))
                    payload.append(sound.bytes[(sound.bytes.startIndex + pcmNext * sound.stride)..<(sound.bytes.startIndex + stop * sound.stride)])
                    pcmNext = stop
                }
            }
            guard payload.count <= RepeatMovie.byteLimit else { throw RepeatMovie.invalid() }
        }
        guard !payload.isEmpty else { throw RepeatMovie.invalid() }
        let wide = UInt64(payload.count) * UInt64(repeats) + UInt64(RepeatMovie.headerLimit) > UInt64(UInt32.max)

        /// Where chunks sit depends on how long the index is, and its length does not depend on
        /// where they sit: written once to measure, once for real.
        func index(base: UInt64) throws -> Data {
            var movie = Data(), header = source.movieHeader
            let fields = try timeFields(header), total = UInt64((period * Double(repeats) * Double(source.movieScale)).rounded())
            try patch(&header, fields.duration, total, fields.width)
            movie.append(try box("mvhd", header))
            for (place, track) in tracks.enumerated() {
                movie.append(try self.track(track, chunks: chunks[place], base: base, stride: payload.count, repeats: repeats, wide: wide, total: total))
                guard movie.count <= RepeatMovie.headerLimit else { throw RepeatMovie.invalid() }
            }
            if let sound { movie.append(try soundTrack(sound, chunks: pcmChunks, base: base, stride: payload.count, repeats: repeats, wide: wide, total: total)) }
            return try box("ftyp", source.type) + box("moov", movie)
        }
        let size = try index(base: 0).count + 16
        guard size <= RepeatMovie.headerLimit else { throw RepeatMovie.invalid() }
        var header = try index(base: UInt64(size))
        try append(1, to: &header); header.append(contentsOf: "mdat".utf8)
        try append(UInt64(payload.count) * UInt64(repeats) + 16, width: 8, to: &header)
        guard header.count == size else { throw RepeatMovie.invalid() }
        return RepeatMovie(header: header, payload: payload, duration: period, sourceDuration: sourceDuration, repeats: repeats, omitsAudio: omitsAudio)
    }

    private func edits(start: Int64, total: UInt64) throws -> Data {
        var list = Data([1, 0, 0, 0]); try append(1, to: &list)
        try append(total, width: 8, to: &list); try append(UInt64(start), width: 8, to: &list); try append(0x10000, to: &list)
        return try box("edts", box("elst", list))
    }
    private func offsets(_ chunks: [(at: Int, samples: Int)], base: UInt64, stride: Int, repeats: Int, wide: Bool) throws -> Data {
        var data = Data(count: 4); data.reserveCapacity(8 + chunks.count * repeats * (wide ? 8 : 4))
        try append(UInt64(chunks.count * repeats), to: &data)
        for pass in 0..<repeats {
            for chunk in chunks { try append(base + UInt64(pass) * UInt64(stride) + UInt64(chunk.at), width: wide ? 8 : 4, to: &data) }
        }
        return try box(wide ? "co64" : "stco", data)
    }
    /// Samples per chunk, for every chunk of every pass: (first chunk, samples) where it changes.
    private func chunkRuns(_ counts: (Int) -> [Int], repeats: Int) throws -> Data {
        var body = Data(), entries = 0, last = -1, chunk = 1
        for pass in 0..<repeats {
            for count in counts(pass) {
                if count != last { try append(UInt64(chunk), to: &body); try append(UInt64(count), to: &body); try append(1, to: &body); entries += 1; last = count }
                chunk += 1
            }
        }
        var data = Data(count: 4); try append(UInt64(entries), to: &data)
        return try box("stsc", data + body)
    }
    private func information(_ header: Box, _ tables: Data) throws -> Data {
        var reference = Data(count: 4); try append(1, to: &reference)
        reference.append(try box("url ", Data([0, 0, 0, 1])))
        return try box("minf", box(header.type, header.body) + box("dinf", box("dref", reference)) + box("stbl", tables))
    }
    private func description(_ entry: Data) throws -> Data {
        var data = Data(count: 4); try append(1, to: &data)
        return try box("stsd", data + entry)
    }

    private func track(_ track: ClipTrack, chunks: [(at: Int, samples: Int)], base: UInt64, stride: Int, repeats: Int, wide: Bool, total: UInt64) throws -> Data {
        var header = track.header, media = track.media
        let t = try timeFields(header, track: true), m = try timeFields(media), pass = track.samples.reduce(Int64(0)) { $0 + $1.duration }
        try patch(&header, t.duration, total, t.width)
        try patch(&media, m.duration, UInt64(pass) * UInt64(repeats), m.width)
        var times = Runs(), delays = Runs()
        let shifted = track.samples.contains { $0.delay != 0 }, signed = track.samples.contains { $0.delay < 0 }
        for _ in 0..<repeats {
            for sample in track.samples {
                times.add(1, UInt64(sample.duration))
                if shifted { delays.add(1, UInt64(UInt32(truncatingIfNeeded: sample.delay))) }
            }
        }
        var tables = try description(track.entry) + box("stts", times.table())
        if shifted { tables.append(try box("ctts", delays.table(version: signed ? 1 : 0))) }
        if track.samples.contains(where: { !$0.sync }) {
            let keys = track.samples.indices.filter { track.samples[$0].sync }
            var data = Data(count: 4); try append(UInt64(keys.count * repeats), to: &data)
            for pass in 0..<repeats { for key in keys { try append(UInt64(key + 1 + pass * track.samples.count), to: &data) } }
            tables.append(try box("stss", data))
        }
        tables.append(try chunkRuns({ _ in chunks.map(\.samples) }, repeats: repeats))
        let same = track.samples.allSatisfy { $0.size == track.samples[0].size }
        var sizes = Data(count: 4)
        try append(same ? UInt64(track.samples[0].size) : 0, to: &sizes); try append(UInt64(track.samples.count * repeats), to: &sizes)
        if !same {
            var pattern = Data(capacity: track.samples.count * 4)
            for sample in track.samples { try append(UInt64(sample.size), to: &pattern) }
            sizes.reserveCapacity(12 + pattern.count * repeats)
            for _ in 0..<repeats { sizes.append(pattern) }
        }
        tables.append(try box("stsz", sizes))
        tables.append(try offsets(chunks, base: base, stride: stride, repeats: repeats, wide: wide))
        return try box("trak", box("tkhd", header) + edits(start: track.editStart, total: total) +
                       box("mdia", box("mdhd", media) + box("hdlr", track.handler) + information(track.mediaHeader, tables)))
    }

    /// Plain 16-bit sound in the same file as the picture, with the original track's identity,
    /// volume and language: one input keeps both together for as long as it plays.
    private func soundTrack(_ sound: PCMTrack, chunks: [(at: Int, samples: Int)], base: UInt64, stride: Int, repeats: Int, wide: Bool, total: UInt64) throws -> Data {
        var header = sound.template.header, media = sound.template.media
        let t = try timeFields(header, track: true), m = try timeFields(media), count = sound.played(repeats)
        try patch(&header, t.duration, total, t.width)
        try patch(&media, m.scale, UInt64(sound.rate), 4); try patch(&media, m.duration, UInt64(count), m.width)
        var entry = Data(count: 6); try append(1, width: 2, to: &entry)
        entry.append(Data(count: 8))   // a version 0 QuickTime sound description
        try append(UInt64(sound.channels), width: 2, to: &entry); try append(16, width: 2, to: &entry)
        entry.append(Data(count: 4)); try append(UInt64(sound.rate) << 16, to: &entry)
        var times = Runs(); times.add(count, 1)
        var sizes = Data(count: 4); try append(UInt64(sound.stride), to: &sizes); try append(UInt64(count), to: &sizes)
        // The last chunk of a pass is one sample shorter whenever the fraction asks for it.
        let fixed = chunks.dropLast().reduce(0) { $0 + $1.samples }
        for pass in 0..<repeats { guard sound.played(pass + 1) - sound.played(pass) > fixed else { throw RepeatMovie.invalid() } }
        let runs = try chunkRuns({ pass in chunks.dropLast().map(\.samples) + [sound.played(pass + 1) - sound.played(pass) - fixed] }, repeats: repeats)
        let tables = try description(box("sowt", entry)) + box("stts", times.table()) + runs + box("stsz", sizes) +
            offsets(chunks, base: base, stride: stride, repeats: repeats, wide: wide)
        return try box("trak", box("tkhd", header) + box("mdia", box("mdhd", media) + box("hdlr", sound.template.handler) +
                       information(Box(type: "smhd", body: Data(count: 8)), tables)))
    }
}
