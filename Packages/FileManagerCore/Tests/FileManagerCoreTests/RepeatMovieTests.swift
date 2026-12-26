import XCTest
@testable import FileManagerCore

final class RepeatMovieTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/WorkspaceMedia")
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.fixtures.appendingPathComponent("clip-loop-" + name + ".mp4"))
    }
    func testVirtualReadsMatchRepeatedPayloadAcrossBoundaries() throws {
        let movie = try RepeatMovie.build(fixture("2s"), expectedDuration: 2, maximumRepeats: 5)
        XCTAssertEqual(movie.duration, 2, accuracy: 0.000001)
        XCTAssertEqual(movie.repeats, 5)
        var expected = movie.header
        for _ in 0..<5 { expected.append(movie.payload) }
        XCTAssertEqual(UInt64(expected.count), movie.length)
        var random: UInt64 = 0xd1a20261221
        for _ in 0..<5000 {
            random = random &* 6364136223846793005 &+ 1
            let offset = Int(random % (movie.length + 1))
            let amount = min(512, expected.count - offset)
            var bytes = Data(count: amount + 1)
            let read = bytes.withUnsafeMutableBytes { movie.read(offset: UInt64(offset), into: $0.bindMemory(to: UInt8.self).baseAddress!, count: amount + 1) }
            XCTAssertEqual(read, min(amount + 1, expected.count - offset))
            XCTAssertEqual(bytes.prefix(read), expected[offset..<(offset + read)])
        }
    }
    func testMutedHEVCVariableFrameTimingUsesVideoPeriod() throws {
        let source = try fixture("hevc-vfr")
        let movie = try RepeatMovie.build(source, expectedDuration: 2, maximumRepeats: 20, omitAudio: true)
        XCTAssertEqual(movie.duration, 1.986953, accuracy: 0.0000001)
        XCTAssertTrue(movie.omitsAudio)
        XCTAssertEqual(movie.repeats, 20)
        let videoClock = try RepeatMovie.build(source, expectedDuration: 1.986953, maximumRepeats: 2, omitAudio: true)
        XCTAssertEqual(videoClock.duration, movie.duration)
    }
    func testTimecodeDoesNotForceSeeksAndPCMStaysBounded() throws {
        let data = try fixture("hevc-17")
        let silent = try RepeatMovie.build(data, expectedDuration: 1.7, maximumRepeats: 8, omitAudio: true)
        XCTAssertTrue(silent.omitsAudio)
        let bytes = Data(repeating: 0x55, count: 81_600 * 2)
        let pcm = try XCTUnwrap(RepeatMovie.PCM(bytes: bytes, rate: 48_000, channels: 1))
        let both = try RepeatMovie.build(data, expectedDuration: 1.7, maximumRepeats: 8, replacingAudio: pcm)
        XCTAssertFalse(both.omitsAudio)
        XCTAssertEqual(both.payload.count, silent.payload.count + bytes.count)
        XCTAssertEqual(both.payload.suffix(bytes.count), bytes)
        XCTAssertEqual(both.duration, 1.7)
        XCTAssertThrowsError(try RepeatMovie.build(data, expectedDuration: 1.7, omitAudio: true, replacingAudio: pcm))
        XCTAssertThrowsError(try RepeatMovie.build(fixture("2s"), expectedDuration: 2, replacingAudio: pcm))
        let short = try XCTUnwrap(RepeatMovie.PCM(bytes: Data(count: 2), rate: 48_000, channels: 1))
        XCTAssertThrowsError(try RepeatMovie.build(data, expectedDuration: 1.7, replacingAudio: short))
        XCTAssertNil(RepeatMovie.PCM(bytes: bytes, rate: 0, channels: 1))
        XCTAssertNil(RepeatMovie.PCM(bytes: bytes, rate: 48_000, channels: 7))
        XCTAssertNil(RepeatMovie.PCM(bytes: Data(count: 7), rate: 48_000, channels: 1))
    }

    private enum InvalidFixture: Error { case invalid }

    /// Independent 32-bit box walk. Only the moov tree is traversed; the final, potentially
    /// multi-gigabyte virtual mdat is deliberately never materialized.
    private func field(_ data: Data, _ start: Int, _ width: Int = 4) throws -> UInt64 {
        guard start >= 0, width >= 1, start <= data.count - width else { throw InvalidFixture.invalid }
        return data[start..<(start + width)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
    private func box(_ path: [String], in data: Data) throws -> Range<Int> {
        var range = 0..<data.count
        for key in path {
            var at = range.lowerBound, found: Range<Int>?
            while at <= range.upperBound - 8 {
                let n = Int(try field(data, at)), name = String(decoding: data[(at + 4)..<(at + 8)], as: UTF8.self)
                guard n >= 8, n <= range.upperBound - at else { throw InvalidFixture.invalid }
                if name == key { found = (at + 8)..<(at + n); break }
                at += n
            }
            guard let found else { throw InvalidFixture.invalid }; range = found
        }
        return range
    }
    func testFractionalPCMSampleClockDoesNotDriftOrCopyTheAudioPerPass() throws {
        let source = try fixture("hevc-17"), rate = 44_101, passes = 79
        // Exactly 17/10 seconds, deliberately not an integral count of PCM samples.
        let frames = (17 * rate + 9) / 10, bytes = Data(repeating: 0x4d, count: frames * 2)
        let pcm = try XCTUnwrap(RepeatMovie.PCM(bytes: bytes, rate: rate, channels: 1))
        let movie = try RepeatMovie.build(source, expectedDuration: 1.7, maximumRepeats: passes, replacingAudio: pcm)
        let moov = try box(["moov"], in: movie.header)
        var a = moov.lowerBound, audio: Data?
        while a <= moov.upperBound - 8 {
            let n = Int(try field(movie.header, a))
            guard n >= 8, n <= moov.upperBound - a else { throw InvalidFixture.invalid }
            if movie.header[(a+4)..<(a+8)].elementsEqual("trak".utf8) {
                let track = movie.header.subdata(in: (a+8)..<(a+n))
                let handler = try box(["mdia", "hdlr"], in: track).lowerBound
                if track[(handler+8)..<(handler+12)].elementsEqual("soun".utf8) { audio = track; break }
            }
            a += n
        }
        let track = try XCTUnwrap(audio), path = ["mdia","minf","stbl"]
        let run = try box(path + ["stsc"], in: track).lowerBound, sizes = try box(path + ["stsz"], in: track).lowerBound
        let n = Int(try field(track, run + 4)); XCTAssertGreaterThan(n, 1)
        var r = 0, current = 0, observed = 0
        for i in 1...passes {
            if r < n, try field(track, run + 8 + r * 12) == UInt64(i) {
                current = Int(try field(track, run + 12 + r * 12)); r += 1
            }
            XCTAssertTrue((frames-1...frames).contains(current))
            observed += current
            XCTAssertLessThanOrEqual(abs(observed * 10 - 17 * rate * i), 5, "cumulative error exceeds half a sample")
        }
        XCTAssertEqual(r, n); XCTAssertEqual(try field(track, sizes + 8), UInt64(observed))
        XCTAssertEqual(movie.payload.suffix(bytes.count), bytes)
    }

    func testOneChunkRunAcrossAllRepeatsAnd32BitOffsets() throws {
        let source = try fixture("2s"), movie = try RepeatMovie.build(source, expectedDuration: 2)
        let tree = ["moov", "trak", "mdia", "minf", "stbl"], runs = try box(tree + ["stsc"], in: movie.header)
        let offsets = try box(tree + ["stco"], in: movie.header), times = try box(tree + ["stts"], in: movie.header)
        XCTAssertEqual(movie.repeats, 1800)
        XCTAssertEqual(try field(movie.header, runs.lowerBound + 4), 1)
        XCTAssertEqual(try field(movie.header, runs.lowerBound + 8), 1)
        XCTAssertEqual(try field(movie.header, runs.lowerBound + 12), 60)
        XCTAssertEqual(try field(movie.header, times.lowerBound + 4), 1)
        XCTAssertEqual(try field(movie.header, times.lowerBound + 8), UInt64(60 * movie.repeats))
        XCTAssertEqual(try field(movie.header, offsets.lowerBound + 4), UInt64(movie.repeats))
        for pass in 0..<movie.repeats {
            XCTAssertEqual(try field(movie.header, offsets.lowerBound + 8 + 4 * pass),
                           UInt64(movie.header.count) + UInt64(pass * movie.payload.count))
        }
    }
    /// A large pass repeated for an hour is longer than 32 bits can address, and is still stored once.
    func test64BitOffsetsCanSeekPastFourGiBWithoutDuplicatingPayload() throws {
        var source = try fixture("2s")
        let media = try box(["mdat"], in: source), sizes = try box(["moov", "trak", "mdia", "minf", "stbl", "stsz"], in: source)
        XCTAssertEqual(media.upperBound, source.count)
        let originalPrefix = Array(source[media.lowerBound..<(media.lowerBound + 80)])
        // The last picture grows; everything before it stays where it was.
        let last = sizes.lowerBound + 12 + 4 * (Int(try field(source, sizes.lowerBound + 8)) - 1), extra = 2_500_000
        func set(_ value: Int, at offset: Int) { withUnsafeBytes(of: UInt32(value).bigEndian) { source.replaceSubrange(offset..<(offset + 4), with: $0) } }
        let old = Int(try field(source, last))
        set(old + extra, at: last); set(media.count + extra + 8, at: media.lowerBound - 8)
        source.append(Data(count: extra))
        let movie = try RepeatMovie.build(source, expectedDuration: 2)
        XCTAssertGreaterThan(movie.payload.count, extra); XCTAssertLessThanOrEqual(movie.payload.count, media.count + extra)
        XCTAssertGreaterThan(movie.length, UInt64(UInt32.max))
        let offsets = try box(["moov", "trak", "mdia", "minf", "stbl", "co64"], in: movie.header)
        XCTAssertEqual(try field(movie.header, offsets.lowerBound + 4), UInt64(movie.repeats))
        let address = try field(movie.header, offsets.lowerBound + 8 + 8 * (movie.repeats - 1), 8)
        XCTAssertEqual(address, UInt64(movie.header.count + movie.payload.count * (movie.repeats - 1)))
        XCTAssertGreaterThan(address, UInt64(UInt32.max))
        var result = [UInt8](repeating: 0, count: originalPrefix.count)
        let read = result.withUnsafeMutableBufferPointer { movie.read(offset: address, into: $0.baseAddress!, count: $0.count) }
        XCTAssertEqual(read, originalPrefix.count)
        XCTAssertEqual(result, originalPrefix)
    }

    /// Sound rarely ends with the picture. A little longer or shorter, the picture sets the pass;
    /// much longer, the last picture stays until the sound is over.
    func testSoundOfAnotherLengthDoesNotForceSeeks() throws {
        let source = try fixture("hevc-17")
        func sound(_ seconds: Double) throws -> RepeatMovie.PCM { try XCTUnwrap(RepeatMovie.PCM(bytes: Data(repeating: 0x21, count: Int(seconds * 48_000) * 2), rate: 48_000, channels: 1)) }
        XCTAssertEqual(try RepeatMovie.build(source, expectedDuration: 1.76, maximumRepeats: 4, replacingAudio: sound(1.76)).duration, 1.7)
        XCTAssertEqual(try RepeatMovie.build(source, expectedDuration: 1.7, maximumRepeats: 4, replacingAudio: sound(1.62)).duration, 1.7)
        XCTAssertEqual(try RepeatMovie.build(source, expectedDuration: 2.6, maximumRepeats: 4, replacingAudio: sound(2.6)).duration, 2.6, accuracy: 0.001)
        XCTAssertThrowsError(try RepeatMovie.build(source, expectedDuration: 1.7, replacingAudio: sound(1.2)), "half the sound is missing, not padding")
        XCTAssertFalse(RepeatMovie.isMatroska(source))
        XCTAssertThrowsError(try RepeatMovie.make(Data([0x1A, 0x45, 0xDF, 0xA3, 0x80]), expectedDuration: 1))
    }

    /// Keep the exact same 51 compressed HEVC pictures, presented twice as
    /// fast, with the original AAC track and 1.7 s container unchanged.
    /// This makes a genuine audio-only tail, not an authored video hold.
    func testMutedPictureLoopDoesNotExtendToTheAudioOnlyTail() throws {
        var source = try fixture("hevc-17")
        let video = ["moov", "trak"], mdhd = try box(video + ["mdia", "mdhd"], in: source).lowerBound
        let tkhd = try box(video + ["tkhd"], in: source).lowerBound
        let elst = try box(video + ["edts", "elst"], in: source).lowerBound
        XCTAssertEqual(try field(source, mdhd, 1), 0)
        XCTAssertEqual(try field(source, tkhd, 1), 0)
        XCTAssertEqual(try field(source, elst, 1), 0)
        func put(_ value: UInt64, at offset: Int) {
            withUnsafeBytes(of: UInt32(value).bigEndian) { source.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        put(try field(source, mdhd + 12) * 2, at: mdhd + 12)
        put(try field(source, tkhd + 20) / 2, at: tkhd + 20)
        put(try field(source, elst + 8) / 2, at: elst + 8)
        let silent = try RepeatMovie.build(source, expectedDuration: 1.7, maximumRepeats: 8, omitAudio: true)
        XCTAssertTrue(silent.omitsAudio)
        XCTAssertEqual(silent.duration, 0.85, accuracy: 0.001)
        XCTAssertEqual(silent.sourceDuration, 1.7, accuracy: 0.001)
        let expectedPCM = try XCTUnwrap(RepeatMovie.PCM(bytes: Data(repeating: 0x42, count: 81_600 * 2), rate: 48_000, channels: 1))
        let audible = try RepeatMovie.build(source, expectedDuration: 1.7, maximumRepeats: 8, replacingAudio: expectedPCM)
        XCTAssertEqual(audible.duration, 1.7, accuracy: 0.001)
        XCTAssertFalse(audible.omitsAudio)
    }

    /// Every picture one step earlier than decoded: the first one is shown just before zero.
    func testAFirstPictureBeforeZeroIsRepeated() throws {
        var source = try fixture("2s")
        let video = ["moov", "trak"], delays = try box(video + ["mdia", "minf", "stbl", "ctts"], in: source), edits = try box(video + ["edts", "elst"], in: source)
        let first = Int64(try field(source, delays.lowerBound + 12))
        func put(_ value: Int64, _ at: Int) { withUnsafeBytes(of: Int32(value).bigEndian) { source.replaceSubrange(at..<(at + 4), with: $0) } }
        for run in 0..<Int(try field(source, delays.lowerBound + 4)) {
            let at = delays.lowerBound + 12 + run * 8
            put(Int64(try field(source, at)) - first - 1, at)
        }
        source[delays.lowerBound] = 1
        put(0, edits.lowerBound + 12)
        let movie = try RepeatMovie.build(source, expectedDuration: 2, maximumRepeats: 3, omitAudio: true)
        XCTAssertEqual(movie.repeats, 3)
        XCTAssertEqual(movie.duration, 2, accuracy: 0.01)
    }

    func testUnsupportedAndDamagedMoviesFailClosed() throws {
        let original = try fixture("2s")
        XCTAssertThrowsError(try RepeatMovie.build(original, expectedDuration: 1))
        XCTAssertThrowsError(try RepeatMovie.build(fixture("fallback"), expectedDuration: 2))
        let muted = try RepeatMovie.build(fixture("fallback"), expectedDuration: 2, maximumRepeats: 5, omitAudio: true)
        XCTAssertTrue(muted.omitsAudio)
        XCTAssertEqual(muted.duration, 2, accuracy: 0.001)
        for count in stride(from: 0, to: original.count, by: 13) {
            XCTAssertThrowsError(try RepeatMovie.build(Data(original.prefix(count)), expectedDuration: 2, maximumRepeats: 2))
        }
        var state: UInt64 = 0xa91201
        for _ in 0..<2000 {
            var mutated = original
            state = state &* 6364136223846793005 &+ 1
            mutated[Int(state % UInt64(mutated.count))] ^= UInt8(truncatingIfNeeded: state >> 32)
            // A change to compressed payload or unrelated metadata may be
            // legitimate; malformed box and sample tables must never trap.
            _ = try? RepeatMovie.build(mutated, expectedDuration: 2, maximumRepeats: 2)
        }
    }
}
