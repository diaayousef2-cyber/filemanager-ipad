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
