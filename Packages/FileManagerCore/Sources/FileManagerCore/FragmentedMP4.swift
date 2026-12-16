import Foundation

/// Fragmented MP4 (ISO/IEC 14496-12 movie fragments, as used by CMAF, HLS fMP4 and DASH): one or
/// more initialization segments (`moov`) followed by `moof`+`mdat` fragments, possibly concatenated
/// from many segments and periods. Each new `moov` whose sample entry differs becomes a new sample
/// description; tracks are matched by kind, so a new period with other track IDs continues them.
public final class FragmentSampleSource: MediaSampleSource {
    public private(set) var tracks: [MediaTrack] = []
    private let input: BufferedByteSource
    private let regions: [Int64]
    private let kinds: Set<MediaTrackKind>
    private var queue: [MediaSample] = []
    private var queueHead = 0
    private var ended = false
    /// Tracks of the current initialization segment, by track ID.
    private var mapping: [UInt32: Binding] = [:]
    private var pending: (start: Int64, runs: [Run])?
    private var fileStart: Int64 = 0
    private var nextDecode: [UInt32: Int64] = [:]

    private struct Binding {
        var output: Int
        /// Output description of each `stsd` entry, in order.
        var descriptions: [Int]
        var timescale: UInt32
        var defaults = Defaults()
        /// The source edit list: media time shown first, minus any initial delay (track ticks).
        var shift: Int64 = 0
    }
    private struct Defaults { var description: UInt32 = 1, duration: UInt32 = 0, size: UInt32 = 0, flags: UInt32 = 0 }
    private struct Run {
        var track: UInt32
        var base: Int64
        var offset: Int64?
        var decode: Int64
        var samples: [(duration: UInt32, size: UInt32, flags: UInt32, offset: Int32)]
        var description: UInt32
        var region: Int
    }

    public init(_ bytes: MediaByteSource, discontinuities: [Int64] = [], kinds: Set<MediaTrackKind> = [.video, .audio]) {
        input = BufferedByteSource(bytes)
        regions = discontinuities.sorted()
        self.kinds = kinds
    }

    public func next() throws -> MediaSample? {
        while queueHead >= queue.count {
            queue.removeAll(keepingCapacity: true); queueHead = 0
            if ended { return nil }
            try step()
        }
        defer { queueHead += 1 }
        return queue[queueHead]
    }

    private func region(_ position: Int64) -> Int {
        var low = 0, high = regions.count
        while low < high { let mid = (low + high) / 2; if regions[mid] <= position { low = mid + 1 } else { high = mid } }
        return low
    }

    private func step() throws {
        let head = try input.peek(16)
        if head.count < 8 { ended = true; return }
        var reader = MP4ByteReader(head)
        var size = Int64(try reader.u32())
        let type = try reader.fourCC()
        var header: Int64 = 8
        if size == 1 {
            guard head.count >= 16 else { throw FMError.invalidData }
            size = Int64(bitPattern: try reader.u64()); header = 16
        }
        let start = input.position
        if size == 0 {
            // To the end of the data: only sensible for a final mdat.
            guard type == "mdat" else { ended = true; return }
            try input.skip(header)
            let payload = try input.read(768 * 1_048_576)
            try mdat(payload, payloadStart: start + header)
            ended = true
            return
        }
        guard size >= header, isPlausible(type) else {
            // Damage or junk between segments: look for the next box.
            try input.skip(1)
            return
        }
        switch type {
        case "moov":
            guard size <= 64 * 1_048_576 else { throw FMError.tooLarge }
            let box = try input.read(Int(size))
            guard box.count == Int(size) else { ended = true; return }
            try moov(box.subdata(in: (box.startIndex + Int(header))..<box.endIndex))
        case "moof":
            guard size <= 64 * 1_048_576 else { throw FMError.tooLarge }
            let box = try input.read(Int(size))
            guard box.count == Int(size) else { ended = true; return }
            try moof(box.subdata(in: (box.startIndex + Int(header))..<box.endIndex), start: start)
        case "mdat":
            guard size - header <= 768 * 1_048_576 else { throw FMError.tooLarge }
            try input.skip(header)
            let payload = try input.read(Int(size - header))
            guard payload.count == Int(size - header) else { ended = true; return }
            try mdat(payload, payloadStart: start + header)
        case "ftyp":
            fileStart = start
            try input.skip(size)
        default:
            try input.skip(size)
        }
    }

    private func isPlausible(_ type: String) -> Bool {
        ["ftyp", "styp", "moov", "moof", "mdat", "sidx", "ssix", "emsg", "prft", "free", "skip", "mfra", "uuid", "meta", "pdin", "wide"].contains(type)
    }

    // MARK: Initialization

    private func moov(_ payload: Data) throws {
        var trex: [UInt32: Defaults] = [:]
        var found: [(id: UInt32, kind: MediaTrackKind, timescale: UInt32, entries: [Data], width: Int, height: Int, language: String, edit: (empty: Int64, media: Int64))] = []
        var movieScale: UInt32 = 1000
        for (type, body) in try MP4ByteReader.children(payload) where type == "mvhd" {
            var reader = MP4ByteReader(body)
            let version = try reader.u8(); try reader.skip(3)
            try reader.skip(version == 1 ? 16 : 8)
            movieScale = max(1, try reader.u32())
        }
        for (type, body) in try MP4ByteReader.children(payload) {
            if type == "mvex" {
                for (child, data) in try MP4ByteReader.children(body) where child == "trex" {
                    var reader = MP4ByteReader(data)
                    try reader.skip(4)
                    let id = try reader.u32()
                    trex[id] = Defaults(description: try reader.u32(), duration: try reader.u32(), size: try reader.u32(), flags: try reader.u32())
                }
            } else if type == "trak" {
                if let track = try trak(body) { found.append(track) }
            }
        }
        var claimed = Set<MediaTrackKind>()
        mapping = [:]
        for track in found where kinds.contains(track.kind) && claimed.insert(track.kind).inserted {
            let output: Int
            if let existing = tracks.firstIndex(where: { $0.kind == track.kind }) { output = existing }
            else {
                tracks.append(MediaTrack(kind: track.kind, timescale: track.timescale, width: track.width, height: track.height, language: track.language))
                output = tracks.count - 1
            }
            var descriptions: [Int] = []
            for entry in track.entries {
                if let existing = tracks[output].descriptions.firstIndex(of: entry) { descriptions.append(existing) }
                else { tracks[output].descriptions.append(entry); descriptions.append(tracks[output].descriptions.count - 1) }
            }
            guard !descriptions.isEmpty else { continue }
            if tracks[output].width == 0 { tracks[output].width = track.width; tracks[output].height = track.height }
            let delay = try scaled(track.edit.empty, Double(track.timescale) / Double(max(1, movieScale)))
            mapping[track.id] = Binding(output: output, descriptions: descriptions, timescale: track.timescale, defaults: trex[track.id] ?? Defaults(),
                                        shift: track.edit.media - delay)
        }
    }

    private func trak(_ payload: Data) throws -> (id: UInt32, kind: MediaTrackKind, timescale: UInt32, entries: [Data], width: Int, height: Int, language: String, edit: (empty: Int64, media: Int64))? {
        var id: UInt32 = 0, width = 0, height = 0
        var edit: (empty: Int64, media: Int64) = (0, 0)
        var kind: MediaTrackKind?, timescale: UInt32 = 0, language = "und", entries: [Data] = []
        for (type, body) in try MP4ByteReader.children(payload) {
            if type == "tkhd" {
                var reader = MP4ByteReader(body)
                let version = try reader.u8(); try reader.skip(3)
                try reader.skip(version == 1 ? 16 : 8)
                id = try reader.u32()
                try reader.skip(4 + (version == 1 ? 8 : 4) + 8 + 4 + 4 + 36)
                width = Int(try reader.u32() >> 16); height = Int(try reader.u32() >> 16)
            } else if type == "edts" {
                for (child, data) in try MP4ByteReader.children(body) where child == "elst" {
                    var reader = MP4ByteReader(data)
                    let version = try reader.u8(); try reader.skip(3)
                    let count = try reader.u32()
                    for _ in 0..<min(count, 16) {
                        // 64-bit fields from the file: kept within `fragmentTimeLimit` so sums cannot overflow.
                        let duration = version == 1 ? Int64(bitPattern: try reader.u64()) : Int64(try reader.u32())
                        let time = version == 1 ? Int64(bitPattern: try reader.u64()) : Int64(Int32(bitPattern: try reader.u32()))
                        try reader.skip(4)
                        if time < 0 { edit.empty += min(max(0, duration), fragmentTimeLimit - edit.empty) }
                        else { edit.media = min(time, fragmentTimeLimit); break }
                    }
                }
            } else if type == "mdia" {
                for (child, data) in try MP4ByteReader.children(body) {
                    if child == "mdhd" {
                        var reader = MP4ByteReader(data)
                        let version = try reader.u8(); try reader.skip(3)
                        try reader.skip(version == 1 ? 16 : 8)
                        timescale = try reader.u32()
                        try reader.skip(version == 1 ? 8 : 4)
                        let packed = try reader.u16()
                        if packed != 0, packed != 0x7FFF {
                            let letters = [(packed >> 10) & 0x1F, (packed >> 5) & 0x1F, packed & 0x1F].map { Character(UnicodeScalar(UInt8($0 + 0x60))) }
                            if letters.allSatisfy({ $0.isLetter }) { language = String(letters) }
                        }
                    } else if child == "hdlr" {
                        var reader = MP4ByteReader(data)
                        try reader.skip(8)
                        switch try reader.fourCC() {
                        case "vide": kind = .video
                        case "soun": kind = .audio
                        case "text", "subt", "sbtl": kind = .text
                        default: kind = nil
                        }
                    } else if child == "minf" {
                        for (part, content) in try MP4ByteReader.children(data) where part == "stbl" {
                            for (table, stsd) in try MP4ByteReader.children(content) where table == "stsd" {
                                var reader = MP4ByteReader(stsd)
                                try reader.skip(4)
                                let count = try reader.u32()
                                guard count <= 64 else { throw FMError.invalidData }
                                for _ in 0..<count {
                                    let start = reader.position
                                    let (entryType, size, _) = try reader.boxHeader()
                                    if ["encv", "enca", "enct", "encs"].contains(entryType) {
                                        throw FMError.unsupported("This stream is protected by DRM and can't be saved.")
                                    }
                                    let whole = stsd.subdata(in: (stsd.startIndex + start)..<(stsd.startIndex + start + Int(size)))
                                    try reader.skip(Int(size) - 8)
                                    entries.append(whole)
                                }
                            }
                        }
                    }
                }
            }
        }
        guard let kind, timescale > 0, !entries.isEmpty else { return nil }
        return (id, kind, timescale, entries, width, height, language, edit)
    }

    // MARK: Fragments

    private func moof(_ payload: Data, start: Int64) throws {
        var runs: [Run] = []
        for (type, body) in try MP4ByteReader.children(payload) where type == "traf" {
            var trackID: UInt32 = 0, tfhdFlags: UInt32 = 0, base: Int64?
            var defaults = Defaults(), decode: Int64?
            var trafRuns: [Run] = []
            for (child, data) in try MP4ByteReader.children(body) {
                var reader = MP4ByteReader(data)
                switch child {
                case "tfhd":
                    try reader.skip(1); tfhdFlags = try reader.u24()
                    trackID = try reader.u32()
                    defaults = mapping[trackID]?.defaults ?? Defaults()
                    if tfhdFlags & 0x01 != 0 {
                        base = Int64(bitPattern: try reader.u64())
                        guard let value = base, (0...DownloadPolicy.maximum).contains(value) else { throw FMError.invalidData }
                    }
                    if tfhdFlags & 0x02 != 0 { defaults.description = try reader.u32() }
                    if tfhdFlags & 0x08 != 0 { defaults.duration = try reader.u32() }
                    if tfhdFlags & 0x10 != 0 { defaults.size = try reader.u32() }
                    if tfhdFlags & 0x20 != 0 { defaults.flags = try reader.u32() }
                case "tfdt":
                    let version = try reader.u8(); try reader.skip(3)
                    decode = version == 1 ? Int64(bitPattern: try reader.u64()) : Int64(try reader.u32())
                    guard let value = decode, (0...fragmentTimeLimit).contains(value) else { throw FMError.invalidData }
                case "trun":
                    let version = try reader.u8(); let flags = try reader.u24()
                    let count = Int(try reader.u32())
                    guard count <= 1_000_000 else { throw FMError.tooLarge }
                    let offset: Int64? = flags & 0x01 != 0 ? Int64(Int32(bitPattern: try reader.u32())) : nil
                    let firstFlags: UInt32? = flags & 0x04 != 0 ? try reader.u32() : nil
                    var samples: [(UInt32, UInt32, UInt32, Int32)] = []
                    samples.reserveCapacity(count)
                    for index in 0..<count {
                        let duration = flags & 0x100 != 0 ? try reader.u32() : defaults.duration
                        let size = flags & 0x200 != 0 ? try reader.u32() : defaults.size
                        var sampleFlags = flags & 0x400 != 0 ? try reader.u32() : defaults.flags
                        if index == 0, let firstFlags { sampleFlags = firstFlags }
                        var composition: Int32 = 0
                        if flags & 0x800 != 0 {
                            let raw = try reader.u32()
                            composition = version == 0 ? Int32(clamping: Int64(raw)) : Int32(bitPattern: raw)
                        }
                        samples.append((duration, size, sampleFlags, composition))
                    }
                    let moofBase = tfhdFlags & 0x020000 != 0 || base == nil ? start : fileStart + (base ?? 0)
                    trafRuns.append(Run(track: trackID, base: moofBase, offset: offset, decode: 0, samples: samples,
                                        description: defaults.description, region: region(start)))
                default: break
                }
            }
            guard mapping[trackID] != nil else { continue }
            var time = decode ?? nextDecode[trackID] ?? 0
            for index in trafRuns.indices {
                trafRuns[index].decode = time
                time = try advanced(time, by: trafRuns[index].samples.reduce(0) { $0 + Int64($1.duration) })
            }
            nextDecode[trackID] = time
            runs += trafRuns
        }
        pending = (start, runs)
    }

    private func mdat(_ payload: Data, payloadStart: Int64) throws {
        guard let (_, runs) = pending else { return }
        pending = nil
        let payloadEnd = payloadStart + Int64(payload.count)
        var previousEnd: Int64?
        for run in runs {
            guard let binding = mapping[run.track] else { continue }
            var cursor: Int64 = run.offset.map { run.base + $0 } ?? previousEnd ?? payloadStart
            var time = run.decode
            for sample in run.samples {
                let size = Int64(sample.size)
                guard size > 0, cursor >= payloadStart, cursor + size <= payloadEnd else { throw FMError.invalidData }
                let local = payload.startIndex + Int(cursor - payloadStart)
                let output = tracks[binding.output]
                // The edit list moves the whole track (presentation = decode + offset − shift): the
                // shift goes into the 64-bit decode time, so an empty edit of minutes at a 10 MHz
                // timescale does not overflow the 32-bit composition offset.
                let (shifted, overflow) = time.subtractingReportingOverflow(binding.shift)
                guard !overflow, shifted.magnitude <= UInt64(fragmentTimeLimit) else { throw FMError.invalidData }
                var dts = shifted, duration = Int64(sample.duration), offset = Int64(sample.offset)
                if output.timescale != binding.timescale {
                    let scale = Double(output.timescale) / Double(binding.timescale)
                    dts = try scaled(time, scale); duration = try scaled(duration, scale); offset = try scaled(offset, scale)
                }
                let slot = Int(run.description) - 1
                let description = binding.descriptions.indices.contains(slot) ? binding.descriptions[slot] : binding.descriptions[0]
                queue.append(MediaSample(track: binding.output, dts: dts, cts: Int32(clamping: offset), duration: UInt32(clamping: duration),
                                         sync: sample.flags & 0x0001_0000 == 0, description: description, region: run.region,
                                         data: payload.subdata(in: local..<(local + Int(size)))))
                cursor += size
                time = try advanced(time, by: Int64(sample.duration))
            }
            previousEnd = cursor
        }
    }
}

/// HLS packed audio (raw AAC, AC-3, E-AC-3 or MP3 frames, each segment starting with an ID3 tag
/// whose `com.apple.streaming.transportStreamTimestamp` gives the 90 kHz time of its first frame).
public final class PackedAudioSource: MediaSampleSource {
    public private(set) var tracks: [MediaTrack] = []
    private let input: BufferedByteSource
    private let regions: [Int64]
    private var config: AudioFrameHeader?
    private var description = -1
    private var nextTime: Int64?
    private var pendingPTS: Int64?

    public init(_ bytes: MediaByteSource, discontinuities: [Int64] = []) {
        input = BufferedByteSource(bytes)
        regions = discontinuities.sorted()
    }

    private func region(_ position: Int64) -> Int {
        var low = 0, high = regions.count
        while low < high { let mid = (low + high) / 2; if regions[mid] <= position { low = mid + 1 } else { high = mid } }
        return low
    }

    public func next() throws -> MediaSample? {
        while true {
            let head = try input.peek(10)
            guard head.count >= 8 else { return nil }
            let b = [UInt8](head)
            if b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
                let size = Int(b[6] & 0x7F) << 21 | Int(b[7] & 0x7F) << 14 | Int(b[8] & 0x7F) << 7 | Int(b[9] & 0x7F)
                let total = 10 + size + (b[5] & 0x10 != 0 ? 10 : 0)
                let tag = try input.read(total)
                if let time = Self.timestamp(tag, version: b[3]) { pendingPTS = time }
                continue
            }
            let position = input.position
            let window = try input.peek(16)
            let header = window.withUnsafeBytes { AudioFrameHeader.parse($0, preferring: config?.codec) }
            guard let header else { try input.skip(1); continue }
            let frame = try input.read(header.length)
            guard frame.count == header.length else { return nil }
            if config == nil || config?.config != header.config || config?.sampleRate != header.sampleRate {
                guard header.independent else { continue }
                if tracks.isEmpty { tracks.append(MediaTrack(kind: .audio, timescale: UInt32(header.sampleRate))) }
                config = header
                let entry = header.sampleEntry()
                if let existing = tracks[0].descriptions.firstIndex(of: entry) { description = existing }
                else { tracks[0].descriptions.append(entry); description = tracks[0].descriptions.count - 1 }
            }
            let rate = Int64(tracks[0].timescale)
            let duration = max(1, Int64(header.samples) * rate / Int64(max(1, header.sampleRate)))
            var time: Int64
            if let pts = pendingPTS {
                time = pts * rate / 90_000
                if let expected = nextTime, abs(time - expected) <= duration / 2 { time = expected }
                pendingPTS = nil
            } else { time = nextTime ?? 0 }
            nextTime = time + duration
            let payload = frame.subdata(in: (frame.startIndex + header.header)..<frame.endIndex)
            return MediaSample(track: 0, dts: time, cts: 0, duration: UInt32(clamping: duration), sync: true, description: description,
                               region: region(position), data: payload)
        }
    }

    static func timestamp(_ tag: Data, version: UInt8) -> Int64? {
        let owner = Data("com.apple.streaming.transportStreamTimestamp".utf8)
        guard let found = tag.range(of: owner), found.upperBound + 9 <= tag.endIndex, tag[found.upperBound] == 0 else { return nil }
        var value: Int64 = 0
        for index in 1...8 { value = value << 8 | Int64(tag[found.upperBound + index]) }
        return value & ((1 << 33) - 1)
    }
}

/// The latest decode time a fragment may claim. Live packagers write wall-clock times (about
/// 1.7 × 10^16 at a 10 MHz timescale), so the bound is wide; sums past it are refused, not wrapped.
let fragmentTimeLimit: Int64 = 1 << 62

/// `time + step`, refusing a timeline that runs past `fragmentTimeLimit` (hostile input).
func advanced(_ time: Int64, by step: Int64) throws -> Int64 {
    let (sum, overflow) = time.addingReportingOverflow(step)
    guard !overflow, sum <= fragmentTimeLimit else { throw FMError.invalidData }
    return sum
}

/// `value × scale` as ticks, refusing results an Int64 cannot hold (damaged or hostile input).
func scaled(_ value: Int64, _ scale: Double) throws -> Int64 {
    let result = (Double(value) * scale).rounded()
    guard result.isFinite, abs(result) < 9.0e18 else { throw FMError.invalidData }
    return Int64(result)
}
