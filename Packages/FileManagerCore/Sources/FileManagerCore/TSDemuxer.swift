import Foundation

public enum MediaTrackKind: String, Codable, Sendable { case video, audio, text }

/// A track of a demultiplexed source: its clock and its sample descriptions (MP4 `stsd` entries).
public struct MediaTrack: Sendable {
    public var kind: MediaTrackKind
    public var timescale: UInt32
    public var width = 0
    public var height = 0
    /// ISO 639-2 code, "und" when unknown.
    public var language = "und"
    public var descriptions: [Data] = []
    /// The sample entry type of the first description ("avc1", "mp4a"…).
    public var codec: String {
        guard let first = descriptions.first, first.count >= 8 else { return "" }
        return String(decoding: first[(first.startIndex + 4)..<(first.startIndex + 8)], as: UTF8.self)
    }
}

/// One coded frame in decode order.
public struct MediaSample {
    /// Index into the source's `tracks`.
    public var track: Int
    /// Decode time in the track's timescale.
    public var dts: Int64
    /// Presentation minus decode time.
    public var cts: Int32
    /// Zero when the next sample's decode time decides.
    public var duration: UInt32
    public var sync: Bool
    /// Index into the track's `descriptions`.
    public var description: Int
    /// Which discontinuity region of the input the sample belongs to.
    public var region: Int
    public var data: Data
}

/// Samples of one or more tracks, in the order they are stored.
public protocol MediaSampleSource: AnyObject {
    var tracks: [MediaTrack] { get }
    func next() throws -> MediaSample?
}

/// A source whose discontinuity regions, which it can only count, get the numbers they have in the manifest: a
/// track that has nothing in one of them must not play everything after it too early.
public final class RegionNamingSource: MediaSampleSource {
    private let source: MediaSampleSource, names: [Int]
    public var tracks: [MediaTrack] { source.tracks }
    /// `names` must rise; otherwise (a broadcast whose numbers began anew) the count stays.
    public init(_ source: MediaSampleSource, names: [Int]) {
        self.source = source
        self.names = zip(names, names.dropFirst()).allSatisfy { $0 < $1 } && names.last ?? 0 <= Int(UInt16.max) ? names : []
    }
    public func next() throws -> MediaSample? {
        guard var sample = try source.next() else { return nil }
        if names.indices.contains(sample.region) { sample.region = names[sample.region] }
        return sample
    }
}

/// MPEG-2 transport stream (ISO/IEC 13818-1): the first H.264/HEVC video and the first AAC, AC-3,
/// E-AC-3 or MPEG audio program of the first program. Packets are re-synchronized after damage,
/// timestamps unwrapped past 2^33, parameter-set changes become new sample descriptions. An insert with
/// streams of other numbers (an advertisement) goes on in the same two tracks.
public final class TSSampleSource: MediaSampleSource {
    public private(set) var tracks: [MediaTrack] = []
    private let input: BufferedByteSource
    private let regions: [Int64]
    private var pmtPID: Int?
    /// A program table that is longer than one packet, so far.
    private var table = Data()
    private var streams: [Int: Elementary] = [:]
    /// The newest time of any stream: pictures and sound are unwrapped against the same one, or one of them could
    /// end up a whole turn of the clock (26 hours) away from the other.
    private var clock: Int64?
    private var queue: [MediaSample] = []
    private var queueHead = 0
    private var ended = false

    private struct VideoPacket {
        var bytes: Data
        let pts: Int64?
        let dts: Int64?
        let position: Int64
    }

    private final class Elementary {
        enum Codec { case h264, hevc, audio }
        let codec: Codec
        var track: Int?
        var buffer = Data()
        var start: Int64 = 0
        // Video
        var parameterSets: (vps: [Data], sps: [Data], pps: [Data]) = ([], [], [])
        var description = -1
        var seenSync = false
        var frameDuration: Int64 = 3003
        var lastVideoDTS: Int64?
        var pendingVideo: VideoPacket?
        var hasAccessUnitDelimiters = false
        // Audio
        var framer = AudioFramer()
        var audioConfig: AudioFrameHeader?
        var nextAudio: Int64?
        init(_ codec: Codec) { self.codec = codec }
        var sound: Bool { codec == .audio }
    }

    public init(_ bytes: MediaByteSource, discontinuities: [Int64] = []) {
        input = BufferedByteSource(bytes)
        regions = discontinuities.sorted()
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

    /// Reads a run of packets (about 96 KB) in place: a long film has tens of millions of them.
    private func step() throws {
        let window = try input.peek(188 * 512)
        guard window.count >= 188 else {
            ended = true
            for (_, stream) in streams.sorted(by: { $0.key < $1.key }) {
                try flush(stream)
                try flushVideo(stream)
            }
            return
        }
        let position = input.position
        var used = 0
        try window.withUnsafeBytes { raw in
            while used + 188 <= raw.count, raw[used] == 0x47 {
                try handle(UnsafeRawBufferPointer(rebasing: raw[used..<(used + 188)]), at: position + Int64(used))
                used += 188
            }
        }
        if used > 0 { try input.skip(Int64(used)) } else { try resynchronize() }
    }

    private func resynchronize() throws {
        let window = try input.peek(188 * 64)
        var offset = 1
        while offset + 376 < window.count {
            let base = window.startIndex + offset
            if window[base] == 0x47, window[base + 188] == 0x47, window[base + 376] == 0x47 { break }
            offset += 1
        }
        try input.skip(Int64(min(offset, max(1, window.count))))
    }

    private func handle(_ packet: UnsafeRawBufferPointer, at position: Int64) throws {
        let pid = Int(packet[1] & 0x1F) << 8 | Int(packet[2])
        let start = packet[1] & 0x40 != 0
        let control = (packet[3] >> 4) & 3
        var offset = 4
        if control == 2 || control == 3 { offset += 1 + Int(packet[4]) }
        guard control == 1 || control == 3, offset < 188 else { return }
        let payload = UnsafeRawBufferPointer(rebasing: packet[offset...])
        if pid == 0 { if start { parsePAT(Data(payload)) }; return }
        if pid == pmtPID {
            if start { table = Data(payload) } else if !table.isEmpty { table.append(contentsOf: payload) }
            // A section has at most 1,024 bytes.
            if table.count > 2_048 { table = Data() } else if try parsePMT(table) { table = Data() }
            return
        }
        guard let stream = streams[pid] else { return }
        if start {
            try flush(stream)
            stream.start = position
            stream.buffer = Data(payload)
        } else if !stream.buffer.isEmpty {
            stream.buffer.append(contentsOf: payload)
            guard stream.buffer.count <= 64 * 1_048_576 else { throw FMError.tooLarge }
        }
    }

    private func section(_ payload: Data) -> [UInt8]? {
        let bytes = [UInt8](payload)
        guard let pointer = bytes.first, Int(pointer) + 4 <= bytes.count else { return nil }
        let start = 1 + Int(pointer)
        let length = Int(bytes[start + 1] & 0x0F) << 8 | Int(bytes[start + 2])
        guard start + 3 + length <= bytes.count, length >= 9 else { return nil }
        return Array(bytes[start..<(start + 3 + length)])
    }

    private func parsePAT(_ payload: Data) {
        // Tables come again and again. Only a whole, undamaged one may change what is read.
        guard let table = section(payload), table[0] == 0, pmtPID == nil || Self.intact(table) else { return }
        var index = 8, programs: [Int] = []
        while index + 4 <= table.count - 4 {
            let program = Int(table[index]) << 8 | Int(table[index + 1])
            let pid = Int(table[index + 2] & 0x1F) << 8 | Int(table[index + 3])
            if program != 0 { programs.append(pid) }
            index += 4
        }
        guard let first = programs.first, pmtPID.map({ !programs.contains($0) }) ?? true else { return }
        pmtPID = first; self.table = Data()
    }

    /// The checksum at a section's end (CRC-32/MPEG-2 over all of it gives zero).
    static func intact(_ table: [UInt8]) -> Bool {
        var sum: UInt32 = .max
        for byte in table {
            sum ^= UInt32(byte) << 24
            for _ in 0..<8 { sum = sum & 0x8000_0000 != 0 ? sum << 1 ^ 0x04C1_1DB7 : sum << 1 }
        }
        return sum == 0
    }

    /// False while more of the table is to come.
    private func parsePMT(_ payload: Data) throws -> Bool {
        guard let table = section(payload) else { return false }
        guard table[0] == 2, streams.isEmpty || Self.intact(table) else { return true }
        let infoLength = Int(table[10] & 0x0F) << 8 | Int(table[11])
        var index = 12 + infoLength
        var video: (Int, Elementary.Codec)?, audio: Int?, unseen = false, unheard = false
        let known = (video: streams.first { !$0.value.sound }, sound: streams.first { $0.value.sound }?.key)
        /// The stream that is read already, if it is still there; else the first one.
        func see(_ pid: Int, _ codec: Elementary.Codec) {
            if video == nil || (pid == known.video?.key && codec == known.video?.value.codec) { video = (pid, codec) }
        }
        func hear(_ pid: Int) { if audio == nil || pid == known.sound { audio = pid } }
        while index + 5 <= table.count - 4 {
            let type = table[index]
            let pid = Int(table[index + 1] & 0x1F) << 8 | Int(table[index + 2])
            let length = Int(table[index + 3] & 0x0F) << 8 | Int(table[index + 4])
            let descriptors = Array(table[(index + 5)..<min(table.count, index + 5 + length)])
            index += 5 + length
            switch type {
            case 0x1B: see(pid, .h264)
            case 0x24: see(pid, .hevc)
            case 0x0F, 0x03, 0x04, 0x81, 0x87: hear(pid)
            case 0x06:
                if Self.describesAudio(descriptors) { hear(pid) }
                if Self.registration(descriptors) == "HEVC" { see(pid, .hevc) }
            // MPEG-1, MPEG-2, MPEG-4 and VVC pictures, LATM sound: an MP4 cannot take them as they are.
            case 0x01, 0x02, 0x10, 0x33: unseen = true
            case 0x11: unheard = true
            case 0xDB, 0xCF, 0xC1, 0xC2:
                throw FMError.unsupported("This stream is protected with sample encryption (DRM) and can't be saved.")
            default: break
            }
        }
        if streams.isEmpty {
            // Nothing may go missing unsaid: a film without its picture or its sound is not the film.
            guard video != nil || audio != nil, !(unseen && video == nil), !(unheard && audio == nil) else { throw FMError.unsupported("The stream has audio or video that an MP4 file cannot hold.") }
        }
        if let (pid, codec) = video, streams[pid]?.codec != codec { try take(pid, codec, instead: known.video?.key) }
        if let audio, streams[audio]?.sound != true { try take(audio, .audio, instead: known.sound) }
        return true
    }

    /// Reads another stream from here on, into the track of the one it follows.
    private func take(_ pid: Int, _ codec: Elementary.Codec, instead old: Int?) throws {
        let next = Elementary(codec)
        if let old, let gone = streams.removeValue(forKey: old) {
            try flush(gone); try flushVideo(gone)
            next.track = gone.track
        }
        streams[pid] = next
    }

    private static func describesAudio(_ descriptors: [UInt8]) -> Bool {
        var index = 0
        while index + 2 <= descriptors.count {
            let tag = descriptors[index], length = Int(descriptors[index + 1])
            if tag == 0x6A || tag == 0x7A || tag == 0x81 { return true }
            if tag == 0x05, length >= 4, index + 6 <= descriptors.count {
                let name = String(decoding: descriptors[(index + 2)..<(index + 6)], as: UTF8.self)
                if name == "AC-3" || name == "EAC3" { return true }
            }
            index += 2 + length
        }
        return false
    }
    private static func registration(_ descriptors: [UInt8]) -> String? {
        var index = 0
        while index + 2 <= descriptors.count {
            let tag = descriptors[index], length = Int(descriptors[index + 1])
            if tag == 0x05, length >= 4, index + 6 <= descriptors.count { return String(decoding: descriptors[(index + 2)..<(index + 6)], as: UTF8.self) }
            index += 2 + length
        }
        return nil
    }

    // MARK: PES

    private func flush(_ stream: Elementary) throws {
        let data = stream.buffer
        stream.buffer = Data()
        guard data.count >= 9 else { return }
        let b = data.startIndex
        guard data[b] == 0, data[b + 1] == 0, data[b + 2] == 1 else { return }
        let flags = data[b + 7]
        let headerLength = Int(data[b + 8])
        guard 9 + headerLength <= data.count else { return }
        var pts: Int64?, dts: Int64?
        if flags & 0x80 != 0, headerLength >= 5 { pts = Self.timestamp(data, at: b + 9) }
        if flags & 0x40 != 0, headerLength >= 10 { dts = Self.timestamp(data, at: b + 14) }
        let declared = Int(data[b + 4]) << 8 | Int(data[b + 5])
        var end = data.endIndex
        if declared > 0 { end = min(end, b + 6 + declared) }
        guard b + 9 + headerLength <= end else { return }
        let payload = data.subdata(in: (b + 9 + headerLength)..<end)
        if let raw = pts { pts = unwrap(raw, after: clock); clock = pts }
        if let raw = dts { dts = unwrap(raw, after: pts ?? clock) }
        switch stream.codec {
        case .h264, .hevc: try packetizeVideo(stream, payload: payload, pts: pts, dts: dts, aligned: data[b + 6] & 4 != 0)
        case .audio: try audio(stream, payload: payload, pts: pts)
        }
    }

    private static func timestamp(_ data: Data, at index: Int) -> Int64 {
        let a = Int64(data[index]), b = Int64(data[index + 1]), c = Int64(data[index + 2]), d = Int64(data[index + 3]), e = Int64(data[index + 4])
        return ((a >> 1) & 7) << 30 | b << 22 | (c >> 1) << 15 | d << 7 | e >> 1
    }
    private func unwrap(_ raw: Int64, after previous: Int64?) -> Int64 {
        guard let previous else { return raw }
        let wrap: Int64 = 1 << 33
        var value = raw + (previous / wrap) * wrap
        if value - previous > wrap / 2 { value -= wrap } else if previous - value > wrap / 2 { value += wrap }
        return value
    }

    private func track(for stream: Elementary, kind: MediaTrackKind, timescale: UInt32) -> Int {
        if let index = stream.track { return index }
        tracks.append(MediaTrack(kind: kind, timescale: timescale))
        stream.track = tracks.count - 1
        return tracks.count - 1
    }

    private func packetizeVideo(_ stream: Elementary, payload: Data, pts: Int64?, dts: Int64?, aligned: Bool) throws {
        // A PES can begin in the middle of a NAL unit. Its timestamp belongs to the
        // next access unit that starts inside it, after the tail of the previous picture.
        if let previous = stream.pendingVideo?.position, region(previous) != region(stream.start) {
            try flushVideo(stream)
            stream.hasAccessUnitDelimiters = false
        }
        var prefix = Data()
        if let bytes = stream.pendingVideo?.bytes { prefix.append(contentsOf: bytes.suffix(3)) }
        let tailCount = prefix.count
        prefix.append(contentsOf: payload.prefix(3))
        func startCode(matching: (UInt8) -> Bool) -> Int? {
            if let start = NALUnits.firstStartCode(prefix, matching: matching), start < tailCount {
                return start - tailCount
            }
            return NALUnits.firstStartCode(payload, matching: matching)
        }
        let hevc = stream.codec == .hevc
        let delimiter = startCode { hevc ? ($0 >> 1) & 0x3F == 35 : $0 & 0x1F == 9 }
        if delimiter != nil { stream.hasAccessUnitDelimiters = true }
        let boundary = delimiter ?? (aligned || !stream.hasAccessUnitDelimiters ? startCode { _ in true } : nil)
        guard let boundary else {
            if stream.pendingVideo != nil {
                stream.pendingVideo?.bytes.append(payload)
                guard (stream.pendingVideo?.bytes.count ?? 0) <= 64 * 1_048_576 else { throw FMError.tooLarge }
            }
            return
        }
        if boundary < 0 { stream.pendingVideo?.bytes.removeLast(-boundary) }
        if boundary > 0 { stream.pendingVideo?.bytes.append(payload.prefix(boundary)) }
        guard (stream.pendingVideo?.bytes.count ?? 0) <= 64 * 1_048_576 else { throw FMError.tooLarge }
        try flushVideo(stream)
        let bytes = boundary < 0 ? Data(repeating: 0, count: -boundary) + payload : Data(payload.dropFirst(boundary))
        stream.pendingVideo = VideoPacket(bytes: bytes, pts: pts, dts: dts, position: stream.start)
    }

    private func flushVideo(_ stream: Elementary) throws {
        guard let packet = stream.pendingVideo else { return }
        stream.pendingVideo = nil
        let payload = packet.bytes, pts = packet.pts, dts = packet.dts
        let hevc = stream.codec == .hevc
        var kept: [Range<Int>] = []
        var sync = false, intra = false, recovery = false
        var sets: (vps: [Data], sps: [Data], pps: [Data]) = ([], [], [])
        for unit in NALUnits.annexB(payload) where !unit.isEmpty {
            let header = payload[unit.lowerBound]
            if hevc {
                let type = (header >> 1) & 0x3F
                switch type {
                case 32: sets.vps.append(payload.subdata(in: unit))
                case 33: sets.sps.append(payload.subdata(in: unit))
                case 34: sets.pps.append(payload.subdata(in: unit))
                case 35, 38: break
                default:
                    if (16...21).contains(type) { sync = true }
                    kept.append(unit)
                }
            } else {
                let type = header & 0x1F
                switch type {
                case 7: sets.sps.append(payload.subdata(in: unit))
                case 8: sets.pps.append(payload.subdata(in: unit))
                case 9, 12, 10, 11: break
                default:
                    if type == 5 { sync = true }
                    if type == 1, kept.allSatisfy({ (payload[$0.lowerBound] & 0x1F) != 1 && (payload[$0.lowerBound] & 0x1F) != 5 }) {
                        var bits = BitReader(nal: payload.subdata(in: unit), skipping: 1)
                        if (try? bits.ue()) != nil, let type = try? bits.ue(), type % 5 == 2 { intra = true }
                    }
                    if type == 6, unit.count > 1, payload[unit.lowerBound + 1] == 6 { recovery = true }
                    kept.append(unit)
                }
            }
        }
        // HEVC may repeat two of the three; the third is still the one from before.
        if hevc, sets.vps.isEmpty { sets.vps = stream.parameterSets.vps }
        // A lost start code can glue a picture to its parameters; the MP4 header holds at most 64 KB of each.
        if !sets.sps.isEmpty, !sets.pps.isEmpty, (sets.vps + sets.sps + sets.pps).allSatisfy({ $0.count <= 65_535 }), (sets.sps != stream.parameterSets.sps || sets.pps != stream.parameterSets.pps || sets.vps != stream.parameterSets.vps) {
            let entry: Data
            if hevc {
                guard let parsed = try? HEVCSPS(sets.sps[0]) else { return }
                entry = SampleEntries.hvc1(vps: sets.vps, sps: sets.sps, pps: sets.pps, parsed: parsed)
                let index = track(for: stream, kind: .video, timescale: 90_000)
                tracks[index].width = parsed.size.width; tracks[index].height = parsed.size.height
            } else {
                guard let parsed = try? H264SPS(sets.sps[0]) else { return }
                entry = SampleEntries.avc1(sps: sets.sps[0], pps: sets.pps, parsed: parsed)
                let index = track(for: stream, kind: .video, timescale: 90_000)
                tracks[index].width = parsed.shown.width; tracks[index].height = parsed.shown.height
            }
            stream.parameterSets = sets
            let index = stream.track ?? 0
            if let existing = tracks[index].descriptions.firstIndex(of: entry) { stream.description = existing }
            else { tracks[index].descriptions.append(entry); stream.description = tracks[index].descriptions.count - 1 }
        }
        // An intra picture that carries its parameter sets (or a recovery point) is a place to start decoding.
        if !sync, intra, !sets.sps.isEmpty || recovery { sync = true }
        guard stream.description >= 0, let index = stream.track, !kept.isEmpty else { return }
        if !stream.seenSync { guard sync else { return }; stream.seenSync = true }
        let decode: Int64
        if let time = dts ?? pts { decode = time }
        else if let previous = stream.lastVideoDTS { decode = previous + stream.frameDuration }
        else { return }
        if let previous = stream.lastVideoDTS, decode > previous { stream.frameDuration = min(90_000, decode - previous) }
        stream.lastVideoDTS = decode
        var sample = Data()
        sample.reserveCapacity(payload.count + kept.count * 4)
        for unit in kept {
            let length = UInt32(unit.count)
            sample.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
            sample.append(payload[unit])
        }
        let offset = (pts ?? decode) - decode
        queue.append(MediaSample(track: index, dts: decode, cts: Int32(clamping: offset), duration: 0, sync: sync, description: stream.description,
                                 region: region(packet.position), data: sample))
    }

    private func audio(_ stream: Elementary, payload: Data, pts: Int64?) throws {
        // Bytes carried over from the previous packet end a frame that started there: the new
        // timestamp belongs to the first frame that starts in this packet.
        let carried = stream.framer.pending > 0
        let (buffer, frames) = stream.framer.frames(payload)
        for (position, (header, range)) in frames.enumerated() {
            if stream.audioConfig == nil || stream.audioConfig?.config != header.config || stream.audioConfig?.codec != header.codec || stream.audioConfig?.sampleRate != header.sampleRate {
                guard header.independent else { continue }
                let index = track(for: stream, kind: .audio, timescale: UInt32(header.sampleRate))
                stream.audioConfig = header
                let entry = header.sampleEntry()
                if let existing = tracks[index].descriptions.firstIndex(of: entry) { stream.description = existing }
                else { tracks[index].descriptions.append(entry); stream.description = tracks[index].descriptions.count - 1 }
            }
            guard let index = stream.track, stream.description >= 0 else { continue }
            let data = buffer.subdata(in: range)
            if header.codec == .eac3, !header.independent {
                if let last = queue.indices.last, queue[last].track == index { queue[last].data.append(data) }
                continue
            }
            let rate = Int64(tracks[index].timescale)
            let duration = max(1, Int64(header.samples) * rate / Int64(max(1, header.sampleRate)))
            var time: Int64
            if let pts, position == (carried ? 1 : 0) {
                time = pts * rate / 90_000
                if let next = stream.nextAudio, abs(time - next) <= duration / 2 { time = next }
            } else if let next = stream.nextAudio { time = next }
            else { continue }
            stream.nextAudio = time + duration
            queue.append(MediaSample(track: index, dts: time, cts: 0, duration: UInt32(clamping: duration), sync: true, description: stream.description,
                                     region: region(stream.start), data: data))
        }
    }
}
