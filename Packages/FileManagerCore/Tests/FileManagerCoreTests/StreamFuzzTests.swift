import XCTest
@testable import FileManagerCore

/// Seeded fuzzing of everything that reads bytes from the network for downloads (A10): HLS and
/// DASH manifests, segment indexes, payload sniffing, subtitles, and the whole join into one MP4
/// from damaged segments. Nothing may crash, hang or grow without bound; what parses must stay
/// within the documented limits, and a join that succeeds must deliver exactly the bytes it announced.
///
/// More rounds: `FUZZ_ROUNDS=20000 swift test --filter StreamFuzzTests` (seed: `FUZZ_SEED`).
final class StreamFuzzTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/Streams")
    private let rounds = Int(ProcessInfo.processInfo.environment["FUZZ_ROUNDS"] ?? "") ?? 1500
    private let base = URL(string: "https://cdn.example.test/show/index.m3u8?token=x")!

    /// SplitMix64: the same seed gives the same cases on every platform.
    private struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }
        mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    }
    private var seed: UInt64 { UInt64(ProcessInfo.processInfo.environment["FUZZ_SEED"] ?? "") ?? 0xA10_F022 }

    /// Numbers that break careless arithmetic.
    private static let hostileNumbers = ["0", "-1", "1", "-0", "2147483647", "2147483648", "4294967296", "9223372036854775807", "9223372036854775808",
                                         "18446744073709551615", "1e308", "-1e308", "NaN", "inf", "0.0000001", "99999999999999999999", "0x7fffffff", "", " ", "3.5.1"]
    private static let hlsTags = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:6", "#EXT-X-MEDIA-SEQUENCE:", "#EXT-X-DISCONTINUITY-SEQUENCE:",
                                  "#EXT-X-DISCONTINUITY", "#EXT-X-ENDLIST", "#EXT-X-GAP", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXTINF:", "#EXT-X-BYTERANGE:",
                                  "#EXT-X-KEY:METHOD=AES-128,URI=\"k.bin\",IV=0x", "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\"",
                                  "#EXT-X-MAP:URI=\"init.mp4\",BYTERANGE=\"", "#EXT-X-STREAM-INF:BANDWIDTH=", "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"",
                                  "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",URI=\"s.m3u8\",NAME=", "#EXT-X-DEFINE:NAME=\"v\",VALUE=\"{$v}{$v}\"",
                                  "#EXT-X-DEFINE:IMPORT=\"q\"", "#EXT-X-PART:DURATION=1,URI=\"p.mp4\"", "#EXT-X-PROGRAM-DATE-TIME:2026-13-45T99:99:99Z",
                                  "#EXT-X-I-FRAME-STREAM-INF:URI=\"i.m3u8\"", "#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES", "seg.ts", "../../../../etc/passwd",
                                  "file:///private/var/x.ts", "javascript:alert(1)", "data:video/mp2t;base64,AAAA", "http://user:pass@host/x.ts", "//other.test/a.ts",
                                  "https://\u{202E}evil.test/\u{0000}.ts", String(repeating: "a", count: 9000)]

    private func fixtureTexts(_ name: String) throws -> [Data] {
        let root = Self.fixtures.appendingPathComponent("a10")
        var result: [Data] = []
        for folder in try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() {
            let file = root.appendingPathComponent(folder).appendingPathComponent(name)
            if let data = try? Data(contentsOf: file) { result.append(data) }
        }
        return result
    }

    /// Line-level and byte-level damage of a text document.
    private func mutateText(_ data: Data, tags: [String], _ random: inout Random) -> Data {
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        for _ in 0..<(1 + random.below(6)) {
            guard !lines.isEmpty else { lines = ["#EXTM3U"]; continue }
            let index = random.below(lines.count)
            switch random.below(9) {
            case 0: lines.remove(at: index)
            case 1: lines.insert(lines[random.below(lines.count)], at: index)
            case 2: lines.insert(tags[random.below(tags.count)] + Self.hostileNumbers[random.below(Self.hostileNumbers.count)], at: index)
            case 3: lines.swapAt(index, random.below(lines.count))
            case 4:
                // Every number on the line becomes a hostile one.
                lines[index] = lines[index].replacingOccurrences(of: #"\d+(\.\d+)?"#, with: Self.hostileNumbers[random.below(Self.hostileNumbers.count)], options: .regularExpression)
            case 5: lines[index] = String(lines[index].prefix(random.below(lines[index].count + 1)))
            case 6: for _ in 0..<random.below(400) { lines.insert(tags[random.below(tags.count)], at: random.below(lines.count + 1)) }
            case 7: lines[index] += String(repeating: ",X=\"\u{FFFD}\"", count: random.below(40))
            default: lines[index] = lines[index].uppercased()
            }
        }
        var bytes = Data(lines.joined(separator: random.chance(10) ? "\r\n" : "\n").utf8)
        if random.chance(25), !bytes.isEmpty {
            for _ in 0..<(1 + random.below(8)) { bytes[bytes.startIndex + random.below(bytes.count)] = UInt8(truncatingIfNeeded: random.next()) }
        }
        if random.chance(5) { bytes.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0) }
        return bytes
    }

    func testHLSPlaylistsSurviveDamage() throws {
        var random = Random(state: seed)
        var seeds = try fixtureTexts("index.m3u8") + fixtureTexts("master.m3u8")
        seeds.append(Data("""
        #EXTM3U
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="en",NAME="English",DEFAULT=YES,URI="a/en.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="fr",NAME="Français",URI="a/fr.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sub",LANGUAGE="en",NAME="English",URI="s/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,AVERAGE-BANDWIDTH=7000000,RESOLUTION=1920x1080,FRAME-RATE=59.94,CODECS="hvc1.2.4.L153.B0,mp4a.40.2",AUDIO="aud",SUBTITLES="sub",VIDEO-RANGE=PQ
        v/1080.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud"
        v/360.m3u8
        """.utf8))
        XCTAssertGreaterThan(seeds.count, 3)
        for round in 0..<rounds {
            let data = mutateText(seeds[round % seeds.count], tags: Self.hlsTags, &random)
            guard let document = try? HLSDocument.parse(data, base: base, imported: ["q": "imported"]) else { continue }
            switch document {
            case .media(let playlist):
                XCTAssertLessThanOrEqual(playlist.segments.count, HLSDocument.maximumSegments)
                for segment in playlist.segments.prefix(200) {
                    XCTAssertTrue(["http", "https"].contains(segment.url.scheme?.lowercased() ?? ""), "round \(round): \(segment.url)")
                    XCTAssertTrue(segment.duration.isFinite && segment.duration >= 0, "round \(round)")
                    if let range = segment.range { XCTAssertTrue(range.offset >= 0 && range.length > 0, "round \(round)") }
                }
                var keys: [HLSKey] = []
                let pieces = StreamPlan.pieces(playlist, keys: &keys)
                XCTAssertLessThanOrEqual(pieces.count, 2 * HLSDocument.maximumSegments)
                XCTAssertTrue(pieces.allSatisfy { $0.region >= 0 && $0.key.map { keys.indices.contains($0) } ?? true }, "round \(round)")
                _ = playlist.duration; _ = playlist.isLive; _ = playlist.drm
            case .master(let master):
                let options = StreamCatalog.options(master, source: base, duration: nil, isLive: false, drm: nil)
                let selection = options.defaultSelection(maximumHeight: random.chance(50) ? 720 : nil, languages: ["fr", "en"])
                _ = options.estimatedBytes(selection)
                let resolved = StreamCatalog.resolve(master, selection: selection)
                if let variant = resolved.variant { XCTAssertTrue(["http", "https"].contains(variant.url.scheme?.lowercased() ?? ""), "round \(round)") }
                for choice in options.video { _ = choice.title; _ = choice.detail }
            }
        }
    }

    func testDASHManifestsSurviveDamage() throws {
        var random = Random(state: seed ^ 0xDA5)
        let originals = [try Data(contentsOf: Self.fixtures.appendingPathComponent("dash/manifest.mpd"))] + (try fixtureTexts("manifest.mpd"))
        let attributes = ["duration", "timescale", "startNumber", "presentationTimeOffset", "r", "d", "t", "bandwidth", "width", "height",
                          "mediaPresentationDuration", "timeShiftBufferDepth", "availabilityStartTime", "start", "indexRange", "range", "endNumber"]
        let values = Self.hostileNumbers + ["PT0S", "PT-5S", "P99999999Y", "PT1.5S", "P1DT2H", "PTS", "0-0", "100-50", "0-18446744073709551615",
                                            "2026-12-12T00:00:00Z", "$Number%0999d$", "$Time$$Number$$Bandwidth$", "../../x", "javascript:x"]
        var parsed = 0
        for round in 0..<rounds {
            var text = String(decoding: originals[round % originals.count], as: UTF8.self)
            for _ in 0..<(1 + random.below(5)) {
                switch random.below(6) {
                case 0, 1:
                    let name = attributes[random.below(attributes.count)]
                    let value = values[random.below(values.count)]
                    if let match = text.range(of: #"\b\#(name)="[^"]*""#, options: .regularExpression) { text.replaceSubrange(match, with: "\(name)=\"\(value)\"") }
                    else if let open = text.range(of: "<SegmentTemplate ") { text.insert(contentsOf: "\(name)=\"\(value)\" ", at: open.upperBound) }
                case 2:
                    // A timeline with many entries and repeats.
                    let entries = (0..<random.below(60)).map { _ in "<S d=\"\(values[random.below(values.count)])\" r=\"\(values[random.below(values.count)])\"/>" }.joined()
                    if let open = text.range(of: "<SegmentTemplate ") { text.insert(contentsOf: "><SegmentTimeline>\(entries)</SegmentTimeline></SegmentTemplate", at: text[open.upperBound...].firstIndex(of: ">") ?? text.endIndex) }
                case 3:
                    // Duplicate or drop whole elements.
                    if let period = text.range(of: #"<Period[\s\S]*?</Period>"#, options: .regularExpression) {
                        if random.chance(50) { text.insert(contentsOf: text[period], at: period.upperBound) } else { text.removeSubrange(period) }
                    }
                case 4: text = String(text.prefix(random.below(text.count + 1)))
                default:
                    var bytes = Data(text.utf8)
                    if !bytes.isEmpty { for _ in 0..<(1 + random.below(6)) { bytes[random.below(bytes.count)] = UInt8(truncatingIfNeeded: random.next()) } }
                    text = String(decoding: bytes, as: UTF8.self)
                }
            }
            guard let presentation = try? DASHPresentation(data: Data(text.utf8), base: URL(string: "https://cdn.example.test/dash/manifest.mpd")!) else { continue }
            parsed += 1
            let options = StreamCatalog.options(presentation, source: base)
            let selection = options.defaultSelection(languages: ["en"])
            for (_, representations) in StreamCatalog.dashTracks(presentation, selection: selection) {
                guard let pieces = try? StreamCatalog.dashPieces(presentation, representations: representations, indexes: [:]) else { continue }
                XCTAssertLessThanOrEqual(pieces.count, 400_000, "round \(round)")
                for piece in pieces.prefix(100) {
                    XCTAssertTrue(["http", "https"].contains(piece.url.scheme?.lowercased() ?? ""), "round \(round): \(piece.url)")
                    XCTAssertTrue(piece.duration.isFinite && piece.duration >= 0, "round \(round)")
                }
            }
        }
        XCTAssertGreaterThan(parsed, rounds / 20, "the mutations should leave many manifests readable")
    }

    func testSegmentIndexesAndSniffingSurviveRandomBytes() {
        var random = Random(state: seed ^ 0x51D)
        let url = URL(string: "https://cdn.example.test/v.mp4")!
        for round in 0..<rounds {
            var bytes = Data((0..<random.below(600)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
            if random.chance(60) {
                // A plausible sidx header with hostile counts and sizes.
                var header = Data([0, 0, 0, 0]) + Data("sidx".utf8) + Data([UInt8(random.below(2)), 0, 0, 0])
                header[3] = UInt8(truncatingIfNeeded: bytes.count + 12 + random.below(64))
                bytes = header + bytes
            }
            if let pieces = try? SegmentIndex.pieces(bytes, offset: Int64(random.below(1 << 20)), url: url) {
                XCTAssertLessThanOrEqual(pieces.count, SegmentIndex.maximumReferences, "round \(round)")
                XCTAssertTrue(pieces.allSatisfy { ($0.range?.length ?? 1) > 0 }, "round \(round)")
            }
            _ = StreamPayload.sniff(bytes)
            _ = StreamPayload.looksLikePage(bytes)
            _ = BrowserMediaKind.from(prefix: bytes)
            _ = BrowserMediaKind.containerExtension(bytes)
            _ = DownloadPolicy.filename(String(decoding: bytes.prefix(300), as: UTF8.self), mime: random.chance(50) ? "video/mp4" : nil)
        }
    }

    func testSubtitlesSurviveDamage() {
        var random = Random(state: seed ^ 0x5B7)
        let words = ["WEBVTT", "\n", "\n\n", "-->", "00:00:01.000", "99:99:99.999", "-00:00:01.000", "00:01.5", "X-TIMESTAMP-MAP=MPEGTS:", "LOCAL:00:00:00.000",
                     "MPEGTS:18446744073709551615", "NOTE", "STYLE", "<b>", "</i>", "&amp;", "<tt xmlns=\"http://www.w3.org/ns/ttml\">", "<p begin=\"", "\" end=\"",
                     "10t", "1e400s", "999999h", "99999999999999999999:00:00.000", "1e300s", "-1e300s", "NaNs", "infh", "<br/>", "</p>", "</tt>", "\u{0000}", "line"]
        for round in 0..<rounds {
            let text = (0..<random.below(80)).map { _ in words[random.below(words.count)] }.joined(separator: random.chance(50) ? " " : "")
            let cues = SubtitleMerge.webVTT([(text, random.below(3)), (text, 0)], shifts: [0: 0, 1: Double(random.below(1000)), 2: 1e9], mapped: random.chance(50))
                + SubtitleMerge.ttml(Data(text.utf8), offset: Double(random.below(100)))
                + ((try? SubtitleMerge.checkedWVTT(Data(text.utf8), start: Double(random.below(100)), end: Double(random.below(200)))) ?? [])
            // Parsers may return odd cues (end before start); the document drops them. It must never trap.
            for cue in cues where cue.start.isFinite && cue.end.isFinite { XCTAssertLessThanOrEqual(abs(cue.start), 1e15, "round \(round)") }
            let document = SubtitleMerge.document(cues)
            XCTAssertTrue(document.hasPrefix("WEBVTT"), "round \(round)")
            // Every cue written is well formed: start before end, both on the clock.
            XCTAssertFalse(document.contains("\n\n\n"), "round \(round)")
            for line in document.split(separator: "\n") where line.contains("-->") {
                let times = line.components(separatedBy: " --> ").map { SubtitleMerge.time(String($0.prefix(12))) }
                XCTAssertTrue(times.count == 2 && times[0] != nil && times[1] != nil && times[0]! < times[1]!, "round \(round): \(line)")
            }
        }
    }

    /// The whole join from damaged spools: it either fails cleanly or delivers exactly what it announced.
    func testJoiningDamagedStreamsNeverCrashesOrLies() throws {
        var random = Random(state: seed ^ 0x3E1)
        func spool(_ folder: String) throws -> Data {
            let directory = Self.fixtures.appendingPathComponent("a10").appendingPathComponent(folder)
            guard case .media(let playlist) = try HLSDocument.parse(try Data(contentsOf: directory.appendingPathComponent("index.m3u8")),
                                                                    base: URL(string: "https://example.test/\(folder)/index.m3u8")!) else { throw FMError.invalidData }
            var data = Data(), lastMap: URL?
            for segment in playlist.segments {
                if let map = segment.map, map.url != lastMap { data.append(try Data(contentsOf: directory.appendingPathComponent(map.url.lastPathComponent))); lastMap = map.url }
                data.append(try Data(contentsOf: directory.appendingPathComponent(segment.url.lastPathComponent)))
            }
            return data
        }
        let sources: [(Data, Int)] = [(try spool("h264ts"), 0), (try spool("fmp4"), 1), (try spool("hevcts"), 0)]
        let packed = try Data(contentsOf: Self.fixtures.appendingPathComponent("a10/packed.adts"))
        var joined = 0
        for round in 0..<max(40, rounds / 25) {
            let (original, kind) = sources[round % sources.count]
            var damaged = original
            for _ in 0..<(random.below(12)) { damaged[damaged.startIndex + random.below(damaged.count)] ^= UInt8(truncatingIfNeeded: random.next() | 1) }
            if kind == 1, random.chance(60) {
                // Hostile values exactly where fragment times, offsets and edits are read.
                for box in ["tfdt", "tfhd", "elst", "mdhd", "trun", "mvhd", "sidx"] {
                    var from = damaged.startIndex
                    while let found = damaged.range(of: Data(box.utf8), in: from..<damaged.endIndex) {
                        from = found.upperBound
                        guard random.chance(50), found.upperBound + 24 <= damaged.endIndex else { continue }
                        let extremes: [UInt64] = [.max, 1 << 63, (1 << 63) - 1, 1 << 52, 0, UInt64(UInt32.max), random.next()]
                        var value = extremes[random.below(extremes.count)].bigEndian
                        let at = found.upperBound + 4 + random.below(12)
                        withUnsafeBytes(of: &value) { damaged.replaceSubrange(at..<(at + 8), with: $0) }
                        if random.chance(50) { damaged[found.upperBound] = 1 } // version 1: 64-bit fields
                    }
                }
            }
            if random.chance(30) { damaged = damaged.prefix(random.below(damaged.count)) }
            if random.chance(20), damaged.count > 1000 {
                // A run of bytes repeated (a segment fetched twice) or dropped.
                let start = random.below(damaged.count - 500), length = 1 + random.below(400)
                if random.chance(50) { damaged.insert(contentsOf: damaged[(damaged.startIndex + start)..<(damaged.startIndex + start + length)], at: damaged.startIndex + start) }
                else { damaged.removeSubrange((damaged.startIndex + start)..<(damaged.startIndex + start + length)) }
            }
            var audio = packed
            if random.chance(50) { for _ in 0..<random.below(6) { audio[audio.startIndex + random.below(audio.count)] ^= 0x5A } }
            let marks = random.chance(30) ? [Int64(random.below(max(1, damaged.count)))] : []
            let video = damaged
            var inputs = [MP4Muxer.Input(kinds: random.chance(50) ? [.video, .audio] : [.video]) {
                kind == 0 ? TSSampleSource(DataByteSource(video), discontinuities: marks) as MediaSampleSource
                    : FragmentSampleSource(DataByteSource(video), discontinuities: marks)
            }]
            if random.chance(50) { inputs.append(MP4Muxer.Input(kinds: [.audio], language: "en") { PackedAudioSource(DataByteSource(audio)) }) }
            let muxer = MP4Muxer(inputs: inputs)
            guard let summary = try? muxer.prepare(), let reader = try? muxer.reader() else { continue }
            var length: Int64 = 0
            do {
                while true { let piece = try reader.read(1 << 20); if piece.isEmpty { break }; length += Int64(piece.count) }
                XCTAssertEqual(length, summary.length, "round \(round)")
                joined += 1
            } catch {}
        }
        XCTAssertGreaterThan(joined, 0, "lightly damaged streams should still join")
    }

    /// The start code after a parameter set is lost: what follows, more than an MP4 header can hold, belongs to it.
    func testAnEndlessParameterSetIsSkipped() throws {
        let original = try Data(contentsOf: Self.fixtures.appendingPathComponent("a10/h264ts/s000.ts"))
        let start = try XCTUnwrap(original.range(of: Data([0, 0, 1, 0x67]))), rest = start.upperBound..<original.endIndex
        let end = try XCTUnwrap(original.range(of: Data([0, 0, 1, 0x68]), in: rest))
        let packet = (start.lowerBound / 188) * 188, tag = original.subdata(in: (packet + 1)..<(packet + 3))
        var video = Data([0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5, 0x21, 0, 1, 0, 1]) + original[start.lowerBound..<end.lowerBound]
        video += Data(repeating: 0x55, count: 70_000) + Data([0, 0, 1, 0x68, 0xEE, 0x3C, 0x80, 0, 0, 1, 0x65, 0x88, 0x84, 0x21])
        while video.count % 184 != 0 { video.append(0x55) }
        var stream = original.subdata(in: 0..<packet)
        for (index, at) in stride(from: 0, to: video.count, by: 184).enumerated() {
            stream += Data([0x47, tag[0] & 0x1F | (index == 0 ? 0x40 : 0), tag[1], 0x10 | UInt8(index & 15)]) + video[at..<(at + 184)]
        }
        let broken = TSSampleSource(DataByteSource(stream))
        while try broken.next() != nil {}
        XCTAssertTrue(broken.tracks.allSatisfy { $0.descriptions.isEmpty })
        // The next good start is read as always.
        let healed = TSSampleSource(DataByteSource(stream + original))
        while try healed.next() != nil {}
        XCTAssertTrue(healed.tracks.contains { $0.kind == .video && !$0.descriptions.isEmpty })
    }
}
