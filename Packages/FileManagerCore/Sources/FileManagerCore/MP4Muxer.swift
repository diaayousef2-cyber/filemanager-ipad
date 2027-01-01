import Foundation

/// Writes the audio and video of one or more sources into a single seekable MP4 (ISO/IEC 14496-12)
/// without re-encoding: `moov` first (fast start), one `mdat`, 64-bit chunk offsets.
///
/// Two passes over the inputs. The first collects every sample's size and timing (memory only,
/// about 40 bytes a sample), puts all tracks on one timeline that starts at zero, joins
/// discontinuities (HLS `#EXT-X-DISCONTINUITY`, DASH periods, timestamp resets) so that each one
/// continues where the previous ended, and lays out the file. The second reads the inputs again
/// and produces the bytes in order, so the output can be streamed into an encrypted file whose
/// length must be known up front. A source that yields other samples the second time is an error.
public final class MP4Muxer {
    public struct Input {
        public var open: () throws -> MediaSampleSource
        public var kinds: Set<MediaTrackKind>
        /// ISO 639 language of the input's audio, when the manifest knows it better than the container.
        public var language: String?
        public init(kinds: Set<MediaTrackKind> = [.video, .audio], language: String? = nil, open: @escaping () throws -> MediaSampleSource) {
            self.open = open; self.kinds = kinds; self.language = language
        }
    }
    public struct Summary: Sendable {
        public var length: Int64
        /// Seconds of the longest track.
        public var duration: Double
        public var videoCodec: String?
        public var audioCodecs: [String]
        public var width: Int
        public var height: Int
        /// Seconds added to each discontinuity region's own timestamps (region → shift), for aligning
        /// subtitles that use the inputs' clock.
        public var regionShifts: [Int: Double]
    }

    private struct Record: Equatable {
        var track: Int32
        var size: UInt32
        var dts: Int64
        var cts: Int32
        var duration: UInt32
        var sync: Bool
        var description: UInt16
        var region: UInt16

        /// Shared by both passes. Do not silently collapse distinct descriptions or regions.
        init?(_ sample: MediaSample, tracks: [MediaTrack], kinds: Set<MediaTrackKind>) throws {
            guard tracks.indices.contains(sample.track), kinds.contains(tracks[sample.track].kind),
                  tracks[sample.track].kind != .text, !sample.data.isEmpty, sample.data.count <= 512 * 1_048_576 else { return nil }
            guard let track = Int32(exactly: sample.track), let description = UInt16(exactly: sample.description),
                  let region = UInt16(exactly: sample.region) else { throw FMError.invalidData }
            self.track = track; size = UInt32(sample.data.count); dts = sample.dts; cts = sample.cts
            duration = sample.duration; sync = sample.sync; self.description = description; self.region = region
        }
    }
    private struct Output {
        var kind: MediaTrackKind
        var timescale: UInt32
        var width: Int
        var height: Int
        var language: String
        var descriptions: [Data]
        /// (input, record) in decode order.
        var samples: [(input: Int, record: Int)] = []
        var decode: [Int64] = []
        var durations: [UInt32] = []
        var offsets: [Int32] = []
        /// Track time before its first frame, and the media time of that frame (the edit list).
        var leadIn: Int64 = 0
        var mediaStart: Int64 = 0
        var mediaDuration: Int64 = 0
        /// Latest presentation end on the media timeline (after composition offsets).
        var presentationEnd: Int64 = 0
        var chunkOffsets: [Int64] = []
        var chunkRuns: [(first: Int, count: Int, description: Int)] = []
    }

    private let inputs: [Input]
    private var records: [[Record]] = []
    private var outputs: [Output] = []
    private var routing: [[Int: Int]] = []
    private var sourceFormats: [[Int: MediaTrack]] = []
    private var order: [UInt8] = []
    private var header = Data()
    private var mediaBytes: Int64 = 0
    /// Subtitles, title and picture, made once the timeline is known (`MP4Extras.swift`).
    private let makeExtras: (([Int: Double]) throws -> MP4Extras)?
    private var extras = MP4Extras(), texts: [MP4TextSamples] = []
    private(set) public var summary: Summary?

    public init(inputs: [Input], extras: (([Int: Double]) throws -> MP4Extras)? = nil) {
        self.inputs = inputs; makeExtras = extras
    }

    /// The first pass. Returns the length of the file `reader()` will produce.
    @discardableResult
    public func prepare(progress: (Int) -> Void = { _ in }) throws -> Summary {
        // A failed second preparation must not leave the previous generation readable.
        resetPlan()
        defer { if summary == nil { resetPlan() } }
        guard !inputs.isEmpty, inputs.count <= 32 else { throw FMError.invalidData }
        var sourceTracks: [[MediaTrack]] = []
        var counted = 0, accepted = 0, acceptedBytes: Int64 = 0
        // The first picture of each description, where the header may need its parameter sets.
        struct Place: Hashable { let input: Int, track: Int, description: Int }
        var firsts: [Place: Data] = [:]
        for input in inputs {
            let source = try input.open()
            var list: [Record] = []
            while let sample = try source.next() {
                counted += 1
                if counted & 1023 == 0 {
                    if Task.isCancelled { throw CancellationError() }
                    progress(counted)
                }
                guard let record = try Record(sample, tracks: source.tracks, kinds: input.kinds) else { continue }
                guard accepted < 20_000_000, Int64(record.size) <= DownloadPolicy.maximum - acceptedBytes else { throw FMError.tooLarge }
                accepted += 1; acceptedBytes += Int64(record.size)
                let place = Place(input: records.count, track: Int(record.track), description: Int(record.description))
                if record.sync, firsts[place] == nil, source.tracks[place.track].kind == .video, firsts.count < 256 {
                    let entries = source.tracks[place.track].descriptions
                    firsts[place] = entries.indices.contains(place.description) && AppleEntries.wants(entries[place.description]) ? Data(sample.data.prefix(1 << 20)) : Data()
                }
                list.append(record)
            }
            records.append(list)
            sourceTracks.append(source.tracks)
        }
        // Video tracks first, then audio, in input order.
        for kind in [MediaTrackKind.video, .audio] {
            for (input, tracks) in sourceTracks.enumerated() {
                if routing.count <= input { routing.append(contentsOf: Array(repeating: [:], count: input + 1 - routing.count)) }
                let used = Set(records[input].lazy.map { Int($0.track) })
                for (index, track) in tracks.enumerated() where track.kind == kind && used.contains(index) && !track.descriptions.isEmpty && track.timescale > 0 {
                    routing[input][index] = outputs.count
                    let language = MediaLanguage.code(inputs[input].language ?? track.language)
                    outputs.append(Output(kind: kind, timescale: track.timescale, width: track.width, height: track.height,
                                          language: language,
                                          descriptions: track.descriptions.enumerated().map { AppleEntries.fitted($1, first: firsts[Place(input: input, track: index, description: $0)]) }))
                }
            }
        }
        while routing.count < inputs.count { routing.append([:]) }
        guard !outputs.isEmpty else { throw FMError.unsupported("No audio or video could be read from the download.") }
        for (input, list) in records.enumerated() {
            for (index, record) in list.enumerated() {
                guard let output = routing[input][Int(record.track)] else { continue }
                guard Int(record.description) < outputs[output].descriptions.count else { throw FMError.invalidData }
                outputs[output].samples.append((input, index))
            }
        }
        // Keep the original selected track formats, not normalized output metadata.
        // Descriptor bytes are COW-shared; demuxers can discover them late in either pass.
        sourceFormats = sourceTracks.enumerated().map { input, tracks in
            Dictionary(uniqueKeysWithValues: routing[input].keys.map { ($0, tracks[$0]) })
        }
        let shifts = try normalize()
        extras = try makeExtras?(shifts) ?? MP4Extras()
        texts = extras.texts.map(MP4TextSamples.init).filter { !$0.runs.isEmpty }
        try layout()
        let video = outputs.first { $0.kind == .video }
        let duration = outputs.map { track -> Double in
            Double(track.leadIn + max(0, track.presentationEnd - track.mediaStart)) / Double(track.timescale)
        }.max() ?? 0
        let result = Summary(length: Int64(header.count) + mediaBytes + texts.reduce(0) { $0 + Int64($1.data.count) }, duration: duration,
                             videoCodec: video.map { MediaTrack(kind: .video, timescale: 1, descriptions: $0.descriptions).codec },
                             audioCodecs: outputs.filter { $0.kind == .audio }.map { MediaTrack(kind: .audio, timescale: 1, descriptions: $0.descriptions).codec },
                             width: video?.width ?? 0, height: video?.height ?? 0, regionShifts: shifts)
        summary = result
        return result
    }

    private func resetPlan() {
        summary = nil; records = []; routing = []; sourceFormats = []; outputs = []; order = []; header = Data(); mediaBytes = 0; extras = MP4Extras(); texts = []
    }

    // MARK: Timeline

    /// Puts every track on one timeline; returns the shift of each region in seconds.
    private func normalize() throws -> [Int: Double] {
        // Earliest presentation and latest end of each region, over all tracks.
        var starts: [Int: Double] = [:], ends: [Int: Double] = [:]
        // Regions some track enters without its clock going on from the region before.
        var broken = Set<Int>()
        for track in outputs {
            var here = -1, reached = 0.0
            let scale = Double(track.timescale)
            var typical: Int64 = Int64(track.timescale) / 30
            for (position, slot) in track.samples.enumerated() {
                let record = records[slot.input][slot.record]
                let region = Int(record.region)
                let presentation = Double(try Self.ticks(record.dts, Int64(record.cts))) / scale
                starts[region] = min(starts[region] ?? .infinity, presentation)
                var duration = Int64(record.duration)
                if duration == 0 {
                    if position + 1 < track.samples.count {
                        let next = records[track.samples[position + 1].input][track.samples[position + 1].record]
                        if next.region == record.region, next.dts > record.dts { duration = min(try Self.ticks(next.dts) - (try Self.ticks(record.dts)), Int64(track.timescale) * 10); typical = duration }
                        else { duration = typical }
                    } else { duration = typical }
                }
                ends[region] = max(ends[region] ?? -.infinity, presentation + Double(duration) / scale)
                let decode = Double(record.dts) / scale
                if region != here {
                    if here >= 0, !(-0.05...1).contains(decode - reached) { broken.insert(region) }
                    here = region
                }
                reached = decode + Double(duration) / scale
            }
        }
        var shifts: [Int: Double] = [:]
        var previousEnd: Double?, previousShift = 0.0
        let entered = regionsEntered()
        for region in starts.keys.sorted() {
            guard let start = starts[region], start.isFinite else { continue }
            // A mark between two parts of one clock moves nothing: pictures and sound may not have it at the same
            // place, or only one of them has it at all.
            let shift = previousEnd != nil && entered.contains(region) && !broken.contains(region) ? previousShift : (previousEnd ?? 0) - start
            shifts[region] = shift; previousShift = shift
            if let end = ends[region], end.isFinite { previousEnd = max(previousEnd ?? -.infinity, end + shift) }
        }
        for index in outputs.indices {
            let scale = Int64(outputs[index].timescale)
            let audio = outputs[index].kind == .audio
            var decode: [Int64] = [], presentation: [Int64] = []
            decode.reserveCapacity(outputs[index].samples.count); presentation.reserveCapacity(outputs[index].samples.count)
            var local: Int64 = 0, lastRegion = -1, delta = scale / 30, previousDuration: Int64 = 0
            for slot in outputs[index].samples {
                let record = records[slot.input][slot.record]
                let region = Int(record.region)
                if region != lastRegion { local = 0; lastRegion = region }
                // Times come from the streams: every sum is checked, so damaged or hostile
                // timestamps fail the join instead of trapping.
                let shiftTicks = ((shifts[region] ?? 0) * Double(scale)).rounded()
                guard shiftTicks.isFinite, abs(shiftTicks) <= Double(Self.tickLimit) else { throw FMError.invalidData }
                let shift = Int64(shiftTicks)
                var time = try Self.ticks(record.dts, shift, local)
                if let previous = decode.last {
                    let expected = try Self.ticks(previous, previousDuration > 0 ? previousDuration : delta)
                    if time < previous - scale {
                        // A timestamp reset inside a region: continue after the previous sample.
                        local = try Self.ticks(local, expected, -time); time = expected
                    } else if audio, record.duration > 0, abs(time - expected) <= Int64(record.duration) / 2 {
                        time = expected
                    }
                    if time <= previous { time = previous + 1 }
                    if !audio, time - previous < scale { delta = max(1, time - previous) }
                }
                decode.append(time)
                presentation.append(try Self.ticks(record.dts, Int64(record.cts), shift, local))
                previousDuration = Int64(record.duration)
            }
            // Reordered video shows its first picture a frame or two after the sound starts. Showing it
            // from the very start keeps a picture at time zero, which exact seeks and thumbnails need.
            if !audio, let first = presentation.indices.min(by: { presentation[$0] < presentation[$1] }),
               presentation[first] > 0, presentation[first] <= scale / 2 { presentation[first] = 0 }
            var durations: [UInt32] = []
            durations.reserveCapacity(decode.count)
            for position in decode.indices {
                if position + 1 < decode.count {
                    guard let duration = UInt32(exactly: decode[position + 1] - decode[position]), duration > 0 else { throw FMError.invalidData }
                    durations.append(duration)
                }
                else {
                    let record = records[outputs[index].samples[position].input][outputs[index].samples[position].record]
                    durations.append(record.duration > 0 ? record.duration : UInt32(clamping: max(1, delta)))
                }
            }
            let offsets = zip(presentation, decode).map { $0 - $1 }
            let correction = max(0, -(offsets.min() ?? 0))
            // The table stores bounded offsets and durations. Never calculate an
            // edit from wider values than those actually serialized: clamping a
            // malformed timestamp makes playback and seeking disagree.
            var encoded: [Int32] = []
            encoded.reserveCapacity(offsets.count)
            for offset in offsets {
                let (corrected, overflow) = offset.addingReportingOverflow(correction)
                guard !overflow, let value = Int32(exactly: corrected), value >= 0 else { throw FMError.invalidData }
                encoded.append(value)
            }
            outputs[index].decode = decode
            outputs[index].offsets = encoded
            var end: Int64 = 0, firstShown = Int64.max
            let first = decode.first ?? 0
            for position in decode.indices {
                let shown = try Self.ticks(decode[position] - first, Int64(encoded[position]))
                firstShown = min(firstShown, shown)
                end = max(end, try Self.ticks(shown, Int64(durations[position])))
            }
            outputs[index].presentationEnd = end
            // The media lasts until its last picture ends: players refuse or clip an edit that
            // runs past the declared length. Reject an unrepresentable duration instead of
            // writing a conflicting sample table.
            var total = durations.reduce(Int64(0)) { $0 + Int64($1) }
            if end > total, let last = durations.indices.last {
                guard let value = UInt32(exactly: Int64(durations[last]) + end - total) else { throw FMError.invalidData }
                durations[last] = value
                total = end
            }
            outputs[index].durations = durations
            outputs[index].mediaDuration = total
            let shown = presentation.min() ?? 0, leadIn = max(0, shown)
            let mediaStart = firstShown == Int64.max ? 0 : firstShown
            // Movie edits are expressed at 1,000 ticks/second. Bound their
            // converted values before the nonthrowing box writer uses Int64.
            let movieTicks = (Double(leadIn) + Double(max(0, end - mediaStart))) / Double(scale) * 1000
            guard movieTicks.isFinite, movieTicks <= Double(Self.tickLimit) else { throw FMError.invalidData }
            outputs[index].leadIn = leadIn
            outputs[index].mediaStart = mediaStart
        }
        return shifts
    }

    /// The regions some track comes to from the one just before it (counted among those that are there).
    private func regionsEntered() -> Set<Int> {
        var all = Set<Int>(), steps: [(from: Int, to: Int)] = []
        for track in outputs {
            var here = -1
            for slot in track.samples {
                let region = Int(records[slot.input][slot.record].region)
                guard region != here else { continue }
                if here >= 0 { steps.append((here, region)) }
                all.insert(region); here = region
            }
        }
        let order = all.sorted(), before = Dictionary(uniqueKeysWithValues: zip(order.dropFirst(), order))
        return Set(steps.filter { before[$0.to] == $0.from }.map(\.to))
    }

    /// The furthest a time may be from zero on the joined timeline (2^61 ticks), so differences
    /// of two times still fit in 64 bits.
    static let tickLimit: Int64 = 1 << 61
    static func ticks(_ parts: Int64...) throws -> Int64 {
        var total: Int64 = 0
        for part in parts {
            let (sum, overflow) = total.addingReportingOverflow(part)
            guard !overflow else { throw FMError.invalidData }
            total = sum
        }
        guard total.magnitude <= UInt64(tickLimit) else { throw FMError.invalidData }
        return total
    }

    // MARK: Layout

    private func layout() throws {
        // Interleave inputs by decode time, half a second at a time (alternating frame by frame would
        // make an index entry for every frame, which a player must load first); within an input keep its order.
        var cursors = Array(repeating: 0, count: inputs.count)
        var position: [[Int32]] = records.map { Array(repeating: -1, count: $0.count) }
        for track in outputs {
            for (index, slot) in track.samples.enumerated() { position[slot.input][slot.record] = Int32(index) }
        }
        // A cursor advances once through each original input. Do not allocate a second
        // 8-byte index per sample solely to filter records that are not routed.
        func skipUnused(_ input: Int) {
            while cursors[input] < records[input].count, position[input][cursors[input]] < 0 { cursors[input] += 1 }
        }
        for input in inputs.indices { skipUnused(input) }
        order = []
        order.reserveCapacity(outputs.reduce(0) { $0 + $1.samples.count })
        var offset: Int64 = 0
        var current: (output: Int, description: Int, count: Int, bytes: Int64)?
        for index in outputs.indices { outputs[index].chunkOffsets = []; outputs[index].chunkRuns = [] }
        func nextTime(_ input: Int) -> Double? {
            guard cursors[input] < records[input].count else { return nil }
            let record = cursors[input]
            guard let output = routing[input][Int(records[input][record].track)] else { return nil }
            return Double(outputs[output].decode[Int(position[input][record])]) / Double(outputs[output].timescale)
        }
        var run: (input: Int, until: Double)?
        while true {
            var best: (input: Int, time: Double)?
            if let run, let time = nextTime(run.input), time < run.until { best = (run.input, time) }
            else {
                for input in inputs.indices {
                    if let time = nextTime(input), best == nil || time < best!.time { best = (input, time) }
                }
                run = best.map { ($0.input, $0.time + 0.5) }
            }
            guard let chosen = best else { break }
            if order.count & 1023 == 0 { try Task.checkCancellation() }
            let recordIndex = cursors[chosen.input]
            cursors[chosen.input] += 1; skipUnused(chosen.input)
            let record = records[chosen.input][recordIndex]
            guard let output = routing[chosen.input][Int(record.track)] else { continue }
            let description = Int(record.description)
            if let open = current, open.output == output, open.description == description, open.count < 256, open.bytes < 4 * 1_048_576 {
                current = (output, description, open.count + 1, open.bytes + Int64(record.size))
            } else {
                if let open = current { close(open) }
                outputs[output].chunkOffsets.append(offset)
                current = (output, description, 1, Int64(record.size))
            }
            order.append(UInt8(chosen.input))
            offset += Int64(record.size)
        }
        if let open = current { close(open) }
        mediaBytes = offset
        let ftyp = BoxWriter.box("ftyp") { box in
            box.fourCC("isom"); box.u32(512)
            for brand in ["isom", "iso2", "avc1", "mp41"] { box.fourCC(brand) }
        }
        let draft = moov(base: 0)
        let base = Int64(ftyp.count + draft.count + 16)
        var writer = BoxWriter()
        writer.u32(1); writer.fourCC("mdat"); writer.u64(UInt64(16 + mediaBytes) + texts.reduce(0) { $0 + UInt64($1.data.count) })
        header = ftyp + moov(base: base) + writer.data
    }

    private func close(_ chunk: (output: Int, description: Int, count: Int, bytes: Int64)) {
        let number = outputs[chunk.output].chunkOffsets.count
        if let last = outputs[chunk.output].chunkRuns.last, last.count == chunk.count, last.description == chunk.description { return }
        outputs[chunk.output].chunkRuns.append((number, chunk.count, chunk.description))
    }

    private func moov(base: Int64) -> Data {
        let movieScale: UInt32 = 1000
        var movieDuration: Int64 = 0
        var traks = Data()
        let audioCount = outputs.filter { $0.kind == .audio }.count
        var firstAudio = true
        for (index, track) in outputs.enumerated() {
            let scale = Double(track.timescale)
            let empty = track.leadIn, mediaStart = track.mediaStart
            let shown = max(0, track.presentationEnd - mediaStart)
            let emptyMovie = Int64((Double(empty) / scale * Double(movieScale)).rounded())
            let shownMovie = Int64((Double(shown) / scale * Double(movieScale)).rounded())
            movieDuration = max(movieDuration, emptyMovie + shownMovie)
            let enabled = track.kind == .video || firstAudio
            if track.kind == .audio { firstAudio = false }
            traks.append(trak(track, id: UInt32(index + 1), base: base, emptyMovie: emptyMovie, shownMovie: shownMovie, mediaStart: mediaStart,
                              enabled: enabled, group: track.kind == .audio && audioCount > 1 ? 1 : 0))
        }
        let mvhd = BoxWriter.full("mvhd", version: 1) { box in
            box.u64(0); box.u64(0); box.u32(movieScale); box.u64(UInt64(movieDuration))
            box.u32(0x0001_0000); box.u16(0x0100); box.zeros(10)
            Self.matrix(&box)
            box.zeros(24); box.u32(UInt32(outputs.count + texts.count + 1))
        }
        // The text of all subtitle tracks follows the pictures and the sound.
        var position = base + mediaBytes
        for (index, text) in texts.enumerated() {
            traks.append(text.trak(id: UInt32(outputs.count + index + 1), offset: position, movieDuration: movieDuration))
            position += Int64(text.data.count)
        }
        return BoxWriter.box("moov", mvhd + traks + extras.metadata)
    }

    private static func matrix(_ box: inout BoxWriter) {
        for value: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] { box.u32(value) }
    }

    private func trak(_ track: Output, id: UInt32, base: Int64, emptyMovie: Int64, shownMovie: Int64, mediaStart: Int64, enabled: Bool, group: UInt16) -> Data {
        let tkhd = BoxWriter.full("tkhd", version: 1, flags: enabled ? 3 : 2) { box in
            box.u64(0); box.u64(0); box.u32(id); box.u32(0); box.u64(UInt64(emptyMovie + shownMovie))
            box.zeros(8); box.u16(0); box.u16(group); box.u16(track.kind == .audio ? 0x0100 : 0); box.u16(0)
            Self.matrix(&box)
            box.u32(UInt32(clamping: track.width) << 16); box.u32(UInt32(clamping: track.height) << 16)
        }
        var edits: [(Int64, Int64)] = []
        if emptyMovie > 0 { edits.append((emptyMovie, -1)) }
        edits.append((shownMovie, mediaStart))
        let edts = BoxWriter.box("edts", BoxWriter.full("elst", version: 1) { box in
            box.u32(UInt32(edits.count))
            for (duration, time) in edits { box.u64(UInt64(duration)); box.u64(UInt64(bitPattern: time)); box.u32(0x0001_0000) }
        })
        let mdhd = BoxWriter.full("mdhd", version: 1) { box in
            box.u64(0); box.u64(0); box.u32(track.timescale); box.u64(UInt64(track.mediaDuration))
            let letters = Array(track.language.utf8)
            let packed = letters.count == 3 ? (UInt16(letters[0] &- 0x60) & 0x1F) << 10 | (UInt16(letters[1] &- 0x60) & 0x1F) << 5 | (UInt16(letters[2] &- 0x60) & 0x1F) : 0x55C4
            box.u16(packed); box.u16(0)
        }
        let hdlr = BoxWriter.full("hdlr") { box in
            box.u32(0); box.fourCC(track.kind == .video ? "vide" : "soun"); box.zeros(12)
            box.bytes(Data((track.kind == .video ? "VideoHandler" : "SoundHandler").utf8)); box.u8(0)
        }
        let header = track.kind == .video
            ? BoxWriter.full("vmhd", flags: 1) { $0.zeros(8) }
            : BoxWriter.full("smhd") { $0.zeros(4) }
        let dinf = BoxWriter.box("dinf", BoxWriter.full("dref") { box in
            box.u32(1); box.bytes(BoxWriter.full("url ", flags: 1) { _ in })
        })
        let minf = BoxWriter.box("minf", header + dinf + stbl(track, base: base))
        let mdia = BoxWriter.box("mdia", mdhd + hdlr + minf)
        return BoxWriter.box("trak", tkhd + edts + mdia)
    }

    private func stbl(_ track: Output, base: Int64) -> Data {
        let stsd = BoxWriter.full("stsd") { box in
            box.u32(UInt32(track.descriptions.count))
            for entry in track.descriptions { box.bytes(entry) }
        }
        var timeRuns: [(UInt32, UInt32)] = []
        for duration in track.durations {
            if let last = timeRuns.last, last.1 == duration { timeRuns[timeRuns.count - 1].0 += 1 } else { timeRuns.append((1, duration)) }
        }
        let stts = BoxWriter.full("stts") { box in
            box.u32(UInt32(timeRuns.count)); for (count, delta) in timeRuns { box.u32(count); box.u32(delta) }
        }
        var tables = stsd + stts
        if track.offsets.contains(where: { $0 != 0 }) {
            var runs: [(UInt32, Int32)] = []
            for offset in track.offsets {
                if let last = runs.last, last.1 == offset { runs[runs.count - 1].0 += 1 } else { runs.append((1, offset)) }
            }
            tables += BoxWriter.full("ctts") { box in
                box.u32(UInt32(runs.count)); for (count, offset) in runs { box.u32(count); box.i32(offset) }
            }
        }
        let syncs = track.samples.enumerated().filter { records[$0.element.input][$0.element.record].sync }.map { UInt32($0.offset + 1) }
        if syncs.count < track.samples.count {
            tables += BoxWriter.full("stss") { box in box.u32(UInt32(syncs.count)); for number in syncs { box.u32(number) } }
        }
        tables += BoxWriter.full("stsc") { box in
            box.u32(UInt32(track.chunkRuns.count))
            for run in track.chunkRuns { box.u32(UInt32(run.first)); box.u32(UInt32(run.count)); box.u32(UInt32(run.description + 1)) }
        }
        tables += BoxWriter.full("stsz") { box in
            box.u32(0); box.u32(UInt32(track.samples.count))
            for slot in track.samples { box.u32(records[slot.input][slot.record].size) }
        }
        tables += BoxWriter.full("co64") { box in
            box.u32(UInt32(track.chunkOffsets.count)); for offset in track.chunkOffsets { box.u64(UInt64(base + offset)) }
        }
        return BoxWriter.box("stbl", tables)
    }

    // MARK: Second pass

    /// The file's bytes in order. Call after `prepare()`.
    public func reader() throws -> MediaByteSource {
        guard summary != nil else { throw FMError.invalidData }
        let sources = try inputs.map { try $0.open() }
        return Writer(header: header, tail: texts.reduce(Data()) { $0 + $1.data }, order: order, sources: sources, inputs: inputs, records: records, formats: sourceFormats)
    }

    private final class Writer: MediaByteSource {
        private var buffer: Data
        /// Subtitles, after the last sample.
        private var tail: Data
        private var head = 0
        private var position = 0
        private let order: [UInt8]
        private let sources: [MediaSampleSource]
        private let inputs: [Input]
        private let records: [[Record]]
        private let formats: [[Int: MediaTrack]]
        private var consumed: [Int]
        private var failure: Error?
        private static var changed: FMError { .unsupported("The downloaded media changed while it was being saved. Try saving it again.") }

        init(header: Data, tail: Data, order: [UInt8], sources: [MediaSampleSource], inputs: [Input], records: [[Record]], formats: [[Int: MediaTrack]]) {
            buffer = header; self.tail = tail; self.order = order; self.sources = sources; self.inputs = inputs; self.records = records; self.formats = formats
            consumed = Array(repeating: 0, count: sources.count)
        }

        func read(_ count: Int) throws -> Data {
            if let failure { throw failure }
            guard count > 0 else { return Data() }
            var result = Data()
            result.reserveCapacity(min(count, 1_048_576))
            while result.count < count {
                if head >= buffer.count {
                    buffer = Data(); head = 0
                    guard position < order.count else {
                        guard !tail.isEmpty else { break }
                        buffer = tail; tail = Data()
                        continue
                    }
                    do {
                        if position & 1023 == 0 { try Task.checkCancellation() }
                        let input = Int(order[position])
                        guard let sample = try nextSample(input) else { throw Self.changed }
                        position += 1
                        // Length-driven consumers stop at the promised byte count, not on an
                        // extra read. Validate EOF before releasing the final sample.
                        if position == order.count { try validateEnd() }
                        buffer = sample
                    } catch { failure = error; throw error }
                }
                let take = min(count - result.count, buffer.count - head)
                result.append(buffer[(buffer.startIndex + head)..<(buffer.startIndex + head + take)])
                head += take
            }
            return result
        }

        /// The next sample of `input` that the first pass kept.
        private func nextSample(_ input: Int) throws -> Data? {
            let source = sources[input]
            var visited = 0
            while let sample = try source.next() {
                visited += 1
                if visited & 1023 == 0 { try Task.checkCancellation() }
                guard let current = try Record(sample, tracks: source.tracks, kinds: inputs[input].kinds) else { continue }
                let index = consumed[input]
                guard index < records[input].count, records[input][index] == current else { throw Self.changed }
                consumed[input] += 1
                if formats[input][sample.track] != nil { return sample.data }
            }
            guard consumed[input] == records[input].count else { throw Self.changed }
            return nil
        }

        private func validateEnd() throws {
            for input in sources.indices where !formats[input].isEmpty {
                guard try nextSample(input) == nil else { throw Self.changed }
                // Demuxers may discover descriptions while reading, so compare at EOF.
                let tracks = sources[input].tracks
                for (index, b) in formats[input] {
                    guard tracks.indices.contains(index) else { throw Self.changed }
                    let a = tracks[index]
                    guard a.kind == b.kind, a.timescale == b.timescale, a.width == b.width, a.height == b.height,
                          (inputs[input].language != nil || MediaLanguage.code(a.language) == MediaLanguage.code(b.language)),
                          a.descriptions == b.descriptions else { throw Self.changed }
                }
            }
        }
    }
}

/// ISO 639-2 codes for MP4 track languages.
public enum MediaLanguage {
    public static func code(_ value: String?) -> String {
        guard let raw = value?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init), !raw.isEmpty else { return "und" }
        if raw.count == 3, raw.allSatisfy({ $0.isASCII && $0.isLetter }) { return twoLetter.values.contains(raw) || raw == "und" ? raw : bibliographic[raw] ?? raw }
        return twoLetter[raw] ?? "und"
    }
    private static let bibliographic = ["fre": "fra", "ger": "deu", "chi": "zho", "per": "fas", "dut": "nld", "cze": "ces", "gre": "ell", "arm": "hye", "rum": "ron", "slo": "slk", "alb": "sqi", "bur": "mya", "geo": "kat", "ice": "isl", "mac": "mkd", "mao": "mri", "may": "msa", "baq": "eus", "wel": "cym", "tib": "bod"]
    private static let twoLetter = [
        "en": "eng", "ar": "ara", "fr": "fra", "de": "deu", "es": "spa", "it": "ita", "pt": "por", "ru": "rus", "ja": "jpn", "ko": "kor",
        "zh": "zho", "hi": "hin", "tr": "tur", "nl": "nld", "sv": "swe", "pl": "pol", "fa": "fas", "ur": "urd", "he": "heb", "id": "ind",
        "ms": "msa", "th": "tha", "vi": "vie", "uk": "ukr", "el": "ell", "cs": "ces", "da": "dan", "fi": "fin", "no": "nor", "nb": "nob",
        "hu": "hun", "ro": "ron", "bg": "bul", "hr": "hrv", "sr": "srp", "sk": "slk", "sl": "slv", "bn": "ben", "ta": "tam", "te": "tel",
        "ml": "mal", "mr": "mar", "gu": "guj", "kn": "kan", "pa": "pan", "fil": "fil", "tl": "tgl", "sw": "swa", "am": "amh", "ku": "kur",
        "ps": "pus", "az": "aze", "kk": "kaz", "uz": "uzb", "ca": "cat", "eu": "eus", "gl": "glg", "lt": "lit", "lv": "lav", "et": "est",
        "is": "isl", "ga": "gle", "cy": "cym", "sq": "sqi", "mk": "mkd", "hy": "hye", "ka": "kat", "mn": "mon", "ne": "nep", "si": "sin",
        "km": "khm", "lo": "lao", "my": "mya", "so": "som", "ha": "hau", "yo": "yor", "zu": "zul", "af": "afr"
    ]
}
