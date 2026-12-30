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
    private let regionAtPosition: ((Int64) -> Int)?
    // A fragment can span gigabytes. Keep its compact description, never the whole media body.
    private var spans: [Span] = []
    private var spanIndex = 0, sampleIndex = 0
    private var sampleTime: Int64 = 0
    private var insideMedia = false
    private var mediaEnd: Int64?
    private var defaultsByTrack: [UInt32: Defaults] = [:]
    private var ended = false
    /// Tracks of the current initialization segment, by track ID.
    private var mapping: [UInt32: Binding] = [:]
    private var pending: [Run]?
    private var fileStart: Int64 = 0
    /// Where the fragment whose samples are read next began.
    private var moofStart: Int64 = 0
    private struct DecodeEnd { let time, shift: Int64; let scale: UInt32; let output: Int }
    private var nextDecode: [UInt32: DecodeEnd] = [:]

    private struct Binding {
        var output: Int
        /// Output description of each `stsd` entry, in order.
        var descriptions: [Int]
        var timescale: UInt32
        /// The source edit list: media time shown first, minus any initial delay (track ticks).
        var shift: Int64 = 0
    }
    private struct Defaults { var description: UInt32 = 1, duration: UInt32 = 0, size: UInt32 = 0, flags: UInt32 = 0 }
    private struct Sample {
        var duration: UInt32, size: UInt32, flags: UInt32
        var composition: Int64
    }
    private enum Table {
        case common(Int, Sample, UInt32?)
        case entries([Sample])

        var count: Int {
            switch self { case .common(let n, _, _): return n; case .entries(let values): return values.count }
        }
        /// Where every sample says that it can begin, all but the first are told otherwise.
        mutating func keepFirstSync() {
            let depends: UInt32 = 0x0001_0000
            switch self {
            case .common(let count, var sample, let first):
                guard sample.flags & depends == 0, (first ?? 0) & depends == 0 else { return }
                let own = first ?? sample.flags
                sample.flags |= depends; self = .common(count, sample, own)
            case .entries(var values):
                guard values.allSatisfy({ $0.flags & depends == 0 }) else { return }
                for index in values.indices.dropFirst() { values[index].flags |= depends }
                self = .entries(values)
            }
        }
        subscript(_ index: Int) -> Sample {
            switch self {
            case .common(_, var sample, let first):
                if index == 0, let first { sample.flags = first }
                return sample
            case .entries(let values): return values[index]
            }
        }
    }
    private struct Span { var start: Int64, end: Int64; var order: Int; var run: Run }
    private struct Run {
        var track: UInt32
        var base: Int64
        /// The place is counted from the start of the packager's own file.
        var absolute = false
        var offset: Int64?
        var decode: Int64
        var samples: Table
        var byteLength: Int64, ticks: Int64
        var description: UInt32
        var region: Int
    }

    public init(_ bytes: MediaByteSource, discontinuities: [Int64] = [], kinds: Set<MediaTrackKind> = [.video, .audio],
                regionAtPosition: ((Int64) -> Int)? = nil) {
        input = BufferedByteSource(bytes)
        regions = discontinuities.sorted()
        self.kinds = kinds
        self.regionAtPosition = regionAtPosition
    }

    public func next() throws -> MediaSample? {
        while !ended {
            if insideMedia {
                if let sample = try readSample() { return sample }
            } else { try step() }
        }
        return nil
    }

    private var unfinished: Bool {
        spanIndex < spans.count || (pending?.contains { mapping[$0.track] != nil && $0.samples.count > 0 } ?? false)
    }

    private func region(_ position: Int64) -> Int {
        if let regionAtPosition { return regionAtPosition(position) }
        var low = 0, high = regions.count
        while low < high { let mid = (low + high) / 2; if regions[mid] <= position { low = mid + 1 } else { high = mid } }
        return low
    }

    private func step() throws {
        let head = try input.peek(16)
        if head.count < 8 {
            guard head.isEmpty, !unfinished else { throw FMError.invalidData }
            ended = true; return
        }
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
            guard type == "mdat" else { throw FMError.invalidData }
            try input.skip(header)
            try beginMedia(end: nil)
            return
        }
        guard size >= header, isPlausible(type) else {
            // Damage or junk between segments: look for the next box.
            try input.skip(1)
            return
        }
        guard start <= DownloadPolicy.maximum, size <= DownloadPolicy.maximum - start else { throw FMError.tooLarge }
        switch type {
        case "moov":
            guard !unfinished else { throw FMError.invalidData }
            guard size <= 64 * 1_048_576 else { throw FMError.tooLarge }
            let box = try input.read(Int(size))
            guard box.count == Int(size) else { throw FMError.invalidData }
            try moov(box.subdata(in: (box.startIndex + Int(header))..<box.endIndex))
        case "moof":
            guard !unfinished else { throw FMError.invalidData }
            guard size <= 64 * 1_048_576 else { throw FMError.tooLarge }
            let box = try input.read(Int(size))
            guard box.count == Int(size) else { throw FMError.invalidData }
            try moof(box.subdata(in: (box.startIndex + Int(header))..<box.endIndex), start: start)
        case "mdat":
            let (end, overflow) = start.addingReportingOverflow(size)
            guard !overflow, end <= DownloadPolicy.maximum else { throw FMError.tooLarge }
            try input.skip(header)
            try beginMedia(end: end)
        case "ftyp":
            fileStart = start
            try input.skip(size)
        default:
            try input.skip(size)
        }
    }

    private static let smoothTime = Data([0x6D, 0x1D, 0x9B, 0x05, 0x42, 0xD5, 0x44, 0xE6, 0x80, 0xE2, 0x14, 0x1D, 0xAF, 0xF7, 0x57, 0xB2])

    private func isPlausible(_ type: String) -> Bool {
        ["ftyp", "styp", "moov", "moof", "mdat", "sidx", "ssix", "emsg", "prft", "free", "skip", "mfra", "uuid", "meta", "pdin", "wide"].contains(type)
    }

    // MARK: Initialization

    private func moov(_ payload: Data) throws {
        var trex: [UInt32: Defaults] = [:]
        var found: [(id: UInt32, kind: MediaTrackKind, timescale: UInt32, entries: [Data], width: Int, height: Int, language: String, edit: (empty: Int64, media: Int64))] = []
        var movieScale: UInt32 = 1000
        let children = try MP4ByteReader.children(payload)
        for (type, body) in children where type == "mvhd" {
            var reader = MP4ByteReader(body)
            let version = try reader.u8(); try reader.skip(3)
            try reader.skip(version == 1 ? 16 : 8)
            movieScale = max(1, try reader.u32())
        }
        for (type, body) in children {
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
        defaultsByTrack = trex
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
            let delay = try Self.ticks(track.edit.empty, from: movieScale, to: track.timescale)
            mapping[track.id] = Binding(output: output, descriptions: descriptions, timescale: track.timescale,
                                        shift: track.edit.media - delay)
        }
        nextDecode = nextDecode.filter { mapping[$0.key] != nil }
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
                                    let (entryType, size, header) = try reader.boxHeader()
                                    if ["encv", "enca", "enct", "encs"].contains(entryType) {
                                        throw FMError.unsupported("This stream is protected by DRM and can't be saved.")
                                    }
                                    let whole = stsd.subdata(in: (stsd.startIndex + start)..<(stsd.startIndex + start + Int(size)))
                                    try reader.skip(Int(size) - header)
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
        var runs: [Run] = [], totalSamples = 0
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
                    defaults = defaultsByTrack[trackID] ?? Defaults()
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
                case "uuid":
                    // Smooth Streaming says the time in a box of its own.
                    guard decode == nil, data.starts(with: Self.smoothTime) else { continue }
                    try reader.skip(16)
                    let version = try reader.u8(); try reader.skip(3)
                    let value = version == 1 ? Int64(bitPattern: try reader.u64()) : Int64(try reader.u32())
                    if (0...fragmentTimeLimit).contains(value) { decode = value }
                case "trun":
                    try reader.skip(1); let flags = try reader.u24()
                    let count = Int(try reader.u32())
                    guard count <= 1_000_000 - totalSamples else { throw FMError.tooLarge }
                    totalSamples += count
                    let offset: Int64? = flags & 0x01 != 0 ? Int64(Int32(bitPattern: try reader.u32())) : nil
                    let firstFlags: UInt32? = flags & 0x04 != 0 ? try reader.u32() : nil
                    let fields = (flags & 0xF00).nonzeroBitCount
                    guard fields * 4 * count <= reader.remaining else { throw FMError.invalidData }
                    var table: Table
                    var bytes: Int64 = 0, ticks: Int64 = 0
                    if fields == 0 {
                        // A constant run can describe an entire recording in a few words.
                        table = .common(count, Sample(duration: defaults.duration, size: defaults.size, flags: defaults.flags, composition: 0), firstFlags)
                        bytes = Int64(defaults.size) * Int64(count); ticks = Int64(defaults.duration) * Int64(count)
                    } else {
                        var values: [Sample] = []; values.reserveCapacity(count)
                        for index in 0..<count {
                            let duration = flags & 0x100 != 0 ? try reader.u32() : defaults.duration
                            let size = flags & 0x200 != 0 ? try reader.u32() : defaults.size
                            var sampleFlags = flags & 0x400 != 0 ? try reader.u32() : defaults.flags
                            if index == 0, let firstFlags { sampleFlags = firstFlags }
                            var composition: Int64 = 0
                            if flags & 0x800 != 0 {
                                // Version 0 has no sign, but some packagers write one all the same. No picture waits 2^31 ticks.
                                composition = Int64(Int32(bitPattern: try reader.u32()))
                            }
                            bytes += Int64(size); ticks += Int64(duration)
                            values.append(Sample(duration: duration, size: size, flags: sampleFlags, composition: composition))
                        }
                        table = .entries(values)
                    }
                    // Old packagers mark no picture as depending on another. Players would then begin at any of them: only
                    // the first of the run is one to begin at.
                    if count > 1, let output = mapping[trackID]?.output, tracks[output].kind == .video { table.keepFirstSync() }
                    let absolute = tfhdFlags & 0x020000 == 0 && base != nil
                    trafRuns.append(Run(track: trackID, base: absolute ? fileStart + (base ?? 0) : start, absolute: absolute, offset: offset, decode: 0, samples: table, byteLength: bytes, ticks: ticks,
                                        description: defaults.description, region: region(start)))
                default: break
                }
            }
            // Unselected trafs still occupy space before a selected trun with an implicit offset.
            guard let binding = mapping[trackID] else { runs += trafRuns; continue }
            var time: Int64
            if let decode { time = decode }
            else if let previous = nextDecode[trackID], previous.output == binding.output {
                if previous.scale == binding.timescale && previous.shift == binding.shift { time = previous.time }
                else {
                    // tfdt is optional. Carry the same edited instant across a new initialization
                    // segment, not the old raw ticks interpreted in a different unit.
                    let (oldTime, a) = previous.time.subtractingReportingOverflow(previous.shift)
                    guard !a else { throw FMError.invalidData }
                    let converted = try Self.ticks(oldTime, from: previous.scale, to: binding.timescale)
                    let (newTime, b) = converted.addingReportingOverflow(binding.shift)
                    guard !b, (0...fragmentTimeLimit).contains(newTime) else { throw FMError.invalidData }
                    time = newTime
                }
            } else { time = 0 }
            for index in trafRuns.indices {
                trafRuns[index].decode = time
                time = try advanced(time, by: trafRuns[index].ticks)
            }
            nextDecode[trackID] = DecodeEnd(time: time, shift: binding.shift, scale: binding.timescale, output: binding.output)
            runs += trafRuns
        }
        pending = runs; moofStart = start
    }

    private func beginMedia(end: Int64?) throws {
        if var runs = pending {
            // Segments fetched one by one no longer lie where the packager's file had them. Their first byte is still
            // the first of this box.
            let places = runs.filter { $0.absolute && $0.base != moofStart && $0.samples.count > 0 }.map { $0.base + ($0.offset ?? 0) }
            if let first = places.min(), first < input.position || end.map({ first >= $0 }) ?? false {
                for index in runs.indices where runs[index].absolute && runs[index].base != moofStart { runs[index].base += input.position - first }
            }
            spans.removeAll(keepingCapacity: true); spanIndex = 0; sampleIndex = 0
            var previousEnd = input.position, ordered = true
            for (order, run) in runs.enumerated() where run.samples.count > 0 {
                let origin = run.offset.map { run.base + $0 } ?? previousEnd
                let (end, overflow) = origin.addingReportingOverflow(run.byteLength)
                guard !overflow, origin >= 0, end <= DownloadPolicy.maximum else { throw FMError.invalidData }
                previousEnd = end
                guard mapping[run.track] != nil else { continue }
                if let last = spans.last, origin < last.start { ordered = false }
                spans.append(Span(start: origin, end: end, order: order, run: run))
            }
            // Independent tracks may be listed in a different order from their on-disk bytes.
            if !ordered { spans.sort { ($0.start, $0.order) < ($1.start, $1.order) } }
            var cursor = input.position, previous = [UInt32: Int]()
            for span in spans {
                guard cursor <= span.start else { throw FMError.invalidData }
                if let last = previous[span.run.track], last > span.order {
                    throw FMError.unsupported("This fragment stores one track out of decode order.")
                }
                previous[span.run.track] = span.order
                cursor = span.end
            }
            pending = nil
        }
        mediaEnd = end; insideMedia = true
    }

    private func readSample() throws -> MediaSample? {
        if spanIndex < spans.count {
            let span = spans[spanIndex], run = span.run
            let startsHere = mediaEnd.map { span.start < $0 } ?? true
            if startsHere {
                if let end = mediaEnd, span.end > end { throw FMError.invalidData }
                if sampleIndex == 0 {
                    guard span.start >= input.position else { throw FMError.invalidData }
                    try input.skip(span.start - input.position); sampleTime = run.decode
                }
                guard let binding = mapping[run.track] else { throw FMError.invalidData }
                let sample = run.samples[sampleIndex]
                guard sample.size > 0 else { throw FMError.invalidData }
                guard sample.size <= 64 * 1_048_576 else { throw FMError.unsupported("A single media sample is too large to join in memory.") }
                let payload = try input.read(Int(sample.size))
                guard payload.count == Int(sample.size) else { throw FMError.invalidData }
                let next = try advanced(sampleTime, by: Int64(sample.duration))
                let outputScale = tracks[binding.output].timescale
                let (shifted, a) = sampleTime.subtractingReportingOverflow(binding.shift)
                let (end, b) = next.subtractingReportingOverflow(binding.shift)
                let (presentation, c) = shifted.addingReportingOverflow(sample.composition)
                guard !a, !b, !c else { throw FMError.invalidData }
                let dts = try Self.ticks(shifted, from: binding.timescale, to: outputScale)
                let pts = try Self.ticks(presentation, from: binding.timescale, to: outputScale)
                let finish = try Self.ticks(end, from: binding.timescale, to: outputScale)
                let (delta, durationOverflow) = finish.subtractingReportingOverflow(dts)
                let (composition, offsetOverflow) = pts.subtractingReportingOverflow(dts)
                guard !durationOverflow, !offsetOverflow, let duration = UInt32(exactly: delta), let cts = Int32(exactly: composition) else { throw FMError.invalidData }
                let slot = Int(run.description) - 1
                guard binding.descriptions.indices.contains(slot) else { throw FMError.invalidData }
                sampleTime = next; sampleIndex += 1
                if sampleIndex == run.samples.count { spanIndex += 1; sampleIndex = 0 }
                // Every packet of sound can begin; some packagers mark it like the pictures between two key frames.
                return MediaSample(track: binding.output, dts: dts, cts: cts, duration: duration, sync: tracks[binding.output].kind != .video || sample.flags & 0x0001_0000 == 0,
                                   description: binding.descriptions[slot], region: run.region, data: payload)
            }
        }
        // A later absolute trun may belong to a subsequent mdat. Never read its bytes as this box's padding.
        if let end = mediaEnd {
            guard input.position <= end else { throw FMError.invalidData }
            try input.skip(end - input.position)
        } else { ended = true } // zero-sized mdat is final; all referenced samples were consumed
        if spanIndex == spans.count { spans.removeAll(keepingCapacity: true); spanIndex = 0 }
        insideMedia = false
        return nil
    }

    /// Exact round-to-nearest (ties away from zero), even for wall-clock ticks too large for Double.
    /// Divide first so a valid output does not overflow an intermediate multiplication.
    private static func ticks(_ value: Int64, from source: UInt32, to destination: UInt32) throws -> Int64 {
        guard value.magnitude <= UInt64(fragmentTimeLimit) else { throw FMError.invalidData }
        if source == destination { return value }
        let m = value.magnitude, n = UInt64(destination), d = UInt64(source)
        let (whole, overflow) = (m / d).multipliedReportingOverflow(by: n)
        let fraction = ((m % d) * n + d / 2) / d
        let (total, addOverflow) = whole.addingReportingOverflow(fraction)
        guard !overflow, !addOverflow, total <= UInt64(fragmentTimeLimit) else { throw FMError.invalidData }
        return value < 0 ? -Int64(total) : Int64(total)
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
                guard let size = Self.tagSize(b[6...9], syncsafe: true) else { throw FMError.invalidData }
                try input.skip(10)
                if let time = try tagTimestamp(version: Int(b[3]), flags: b[5], size: size) { pendingPTS = time }
                if b[3] == 4 && b[5] & 0x10 != 0 { try input.skip(10) }
                continue
            }
            let position = input.position
            let window = try input.peek(16)
            let header = window.withUnsafeBytes { AudioFrameHeader.parse($0, preferring: config?.codec) }
            guard let header else { try input.skip(1); continue }
            let frame = try input.read(header.length)
            // A recognized frame promised these bytes. Treating a short read as EOF would
            // let the muxer publish a valid-looking file containing only the preceding frames.
            guard frame.count == header.length else { throw FMError.invalidData }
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

    private static let timestampOwner = Data("com.apple.streaming.transportStreamTimestamp".utf8)
    private static func tagSize<S: Sequence>(_ bytes: S, syncsafe: Bool) -> Int? where S.Element == UInt8 {
        var value = 0
        for byte in bytes {
            guard !syncsafe || byte < 128 else { return nil }
            value = value << (syncsafe ? 7 : 8) | Int(byte)
        }
        return value
    }

    /// An artwork frame can be hundreds of MiB. Its embedded metadata is not a media clock;
    /// only a correctly framed private owner at the beginning of a PRIV frame supplies one.
    private func tagTimestamp(version: Int, flags: UInt8, size: Int) throws -> Int64? {
        var remaining = size
        func skip(_ count: Int) throws {
            guard count >= 0, count <= remaining else { throw FMError.invalidData }
            var left = count
            while left > 0 { try Task.checkCancellation(); let n = min(left, 128 << 10); try input.skip(Int64(n)); left -= n }
            remaining -= count
        }
        func take(_ count: Int) throws -> [UInt8] {
            guard count <= remaining else { throw FMError.invalidData }
            let bytes = try input.read(count); guard bytes.count == count else { throw FMError.invalidData }
            remaining -= count; return Array(bytes)
        }
        // Old tag-wide unsynchronisation/compression cannot be interpreted as plain metadata;
        // keep the audio after the tag's declared physical boundary.
        guard [2, 3, 4].contains(version), !(version < 4 && flags & 0x80 != 0),
              !(version == 2 && flags & 0x40 != 0) else { try skip(remaining); return nil }
        if version >= 3, flags & 0x40 != 0 {
            guard let n = Self.tagSize(try take(4), syncsafe: version == 4) else { throw FMError.invalidData }
            try skip(version == 4 ? n - 4 : n)
        }
        let head = version == 2 ? 6 : 10, idLength = version == 2 ? 3 : 4
        while remaining >= head {
            let h = try take(head)
            if h[0] == 0 { break }
            guard h.prefix(idLength).allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
                  let length = Self.tagSize(h[idLength..<(version == 2 ? 6 : 8)], syncsafe: version == 4),
                  length <= remaining else { throw FMError.invalidData }
            let id = String(decoding: h.prefix(idLength), as: UTF8.self), format = version == 2 ? UInt8(0) : h[9]
            guard id == (version == 2 ? "PRV" : "PRIV"), format & (version == 3 ? 0xC0 : 0x0C) == 0 else { try skip(length); continue }
            let grouped = (version == 4 && format & 0x40 != 0) || (version == 3 && format & 0x20 != 0)
            let prefix = (grouped ? 1 : 0) + (version == 4 && format & 0x01 != 0 ? 4 : 0)
            let owner = Self.timestampOwner, count = min(length, prefix + owner.count + 20)
            let stored = try take(count); var bytes = [UInt8]()
            if version == 4 && (flags & 0x80 != 0 || format & 0x02 != 0) {
                var index = 0
                while index < stored.count {
                    let b = stored[index]; index += 1; bytes.append(b)
                    if b == 0xFF, index < stored.count, stored[index] == 0 { index += 1 }
                }
            } else { bytes = stored }
            if bytes.count >= prefix + owner.count + 9, bytes[prefix..<(prefix + owner.count)].elementsEqual(owner), bytes[prefix + owner.count] == 0 {
                var pts: UInt64 = 0
                for byte in bytes[(prefix + owner.count + 1)..<(prefix + owner.count + 9)] { pts = pts << 8 | UInt64(byte) }
                try skip(remaining); return Int64(pts & ((1 << 33) - 1))
            }
            try skip(length - count)
        }
        try skip(remaining); return nil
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
