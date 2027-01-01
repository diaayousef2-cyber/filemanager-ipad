import XCTest
@testable import FileManagerCore

/// Streams as they come from real packagers, where the join used to lose or shift something: inserts with other
/// stream numbers, marks that only one track has, narrow pictures, fragments cut one picture at a time.
final class MediaRepairTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/Streams")
    private func fixture(_ name: String) throws -> Data { try Data(contentsOf: Self.fixtures.appendingPathComponent(name)) }
    private func all(_ source: MediaSampleSource) throws -> [MediaSample] {
        var result: [MediaSample] = []
        while let sample = try source.next() { result.append(sample) }
        return result
    }

    // MARK: Transport streams

    private static func sum(_ bytes: [UInt8]) -> UInt32 {
        var sum: UInt32 = .max
        for byte in bytes {
            sum ^= UInt32(byte) << 24
            for _ in 0..<8 { sum = sum & 0x8000_0000 != 0 ? sum << 1 ^ 0x04C1_1DB7 : sum << 1 }
        }
        return sum
    }
    /// The same segment with every stream number but the first table's moved up by `shift`.
    private func renumbered(_ data: Data, by shift: Int, sound: UInt8? = nil, damaged: Bool = false) -> Data {
        var bytes = [UInt8](data), tables = Set<Int>()
        func move(_ at: Int) {
            let pid = (Int(bytes[at] & 0x1F) << 8 | Int(bytes[at + 1])) + shift
            bytes[at] = bytes[at] & 0xE0 | UInt8(pid >> 8); bytes[at + 1] = UInt8(pid & 0xFF)
        }
        for packet in stride(from: 0, to: bytes.count - 187, by: 188) {
            let pid = Int(bytes[packet + 1] & 0x1F) << 8 | Int(bytes[packet + 2])
            if pid == 0x1FFF || pid == 0x11 { continue }
            if (pid == 0 || tables.contains(pid)), bytes[packet + 1] & 0x40 != 0 {
                var at = packet + 4 + (bytes[packet + 3] & 0x20 != 0 ? 1 + Int(bytes[packet + 4]) : 0)
                at += 1 + Int(bytes[at])
                let end = at + 3 + (Int(bytes[at + 1] & 0x0F) << 8 | Int(bytes[at + 2])) - 4
                if pid == 0 {
                    for entry in stride(from: at + 8, to: end, by: 4) where bytes[entry] != 0 || bytes[entry + 1] != 0 {
                        tables.insert(Int(bytes[entry + 2] & 0x1F) << 8 | Int(bytes[entry + 3])); move(entry + 2)
                    }
                } else {
                    move(at + 8)
                    var entry = at + 12 + (Int(bytes[at + 10] & 0x0F) << 8 | Int(bytes[at + 11]))
                    while entry < end {
                        if let sound, bytes[entry] != 0x1B { bytes[entry] = sound }
                        move(entry + 1)
                        entry += 5 + (Int(bytes[entry + 3] & 0x0F) << 8 | Int(bytes[entry + 4]))
                    }
                }
                let sum = Self.sum(Array(bytes[at..<end])) ^ (damaged ? 1 : 0)
                for index in 0..<4 { bytes[end + index] = UInt8(sum >> UInt32(24 - 8 * index) & 0xFF) }
            }
            if pid != 0 { move(packet + 1) }
        }
        return Data(bytes)
    }

    func testAnInsertWithOtherStreamNumbersIsNotLost() throws {
        let first = try fixture("a10/h264ts/s000.ts"), second = try fixture("a10/h264ts/s001.ts")
        let plain = TSSampleSource(DataByteSource(first + second), discontinuities: [Int64(first.count)]), expected = try all(plain)
        XCTAssertEqual(try all(TSSampleSource(DataByteSource(renumbered(first, by: 0)))).count, try all(TSSampleSource(DataByteSource(first))).count)
        let source = TSSampleSource(DataByteSource(first + renumbered(second, by: 0x40) + first), discontinuities: [Int64(first.count), Int64(first.count + second.count)])
        let read = try all(source)
        XCTAssertEqual(source.tracks.count, plain.tracks.count, "the insert goes on in the same tracks")
        for region in 0...1 {
            for track in plain.tracks.indices {
                XCTAssertEqual(read.filter { $0.region == region && $0.track == track }.map(\.data), expected.filter { $0.region == region && $0.track == track }.map(\.data), "region \(region), track \(track)")
            }
        }
        XCTAssertGreaterThan(read.filter { $0.region == 2 }.count, 10, "and back")
        // A table damaged on its way changes nothing: the packets of the numbers it names are not read.
        let damaged = try all(TSSampleSource(DataByteSource(first + renumbered(second, by: 0x40, damaged: true))))
        XCTAssertEqual(damaged.count, try all(TSSampleSource(DataByteSource(first))).count)
    }

    /// Sound an MP4 cannot take is said, so that the original is kept, instead of a film gone silent.
    func testUnsupportedSoundIsNotDroppedSilently() throws {
        let stream = renumbered(try fixture("a10/h264ts/s000.ts"), by: 0, sound: 0x11)
        XCTAssertThrowsError(try all(TSSampleSource(DataByteSource(stream)))) { error in
            guard case .unsupported? = error as? FMError else { return XCTFail("\(error)") }
        }
    }

    // MARK: Pictures

    private struct Bits {
        var bits: [Bool] = []
        mutating func put(_ value: Int, _ count: Int) { for bit in stride(from: count - 1, through: 0, by: -1) { bits.append(value >> bit & 1 == 1) } }
        mutating func ue(_ value: Int) { let size = Int.bitWidth - (value + 1).leadingZeroBitCount; put(0, size - 1); put(value + 1, size) }
        var data: Data {
            var all = bits + [true]; while all.count % 8 != 0 { all.append(false) }
            var bytes = Data()
            for at in stride(from: 0, to: all.count, by: 8) {
                bytes.append(all[at..<(at + 8)].reduce(0) { $0 << 1 | ($1 ? 1 : 0) })
                if bytes.suffix(3).elementsEqual([0, 0, 1]) || bytes.suffix(3).elementsEqual([0, 0, 0]) { let last = bytes.removeLast(); bytes.append(contentsOf: [3, last]) }
            }
            return bytes
        }
    }
    /// A baseline picture of 720 × 576 with the given shape of its points.
    private func sps(shape: Int?, custom: (Int, Int)? = nil, colors: [Int]? = nil) -> Data {
        var bits = Bits()
        bits.ue(0); bits.ue(0); bits.ue(2); bits.ue(1); bits.put(0, 1); bits.ue(44); bits.ue(35); bits.put(1, 1); bits.put(1, 1); bits.put(0, 1)
        bits.put(1, 1)
        bits.put(shape == nil ? 0 : 1, 1)
        if let shape { bits.put(shape, 8); if let custom { bits.put(custom.0, 16); bits.put(custom.1, 16) } }
        bits.put(0, 1); bits.put(colors == nil ? 0 : 1, 1)
        if let colors { bits.put(5, 3); bits.put(0, 1); bits.put(1, 1); for color in colors { bits.put(color, 8) } }
        return Data([0x67, 66, 0, 30]) + bits.data
    }

    func testNarrowPicturesKeepTheirShape() throws {
        let wide = try H264SPS(sps(shape: 4, colors: [5, 1, 6]))
        XCTAssertEqual(wide.size.width, 720); XCTAssertEqual(wide.size.height, 576)
        XCTAssertEqual(wide.shown.width, 1047); XCTAssertEqual(wide.shown.height, 576)
        let entry = SampleEntries.avc1(sps: sps(shape: 4, colors: [5, 1, 6]), pps: [Data([0x68, 0xCE])], parsed: wide)
        XCTAssertNotNil(entry.range(of: Data("pasp".utf8) + Data([0, 0, 0, 16, 0, 0, 0, 11])))
        XCTAssertNotNil(entry.range(of: Data("colrnclx".utf8) + Data([0, 5, 0, 1, 0, 6, 0])))
        XCTAssertEqual(try H264SPS(sps(shape: 255, custom: (64, 45))).shown.width, 1024)
        for plain in [sps(shape: nil), sps(shape: 1), sps(shape: 0), sps(shape: 255, custom: (0, 5)), sps(shape: 255, custom: (9000, 1)), sps(shape: 200)] {
            let parsed = try H264SPS(plain)
            XCTAssertEqual(parsed.shown.width, 720)
            XCTAssertNil(SampleEntries.avc1(sps: plain, pps: [Data([0x68])], parsed: parsed).range(of: Data("pasp".utf8)))
        }
        // Cut off in the middle: the picture's size still counts.
        XCTAssertEqual(try H264SPS(sps(shape: 255, custom: (64, 45)).dropLast(3)).size.width, 720)
    }

    // MARK: Fragments

    private func track(_ id: UInt32, _ type: String, scale: UInt32) -> Data {
        let header = BoxWriter.full("tkhd") { $0.zeros(8); $0.u32(id); $0.zeros(60); $0.u32(16 << 16); $0.u32(16 << 16) }
        let mdhd = BoxWriter.full("mdhd") { $0.zeros(8); $0.u32(scale); $0.u32(0); $0.u16(0) }
        let hdlr = BoxWriter.full("hdlr") { $0.u32(0); $0.fourCC(type) }
        let stsd = BoxWriter.full("stsd") { $0.u32(1); $0.bytes(BoxWriter.box(type == "vide" ? "avc1" : "mp4a", Data())) }
        return BoxWriter.box("trak", header + BoxWriter.box("mdia", mdhd + hdlr + BoxWriter.box("minf", BoxWriter.box("stbl", stsd))))
    }
    private func movie(_ tracks: Data...) -> Data { BoxWriter.box("moov", BoxWriter.full("mvhd") { $0.zeros(8); $0.u32(1000) } + tracks.reduce(Data(), +)) }
    /// Samples of `size` bytes each, one second long, all marked as not beginning anything.
    private func fragment(track: UInt32, base: UInt64?, offset: Int32?, time: Data, size: UInt32, count: UInt32, sampleFlags: UInt32 = 0x0101_0000, times: [UInt32]? = nil) -> Data {
        let flags: UInt32 = 0x38 | (base == nil ? 0x020000 : 1)
        let header = BoxWriter.full("tfhd", flags: flags) { box in
            box.u32(track); if let base { box.u64(base) }
            box.u32(1000); box.u32(size); box.u32(sampleFlags)
        }
        let run = BoxWriter.full("trun", flags: (offset == nil ? 0 : 1) | (times == nil ? 0 : 0x800)) { box in box.u32(count); if let offset { box.i32(offset) }; for time in times ?? [] { box.u32(time) } }
        return BoxWriter.box("moof", BoxWriter.box("traf", header + time + run))
    }
    private func decode(_ value: UInt64) -> Data { BoxWriter.full("tfdt", version: 1) { $0.u64(value) } }

    func testSoundAlwaysBegins() throws {
        let stream = movie(track(1, "soun", scale: 1000)) + fragment(track: 1, base: nil, offset: nil, time: decode(0), size: 2, count: 3) + BoxWriter.box("mdat", Data([1, 2, 3, 4, 5, 6]))
        XCTAssertEqual(try all(FragmentSampleSource(DataByteSource(stream))).map(\.sync), [true, true, true])
        let picture = movie(track(1, "vide", scale: 1000)) + fragment(track: 1, base: nil, offset: nil, time: decode(0), size: 2, count: 3) + BoxWriter.box("mdat", Data([1, 2, 3, 4, 5, 6]))
        XCTAssertEqual(try all(FragmentSampleSource(DataByteSource(picture))).map(\.sync), [false, false, false])
    }
    /// Old Smooth Streaming: every picture says that it can begin, and times below zero are written without a sign.
    func testOldPackagersPictures() throws {
        for times in [nil, [0, 1000, UInt32(bitPattern: -500)]] as [[UInt32]?] {
            let stream = movie(track(1, "vide", scale: 1000)) + fragment(track: 1, base: nil, offset: nil, time: Data(), size: 2, count: 3, sampleFlags: 0x4001, times: times) + BoxWriter.box("mdat", Data([1, 2, 3, 4, 5, 6]))
            let samples = try all(FragmentSampleSource(DataByteSource(stream)))
            XCTAssertEqual(samples.map(\.sync), [true, false, false])
            XCTAssertEqual(samples.map(\.cts), times == nil ? [0, 0, 0] : [0, 1000, -500])
        }
    }

    /// Segments fetched one by one name places in the packager's own file.
    func testPlacesOfThePackagersFileAreFollowed() throws {
        var stream = movie(track(1, "vide", scale: 1000))
        for (index, base) in [UInt64(700), 90_000, 5_000_000_000].enumerated() {
            stream += fragment(track: 1, base: base, offset: 0, time: decode(UInt64(index) * 2000), size: 2, count: 2) + BoxWriter.box("mdat", Data([1, 2, 3, 4].map { $0 + UInt8(index) * 10 }))
        }
        let read = try all(FragmentSampleSource(DataByteSource(stream)))
        XCTAssertEqual(read.map(\.data), [Data([1, 2]), Data([3, 4]), Data([11, 12]), Data([13, 14]), Data([21, 22]), Data([23, 24])])
        XCTAssertEqual(read.map(\.dts), [0, 1000, 2000, 3000, 4000, 5000])
    }

    func testSmoothFragmentsSayTheirTime() throws {
        let id = Data([0x6D, 0x1D, 0x9B, 0x05, 0x42, 0xD5, 0x44, 0xE6, 0x80, 0xE2, 0x14, 0x1D, 0xAF, 0xF7, 0x57, 0xB2])
        let time = BoxWriter.box("uuid", id + Data([1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x27, 0x10, 0, 0, 0, 0, 0, 0, 0x07, 0xD0]))
        let stream = movie(track(1, "vide", scale: 1000)) + fragment(track: 1, base: nil, offset: nil, time: time, size: 2, count: 2) + BoxWriter.box("mdat", Data([1, 2, 3, 4]))
        XCTAssertEqual(try all(FragmentSampleSource(DataByteSource(stream))).map(\.dts), [10_000, 11_000])
    }

    // MARK: Joining

    private final class Made: MediaSampleSource {
        let tracks: [MediaTrack]
        private var samples: ArraySlice<MediaSample>
        /// Twenty-five samples a second; `parts` are seconds and the region they belong to.
        init(_ kind: MediaTrackKind, _ parts: [(from: Double, to: Double, region: Int)]) {
            tracks = [MediaTrack(kind: kind, timescale: 1000, width: 16, height: 16, descriptions: [Data([0, 0, 0, 8]) + Data((kind == .video ? "avc1" : "mp4a").utf8)])]
            samples = parts.flatMap { part in
                stride(from: Int(part.from * 1000), to: Int(part.to * 1000), by: 40).map {
                    MediaSample(track: 0, dts: Int64($0), cts: 0, duration: 40, sync: true, description: 0, region: part.region, data: Data([1]))
                }
            }[...]
        }
        func next() throws -> MediaSample? { samples.popFirst() }
    }
    private func shifts(_ tracks: (MediaTrackKind, [(from: Double, to: Double, region: Int)])...) throws -> MP4Muxer.Summary {
        try MP4Muxer(inputs: tracks.map { track in .init(kinds: [track.0]) { Made(track.0, track.1) } }).prepare()
    }

    /// The mark is in the pictures' playlist only: they used to begin again after all of the sound.
    func testAMarkOnlyOneTrackHasMovesNothing() throws {
        let summary = try shifts((.video, [(10, 20, 0), (20, 30, 1)]), (.audio, [(10, 30, 0)]))
        XCTAssertEqual(summary.duration, 20, accuracy: 0.05)
    }
    /// Where the clock does begin anew, the parts still follow each other.
    func testRealBreaksStillJoin() throws {
        let summary = try shifts((.video, [(10, 20, 0), (0, 5, 1), (20, 30, 2)]), (.audio, [(10, 20, 0), (0, 5, 1), (20, 30, 2)]))
        XCTAssertEqual(summary.duration, 25, accuracy: 0.05)
    }
    /// A period without sound: the sound of the one after it stays with its pictures.
    func testAMissingPeriodKeepsTheOthersInPlace() throws {
        let video: [(from: Double, to: Double, region: Int)] = [(0, 10, 0), (0, 5, 1), (0, 10, 2)]
        let muxer = MP4Muxer(inputs: [.init(kinds: [.video]) { Made(.video, video) },
                                      .init(kinds: [.audio]) { RegionNamingSource(Made(.audio, [(0, 10, 0), (0, 10, 1)]), names: [0, 2]) }])
        XCTAssertEqual(try muxer.prepare().duration, 25, accuracy: 0.05)
        XCTAssertEqual(try all(RegionNamingSource(Made(.audio, [(0, 1, 0), (0, 1, 1)]), names: [4, 2])).last?.region, 1, "numbers that fall are not taken")
    }

    // MARK: What a page's player loads

    private func captured(_ pieces: [(Double, Double)]) -> (CapturedTrack, Int) {
        var track = CapturedTrack(), kept = 0
        _ = track.add(.header(.init(container: .mp4, width: 16, height: 16, video: true, audio: false), Data([1])))
        for piece in pieces where track.add(.segment(Data([2]), start: piece.0, end: piece.1)) { kept += 1 }
        return (track, kept)
    }
    func testOnePictureAtATimeIsKept() {
        let frames = (0..<300).map { (Double($0) / 30, Double($0 + 1) / 30) }
        let (track, kept) = captured(frames)
        XCTAssertEqual(kept, 300); XCTAssertEqual(track.ordered().count, 300); XCTAssertEqual(track.gaps(until: 10).count, 0)
        // Loaded again, nothing is written twice; loaded backwards, it comes out in order.
        XCTAssertEqual(captured(frames + frames).1, 300)
        XCTAssertEqual(captured(frames.reversed()).0.ordered().map(\.start), frames.map(\.0))
        // Long pieces overlap by rounding, not by more.
        XCTAssertEqual(captured([(0, 4), (3.98, 8), (7, 8)]).1, 2)
    }

    // MARK: Manifests

    private let base = URL(string: "https://media.example.test/a/index")!

    func testAMarkBeforeTheFirstSegmentCounts() throws {
        let text = "#EXTM3U\n#EXT-X-DISCONTINUITY-SEQUENCE:4\n#EXT-X-MEDIA-SEQUENCE:9\n#EXT-X-DISCONTINUITY\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n"
        guard case .media(let playlist) = try HLSDocument.parse(Data(text.utf8), base: base) else { return XCTFail() }
        XCTAssertEqual(playlist.segments.map(\.discontinuity), [5, 5])
    }

    private func dash(_ periods: String) throws -> DASHPresentation {
        try DASHPresentation(data: Data("<MPD type=\"static\" mediaPresentationDuration=\"PT8S\">\(periods)</MPD>".utf8), base: base)
    }
    private func set(_ kind: String, _ inside: String) -> String { "<AdaptationSet contentType=\"\(kind)\" mimeType=\"\(kind)/mp4\">\(inside)</AdaptationSet>" }

    func testOneUnreadableChoiceLeavesTheOthers() throws {
        let good = "<Representation id=\"good\" bandwidth=\"1\"><SegmentTemplate duration=\"4\" media=\"g$Number$.m4s\" initialization=\"i.mp4\"/></Representation>"
        let bad = "<Representation id=\"bad\" bandwidth=\"2\"><SegmentTemplate timescale=\"1\" media=\"b$Number$.m4s\"><SegmentTimeline><S t=\"5\" d=\"0\"/></SegmentTimeline></SegmentTemplate></Representation>"
        let read = try dash("<Period>\(set("video", good + bad))</Period>")
        XCTAssertEqual(read.representations.map { read.plan($0.id) != nil }, [true])
        XCTAssertThrowsError(try dash("<Period>\(set("video", bad))</Period>"))
        XCTAssertThrowsError(try dash("<Period>\(set("video", bad) + set("audio", good))</Period>"), "sound alone is not the film")
    }
    func testTimelinesRoundedDownAreRead() throws {
        func times(_ second: Int) -> String {
            set("video", "<Representation id=\"v\" bandwidth=\"1\"><SegmentTemplate timescale=\"1000\" media=\"$Time$.m4s\" initialization=\"i.mp4\"><SegmentTimeline><S t=\"0\" d=\"2001\" r=\"1\"/><S t=\"\(second)\" d=\"2000\"/></SegmentTimeline></SegmentTemplate></Representation>")
        }
        let read = try dash("<Period>\(times(4000))</Period>"), plan = try XCTUnwrap(read.representations.first.flatMap { read.plan($0.id) })
        XCTAssertEqual(plan.media.map(\.url.lastPathComponent), ["0.m4s", "2001.m4s", "4000.m4s"])
        XCTAssertThrowsError(try dash("<Period>\(times(2001))</Period>"), "the same piece twice")
    }
    func testTheHeaderLiesBeforeTheIndex() throws {
        let read = try dash("<Period>\(set("video", "<Representation id=\"v\" bandwidth=\"1\"><BaseURL>v.mp4</BaseURL><SegmentBase indexRange=\"800-999\"/></Representation>"))</Period>")
        let plan = try XCTUnwrap(read.representations.first.flatMap { read.plan($0.id) })
        XCTAssertEqual(plan.initialization?.range, HLSByteRange(offset: 0, length: 800))
        XCTAssertEqual(plan.index?.range, HLSByteRange(offset: 800, length: 200))
    }

    // MARK: Subtitles

    func testSubtitlesAfterTheClockTurnedOver() {
        let text = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:90000,LOCAL:00:00:00.000\n\n00:00:01.000 --> 00:00:02.000\nHello\n"
        let turn = Double(UInt64(1) << 33) / 90_000
        XCTAssertEqual(SubtitleMerge.webVTT([(text, 0)], shifts: [0: -(turn - 10)], mapped: true).first?.start ?? 0, 12, accuracy: 0.01)
        XCTAssertEqual(SubtitleMerge.webVTT([(text, 0)], shifts: [0: 3], mapped: true).first?.start ?? 0, 5, accuracy: 0.01)
    }
}
