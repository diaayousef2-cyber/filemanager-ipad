import Foundation

/// The stream demuxers and the MP4 muxer on recorded streams, then on damaged copies of them.
/// Whatever comes out is read back box by box: players seek by these tables, so every table must agree
/// with the others and with the bytes. Damaged input may be refused, never crash or give a broken file.
@main struct MediaChecks {
    static var failures = 0, checks = 0

    static func check(_ condition: Bool, _ message: @autoclosure () -> String) {
        checks += 1
        if !condition { failures += 1; print("FAILED: \(message())") }
    }

    struct Random {
        var state: UInt64
        mutating func next(_ limit: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(max(1, limit)))
        }
    }

    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count >= 4, arguments[1] == "mux" { try mux(arguments); return }
        if arguments.count == 5, arguments[1] == "join" { try join(arguments); return }
        if arguments.count == 3, arguments[1] == "choices" { try choices(arguments[2]); return }
        let seed = arguments.count > 1 ? UInt64(arguments[1].replacingOccurrences(of: "0x", with: ""), radix: 16) ?? 1 : 1
        let cases = arguments.count > 2 ? Int(arguments[2]) ?? 5_000 : 5_000
        let streams = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FM_STREAMS"] ?? "Tests/Fixtures/Streams")
        try recorded(streams)
        timelineBounds()
        try fuzz(streams, seed: seed, cases: max(200, cases / 10))
        playlists(streams, seed: seed, cases: cases)
        try extracted(seed: seed, cases: cases)
        captions()
        try capture(streams, seed: seed, cases: cases)
        print("MEDIA_CHECKS \(failures == 0 ? "passed" : "FAILED") checks=\(checks) failures=\(failures)")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Inputs

    static func joined(_ folder: URL, _ names: [String]) throws -> (Data, [Int64]) {
        var data = Data(), bounds: [Int64] = []
        for name in names { data.append(try Data(contentsOf: folder.appendingPathComponent(name))); bounds.append(Int64(data.count)) }
        return (data, Array(bounds.dropLast()))
    }

    enum Container { case transport, fragments }
    static func input(_ data: Data, _ container: Container, kinds: Set<MediaTrackKind> = [.video, .audio], regions: [Int64] = []) -> MP4Muxer.Input {
        MP4Muxer.Input(kinds: kinds) {
            switch container {
            case .transport: return TSSampleSource(DataByteSource(data), discontinuities: regions)
            case .fragments: return try FragmentSampleSource(DataByteSource(data), discontinuities: regions)
            }
        }
    }

    static func write(_ muxer: MP4Muxer) throws -> (Data, MP4Muxer.Summary) {
        let summary = try muxer.prepare()
        let reader = try muxer.reader()
        var output = Data()
        while true { let piece = try reader.read(65_536); if piece.isEmpty { break }; output.append(piece) }
        return (output, summary)
    }

    private final class TimestampSource: MediaSampleSource {
        let tracks = [MediaTrack(kind: .video, timescale: 90_000, descriptions: [Data([0, 0, 0, 8, 97, 118, 99, 49])])]
        let samples: [MediaSample]
        var index = 0
        init(_ values: [(Int64, Int32)]) {
            samples = values.map { MediaSample(track: 0, dts: $0.0, cts: $0.1, duration: 3000, sync: true, description: 0, region: 0, data: Data([1])) }
        }
        func next() throws -> MediaSample? {
            guard index < samples.count else { return nil }; defer { index += 1 }; return samples[index]
        }
    }
    static func timelineBounds() {
        let cases: [(String, [(Int64, Int32)])] = [("overflowing composition", [(0, .min), (3000, .max)]), ("overflowing duration", [(0, 0), (Int64(UInt32.max) + 1, 0)]), ("unbounded source clock", [(.max, .max)])]
        for (label, values) in cases {
            let muxer = MP4Muxer(inputs: [MP4Muxer.Input { TimestampSource(values) }])
            do { _ = try muxer.prepare(); check(false, "\(label) must be rejected") }
            catch { check(error as? FMError == .invalidData, "\(label) produces a controlled error") }
        }
    }

    // MARK: Recorded streams

    static func recorded(_ root: URL) throws {
        let base = root.appendingPathComponent("a10")
        let h264 = try joined(base.appendingPathComponent("h264ts"), ["s000.ts", "s001.ts", "s002.ts"])
        let hevc = try joined(base.appendingPathComponent("hevcts"), ["s000.ts", "s001.ts"])
        let mp2 = try joined(base.appendingPathComponent("mp2ts"), ["s000.ts", "s001.ts"])
        let fragments = try joined(base.appendingPathComponent("fmp4"), ["init.mp4", "s000.m4s", "s001.m4s"])
        let video = try joined(base.appendingPathComponent("master/v1"), ["s000.ts", "s001.ts"])
        let audio = try joined(base.appendingPathComponent("master/audio"), ["s000.ts", "s001.ts", "s002.ts"])
        for (name, inputs) in [("h264", [input(h264.0, .transport)]), ("h264 in regions", [input(h264.0, .transport, regions: h264.1)]),
                               ("hevc", [input(hevc.0, .transport)]), ("mp2", [input(mp2.0, .transport)]), ("fragments", [input(fragments.0, .fragments)]),
                               ("separate sound", [input(video.0, .transport, kinds: [.video]), input(audio.0, .transport, kinds: [.audio])])] {
            do {
                let (file, summary) = try write(MP4Muxer(inputs: inputs))
                verify(file, summary, name)
                check(summary.duration > 1, "\(name): has a duration")
                if name == "separate sound" {
                    let tracks = try tables(file)
                    let chunks = tracks.reduce(0) { $0 + $1.chunks.count }, samples = tracks.reduce(0) { $0 + $1.sizes.count }
                    check(chunks * 6 < samples, "\(name): sound and picture are stored in runs (\(chunks) chunks, \(samples) samples)")
                }
            } catch { check(false, "\(name): \(error)") }
        }
    }

    // MARK: Reading a file back

    struct Track {
        var kind = "", scale: UInt32 = 0, media: UInt64 = 0
        var durations: [UInt32] = [], offsets: [Int32] = [], syncs: [UInt32]?, sizes: [UInt32] = []
        var chunks: [UInt64] = [], runs: [(first: UInt32, count: UInt32)] = []
        var edits: [(duration: UInt64, time: Int64)] = []
        var descriptions = 0
    }

    static func tables(_ file: Data) throws -> [Track] {
        var tracks: [Track] = []
        guard let moov = try MP4ByteReader.children(file).first(where: { $0.type == "moov" }) else { throw FMError.invalidData }
        for trak in try MP4ByteReader.children(moov.payload) where trak.type == "trak" {
            var track = Track()
            func walk(_ data: Data) throws {
                for (type, payload) in try MP4ByteReader.children(data) {
                    var reader = MP4ByteReader(payload)
                    switch type {
                    case "mdia", "minf", "stbl", "edts": try walk(payload)
                    case "mdhd": try reader.skip(20); track.scale = try reader.u32(); track.media = try reader.u64()
                    case "hdlr": try reader.skip(8); track.kind = try reader.fourCC()
                    case "elst":
                        try reader.skip(4)
                        for _ in 0..<(try reader.u32()) { track.edits.append((try reader.u64(), Int64(bitPattern: try reader.u64()))); try reader.skip(4) }
                    case "stsd": try reader.skip(4); track.descriptions = Int(try reader.u32())
                    case "stts": try reader.skip(4); for _ in 0..<(try reader.u32()) { let n = try reader.u32(), d = try reader.u32(); track.durations += Array(repeating: d, count: Int(n)) }
                    case "ctts": try reader.skip(4); for _ in 0..<(try reader.u32()) { let n = try reader.u32(), d = try reader.u32(); track.offsets += Array(repeating: Int32(bitPattern: d), count: Int(n)) }
                    case "stss": try reader.skip(4); var list: [UInt32] = []; for _ in 0..<(try reader.u32()) { list.append(try reader.u32()) }; track.syncs = list
                    case "stsc": try reader.skip(4); for _ in 0..<(try reader.u32()) { track.runs.append((try reader.u32(), try reader.u32())); try reader.skip(4) }
                    case "stsz": try reader.skip(8); for _ in 0..<(try reader.u32()) { track.sizes.append(try reader.u32()) }
                    case "co64": try reader.skip(4); for _ in 0..<(try reader.u32()) { track.chunks.append(try reader.u64()) }
                    default: break
                    }
                }
            }
            try walk(trak.payload)
            tracks.append(track)
        }
        return tracks
    }

    static func verify(_ file: Data, _ summary: MP4Muxer.Summary, _ name: String) {
        check(Int64(file.count) == summary.length, "\(name): announced length \(summary.length), wrote \(file.count)")
        guard let boxes = try? MP4ByteReader.children(file), let tracks = try? tables(file) else { check(false, "\(name): boxes are readable"); return }
        check(boxes.map(\.type) == ["ftyp", "moov", "mdat"], "\(name): the index comes first \(boxes.map(\.type))")
        check(!tracks.isEmpty, "\(name): has tracks")
        var stored = 0
        for track in tracks {
            let label = "\(name) \(track.kind)"
            check(track.durations.count == track.sizes.count, "\(label): a duration for each sample")
            check(track.offsets.isEmpty || track.offsets.count == track.sizes.count, "\(label): an offset for each sample")
            check(track.durations.reduce(UInt64(0)) { $0 + UInt64($1) } == track.media, "\(label): sample durations add up to the media length")
            if let syncs = track.syncs { check(syncs.first == 1 && zip(syncs, syncs.dropFirst()).allSatisfy { $0 < $1 } && Int(syncs.last ?? 0) <= track.sizes.count, "\(label): starts on a key frame") }
            // Where each sample is shown on the media's clock.
            var time: Int64 = 0, first = Int64.max, end: Int64 = 0
            for index in track.durations.indices {
                let shown = time + Int64(track.offsets.isEmpty ? 0 : track.offsets[index])
                check(shown >= 0, "\(label): shown before the media starts")
                first = min(first, shown); end = max(end, shown + Int64(track.durations[index]))
                time += Int64(track.durations[index])
            }
            let playing = track.edits.filter { $0.time >= 0 }
            check(playing.count == 1 && track.edits.last?.time == playing.first?.time, "\(label): one edit plays the media")
            if let edit = playing.first {
                check(edit.time == first, "\(label): the edit starts on the first picture (\(edit.time), \(first))")
                let length = Double(edit.duration) / 1000 * Double(track.scale)
                check(Double(edit.time) + length <= Double(track.media) + Double(track.scale) / 500, "\(label): the edit ends with the media")
            }
            if name.hasPrefix("h264") || name == "hevc", track.kind == "vide" { check(track.edits.count == 1, "\(label): a picture at time zero") }
            // Chunks hold exactly the samples, inside the file.
            var sample = 0
            for (index, offset) in track.chunks.enumerated() {
                guard let run = track.runs.last(where: { Int($0.first) <= index + 1 }) else { check(false, "\(label): chunk without a run"); break }
                let size = track.sizes[min(sample, track.sizes.count)..<min(track.sizes.count, sample + Int(run.count))].reduce(0) { $0 + Int($1) }
                check(Int(offset) + size <= file.count, "\(label): chunk \(index) lies in the file")
                sample += Int(run.count); stored += size
            }
            check(sample == track.sizes.count, "\(label): chunks hold every sample (\(sample) of \(track.sizes.count))")
        }
        if let body = boxes.last { check(body.payload.count == stored, "\(name): nothing unaccounted for") }
    }

    // MARK: Damage

    static func fuzz(_ root: URL, seed: UInt64, cases: Int) throws {
        var random = Random(state: seed)
        let base = root.appendingPathComponent("a10")
        let samples: [(Data, Container)] = [
            (try joined(base.appendingPathComponent("h264ts"), ["s000.ts", "s001.ts"]).0, .transport),
            (try joined(base.appendingPathComponent("hevcts"), ["s000.ts"]).0, .transport),
            (try joined(base.appendingPathComponent("mp2ts"), ["s000.ts"]).0, .transport),
            (try joined(base.appendingPathComponent("fmp4"), ["init.mp4", "s000.m4s", "s001.m4s"]).0, .fragments),
        ]
        var saved = 0
        for index in 0..<cases {
            var (data, container) = samples[random.next(samples.count)]
            for _ in 0...random.next(4) {
                guard data.count > 400 else { break }
                let at = random.next(data.count - 200)
                switch random.next(6) {
                case 0: data[at] = UInt8(random.next(256))
                case 1: for step in 0..<min(188, data.count - at) { data[at + step] = UInt8(random.next(256)) }
                case 2: data.removeSubrange(at..<min(data.count, at + 1 + random.next(700)))
                case 3: data.removeSubrange(at..<data.count)
                case 4: data.insert(contentsOf: data.subdata(in: 0..<min(data.count, 1 + random.next(900))), at: at)
                default: for step in 0..<8 { data[at + step] = [0, 0xFF, 0x7F, 0x80][random.next(4)] }
                }
            }
            data = Data(data)
            let regions = random.next(3) == 0 ? [Int64(random.next(data.count + 1)), Int64(random.next(data.count + 1))] : []
            do {
                let (file, summary) = try write(MP4Muxer(inputs: [input(data, container, regions: regions)]))
                verify(file, summary, "damaged \(index)")
                saved += 1
            } catch {}
        }
        check(saved > cases / 4, "most damaged streams are still saved (\(saved) of \(cases))")
    }

    static func playlists(_ root: URL, seed: UInt64, cases: Int) {
        var random = Random(state: seed ^ 0xA5A5)
        let texts = ["aes/index.m3u8", "a10/master/master.m3u8", "a10/fmp4/index.m3u8", "clear/index.m3u8"].compactMap { try? Data(contentsOf: root.appendingPathComponent($0)) }
        check(texts.count == 4, "playlists are there")
        let address = URL(string: "https://media.example/a/index.m3u8?t=1")!
        for text in texts { check((try? HLSDocument.parse(text, base: address)) != nil, "a recorded playlist is read") }
        let lines = ["#EXT-X-KEY:METHOD=AES-128,URI=\"", "#EXT-X-BYTERANGE:99999999999999999999@-1", "#EXTINF:-1e400,", "#EXT-X-MAP:URI=\"\"", "#EXT-X-MEDIA-SEQUENCE:18446744073709551615",
                     "#EXT-X-DEFINE:NAME=\"a\",VALUE=\"{$a}{$a}\"", "{$a}", "\u{FEFF}", "//", "#EXT-X-DISCONTINUITY", "#EXT-X-KEY:METHOD=AES-128,URI=\"k\",IV=0xZZ", "seg.ts"]
        for _ in 0..<cases {
            var parts = String(decoding: texts[random.next(texts.count)], as: UTF8.self).components(separatedBy: "\n")
            for _ in 0...random.next(5) {
                let at = random.next(parts.count)
                switch random.next(4) {
                case 0: parts.insert(lines[random.next(lines.count)], at: at)
                case 1: parts.remove(at: at); if parts.isEmpty { parts = [""] }
                case 2: parts[at] = String(parts[at].prefix(random.next(parts[at].count + 1)))
                default: parts.swapAt(at, random.next(parts.count))
                }
            }
            if case .media(let playlist)? = try? HLSDocument.parse(Data(parts.joined(separator: "\n").utf8), base: address) {
                var keys: [HLSKey] = []
                let pieces = StreamPlan.pieces(playlist, keys: &keys)
                check(pieces.allSatisfy { $0.duration >= 0 && ($0.key.map { $0 < keys.count } ?? true) }, "pieces are usable")
            }
        }
    }

    // MARK: One file

    static func mux(_ arguments: [String]) throws {
        let source = URL(fileURLWithPath: arguments[2])
        let regions = arguments.count > 4 ? arguments[4].split(separator: ",").compactMap { Int64($0) } : []
        let begun = Date()
        let muxer = MP4Muxer(inputs: [.init { TSSampleSource(try FileByteSource(url: source), discontinuities: regions) }])
        print(try muxer.prepare())
        let prepared = Date()
        _ = FileManager.default.createFile(atPath: arguments[3], contents: nil)
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: arguments[3]))
        let reader = try muxer.reader()
        while true { let piece = try reader.read(4 << 20); if piece.isEmpty { break }; try output.write(contentsOf: piece) }
        print("prepare \(prepared.timeIntervalSince(begun))s, write \(Date().timeIntervalSince(prepared))s")
    }
}
