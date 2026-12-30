import XCTest
import AVFoundation
@testable import FileManagerCore

/// Real streams (Tests/Fixtures/Streams/a10, made with ffmpeg) joined into one MP4 and checked by
/// Apple's own reader: every frame decodes, durations and track starts are right (A10).
final class RemuxTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/Streams/a10")

    /// The segments of a fixture playlist concatenated as the download spools them.
    private func spool(_ folder: String, decrypt: Bool = false) throws -> (Data, [Int64]) {
        let directory = Self.fixtures.appendingPathComponent(folder)
        let text = try Data(contentsOf: directory.appendingPathComponent("index.m3u8"))
        guard case .media(let playlist) = try HLSDocument.parse(text, base: URL(string: "https://example.test/\(folder)/index.m3u8")!) else { throw FMError.invalidData }
        var data = Data(), marks: [Int64] = [], last: UInt64?, lastMap: URL?
        for segment in playlist.segments {
            if let previous = last, segment.discontinuity != previous { marks.append(Int64(data.count)) }
            last = segment.discontinuity
            if let map = segment.map, map.url != lastMap { data.append(try Data(contentsOf: directory.appendingPathComponent(map.url.lastPathComponent))); lastMap = map.url }
            var bytes = try Data(contentsOf: directory.appendingPathComponent(segment.url.lastPathComponent))
            if decrypt, let key = segment.key {
                let secret = try Data(contentsOf: directory.appendingPathComponent(key.url!.lastPathComponent))
                bytes = try HLSDecryption.decrypt(bytes, key: secret, iv: key.vector(sequence: segment.sequence))
            }
            data.append(bytes)
        }
        return (data, marks)
    }

    private func mux(_ inputs: [MP4Muxer.Input]) throws -> (URL, MP4Muxer.Summary) {
        let muxer = MP4Muxer(inputs: inputs)
        let summary = try muxer.prepare()
        let reader = try muxer.reader()
        var bytes = Data()
        while true { let piece = try reader.read(1 << 20); if piece.isEmpty { break }; bytes.append(piece) }
        XCTAssertEqual(Int64(bytes.count), summary.length)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try bytes.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (url, summary)
    }

    /// Streams whose header says avc3 are saved as Apple's players want them, also with the sets in the pictures only.
    func testHeadersApplesPlayersRefuseAreRewritten() async throws {
        var (data, marks) = try spool("fmp4")
        let plain = try MP4Muxer(inputs: [.init(kinds: [.video]) { [data, marks] in FragmentSampleSource(DataByteSource(data), discontinuities: marks) }]).prepare()
        let place = try XCTUnwrap(data.range(of: Data("avc1".utf8), in: (data.range(of: Data("stsd".utf8))!.upperBound)..<data.endIndex))
        data.replaceSubrange(place, with: Data("avc3".utf8))
        let (url, summary) = try mux([.init(kinds: [.video]) { [data, marks] in FragmentSampleSource(DataByteSource(data), discontinuities: marks) }])
        XCTAssertEqual(summary.length, plain.length)
        let saved = try Data(contentsOf: url); XCTAssertNil(saved.range(of: Data("avc3".utf8)))
        let decoded = try await decode(url); XCTAssertGreaterThan(decoded.frames, 20)
        // No sets in the header.
        let size = data[(place.lowerBound - 4)..<place.lowerBound].reduce(0) { $0 << 8 | Int($1) }
        let entry = Data(data[(place.lowerBound - 4)..<(place.lowerBound - 4 + size)])
        let config = try XCTUnwrap(try MP4ByteReader.children(Data(entry.dropFirst(86))).first { $0.type == "avcC" }).payload.map { $0 }
        let length = Int(config[6]) << 8 | Int(config[7]), sps = Data(config[8..<(8 + length)]), next = 9 + length
        let pps = Data(config[(next + 2)..<(next + 2 + (Int(config[next]) << 8 | Int(config[next + 1])))])
        let empty = SampleEntries.visual("avc3", size: .init(width: 16, height: 16), children: [BoxWriter.box("avcC") { $0.bytes(Data([1, 100, 0, 31, 0xFF, 0xE0, 0])) }])
        var picture = Data(); for unit in [sps, pps, Data([0x65, 1, 2, 3])] { picture.append(contentsOf: [0, 0, UInt8(unit.count >> 8), UInt8(unit.count & 255)]); picture.append(unit) }
        let fitted = AppleEntries.fitted(empty, first: picture)
        XCTAssertNotNil(fitted.range(of: Data("avc1".utf8))); XCTAssertNotNil(fitted.range(of: sps)); XCTAssertNotNil(fitted.range(of: pps))
        XCTAssertEqual(AppleEntries.fitted(empty, first: Data([0, 0, 0, 1, 0x65])), empty, "nothing to take them from")
    }

    /// Decodes every sample with AVFoundation; returns video frames, audio samples, duration and track starts.
    private func decode(_ url: URL) async throws -> (frames: Int, audio: Int, duration: Double, starts: [Double]) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        var outputs: [(AVAssetReaderTrackOutput, Bool)] = []
        if let track = video.first {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(output); outputs.append((output, true))
        }
        if let track = audio.first {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            reader.add(output); outputs.append((output, false))
        }
        XCTAssertTrue(reader.startReading())
        var frames = 0, samples = 0
        for (output, isVideo) in outputs {
            while let buffer = output.copyNextSampleBuffer() { if isVideo { frames += 1 } else { samples += CMSampleBufferGetNumSamples(buffer) } }
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "")
        var starts: [Double] = []
        for track in video + audio { starts.append(try await track.load(.timeRange).start.seconds) }
        return (frames, samples, duration, starts)
    }

    func testTransportStreamsOfEveryCodecBecomeOneSeekableMP4() async throws {
        for (folder, seconds, codec) in [("h264ts", 6.0, "avc1"), ("hevcts", 4.0, "hvc1"), ("ac3ts", 4.0, "avc1"), ("mp2ts", 4.0, "avc1")] {
            let (data, marks) = try spool(folder)
            let (url, summary) = try mux([MP4Muxer.Input { TSSampleSource(DataByteSource(data), discontinuities: marks) }])
            XCTAssertEqual(summary.videoCodec, codec, folder)
            let result = try await decode(url)
            XCTAssertEqual(result.frames, Int(seconds * 30), folder)
            XCTAssertEqual(result.duration, seconds, accuracy: 0.15, folder)
            // These fixtures contain a 48 kHz tone for their full duration. Measure in seconds
            // before applying the tolerance so rounding cannot hide two seconds of missing audio.
            XCTAssertEqual(Double(result.audio) / 48_000, seconds, accuracy: 0.2, folder)
            for start in result.starts { XCTAssertEqual(start, 0, accuracy: 0.05, folder) }
        }
    }

    /// Live packagers stamp fragments with wall-clock time, and some initialization segments start
    /// the track with an empty edit of the same size (here both: 1.7 × 10^9 s at a 10 MHz video
    /// timescale). The joined file still starts at zero, keeps every frame and lasts 4 s.
    func testWallClockFragmentTimesStartAtZero() async throws {
        let (fmp4, _) = try spool("fmp4clock")
        let (url, _) = try mux([MP4Muxer.Input { FragmentSampleSource(DataByteSource(fmp4)) }])
        let joined = try await decode(url)
        XCTAssertEqual(joined.frames, 120)
        XCTAssertEqual(joined.duration, 4, accuracy: 0.1)
        XCTAssertTrue(joined.starts.allSatisfy { abs($0) < 0.1 }, "\(joined.starts)")
    }

    func testFragmentedHLSAndSeparateDASHTracks() async throws {
        let (fmp4, _) = try spool("fmp4")
        let (url, _) = try mux([MP4Muxer.Input { FragmentSampleSource(DataByteSource(fmp4)) }])
        let joined = try await decode(url)
        XCTAssertEqual(joined.frames, 120)
        let dash = Self.fixtures.appendingPathComponent("dash")
        let presentation = try DASHPresentation(data: Data(contentsOf: dash.appendingPathComponent("manifest.mpd")), base: URL(string: "https://example.test/dash/manifest.mpd")!)
        var tracks: [Data] = []
        for representation in presentation.representations {
            let plan = try XCTUnwrap(presentation.plan(representation.id))
            var data = try Data(contentsOf: dash.appendingPathComponent(try XCTUnwrap(plan.initialization).url.lastPathComponent))
            for piece in plan.media { data.append(try Data(contentsOf: dash.appendingPathComponent(piece.url.lastPathComponent))) }
            tracks.append(data)
        }
        let (combined, summary) = try mux([MP4Muxer.Input(kinds: [.video]) { FragmentSampleSource(DataByteSource(tracks[0])) },
                                           MP4Muxer.Input(kinds: [.audio], language: "ar") { FragmentSampleSource(DataByteSource(tracks[1])) }])
        XCTAssertEqual(summary.audioCodecs, ["mp4a"])
        let result = try await decode(combined)
        XCTAssertEqual(result.frames, 120)
        XCTAssertEqual(result.duration, 4, accuracy: 0.1)
        let language = try await AVURLAsset(url: combined).loadTracks(withMediaType: .audio).first?.load(.languageCode)
        XCTAssertEqual(language, "ara")
    }

    func testDiscontinuitiesContinueTheTimelineAndAESDecrypts() async throws {
        let (first, _) = try spool("a"), (second, _) = try spool("b")
        let (url, summary) = try mux([MP4Muxer.Input { TSSampleSource(DataByteSource(first + second), discontinuities: [Int64(first.count)]) }])
        let result = try await decode(url)
        XCTAssertEqual(result.frames, 60 + 50)
        XCTAssertEqual(result.duration, 4, accuracy: 0.15)
        XCTAssertEqual(summary.regionShifts.count, 2)
        XCTAssertEqual(summary.regionShifts[1] ?? 0, -(50 + 1.4) + 2, accuracy: 0.6)
        let (clear, _) = try spool("aes", decrypt: true)
        let (decrypted, _) = try mux([MP4Muxer.Input { TSSampleSource(DataByteSource(clear)) }])
        let played = try await decode(decrypted)
        XCTAssertEqual(played.frames, 120)
    }

    func testSeparateAudioRenditionAndPackedAudio() async throws {
        let (video, _) = try spool("master/v1"), (audio, _) = try spool("master/audio")
        let (url, _) = try mux([MP4Muxer.Input(kinds: [.video]) { TSSampleSource(DataByteSource(video)) },
                                MP4Muxer.Input(kinds: [.audio], language: "en") { TSSampleSource(DataByteSource(audio)) }])
        let result = try await decode(url)
        XCTAssertEqual(result.frames, 120)
        XCTAssertGreaterThan(result.audio, 3 * 48_000)
        // Packed audio: ADTS frames behind ID3 timestamps, as HLS audio-only segments are sent.
        let adts = try Data(contentsOf: Self.fixtures.appendingPathComponent("packed.adts"))
        var packed = Data(), cursor = adts.startIndex, frame = 0
        while cursor + 7 <= adts.endIndex {
            let length = Int(adts[cursor + 3] & 3) << 11 | Int(adts[cursor + 4]) << 3 | Int(adts[cursor + 5] >> 5)
            if frame % 94 == 0 {
                var owner = Data("com.apple.streaming.transportStreamTimestamp".utf8); owner.append(0)
                let pts = UInt64(900_000 + frame * 1024 * 90_000 / 48_000)
                for shift in stride(from: 56, through: 0, by: -8) { owner.append(UInt8((pts >> UInt64(shift)) & 0xFF)) }
                var tag = Data("PRIV".utf8)
                tag.append(contentsOf: [0, 0, UInt8(owner.count >> 8), UInt8(owner.count & 0xFF), 0, 0]); tag.append(owner)
                packed.append(contentsOf: [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, UInt8(tag.count >> 7 & 0x7F), UInt8(tag.count & 0x7F)]); packed.append(tag)
            }
            packed.append(adts[cursor..<(cursor + length)]); cursor += length; frame += 1
        }
        let (audioOnly, _) = try mux([MP4Muxer.Input { PackedAudioSource(DataByteSource(packed)) }])
        let sound = try await decode(audioOnly)
        XCTAssertEqual(sound.frames, 0)
        XCTAssertEqual(sound.duration, 4, accuracy: 0.1)
    }

    /// A source that gives other bytes on the second pass must fail, never write a broken file.
    func testChangedSourceIsAnError() throws {
        let (data, _) = try spool("h264ts")
        var pass = 0
        let muxer = MP4Muxer(inputs: [MP4Muxer.Input {
            pass += 1
            return TSSampleSource(DataByteSource(pass == 1 ? data : data.prefix(data.count / 2)))
        }])
        _ = try muxer.prepare()
        let reader = try muxer.reader()
        XCTAssertThrowsError(try { while !(try reader.read(1 << 20)).isEmpty {} }())
    }

    /// Damaged input: random bytes and cut streams never crash the demuxers.
    func testDemuxersSurviveDamage() throws {
        let (ts, _) = try spool("h264ts"), (fmp4, _) = try spool("fmp4")
        var seed: UInt64 = 0xDA_2026
        for round in 0..<60 {
            var damaged = round % 2 == 0 ? ts : fmp4
            for _ in 0..<(round % 7 + 1) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let position = Int(seed >> 33) % damaged.count
                damaged[damaged.startIndex + position] ^= UInt8(truncatingIfNeeded: seed >> 7)
            }
            if round % 3 == 0 { damaged = damaged.prefix(Int(seed % UInt64(damaged.count))) }
            let source: MediaSampleSource = round % 2 == 0 ? TSSampleSource(DataByteSource(damaged)) : FragmentSampleSource(DataByteSource(damaged))
            var count = 0
            while let sample = try? source.next() {
                count += 1
                guard count <= 100_000 else { return XCTFail("Damaged fixture \(round) did not finish") }
                XCTAssertFalse(sample.data.isEmpty)
            }
        }
    }
}
