import Foundation
import XCTest
@testable import FileManagerCore

/// The two remux passes may see a changing source. Equal byte sizes do not
/// establish that the first pass's timing, codec configuration or end still apply.
final class MediaPlanWitnessTests: XCTestCase {
    private final class Source: MediaSampleSource {
        let tracks: [MediaTrack]
        var samples: ArraySlice<MediaSample>
        init(_ track: MediaTrack, _ samples: [MediaSample]) { tracks = [track]; self.samples = samples[...] }
        func next() throws -> MediaSample? { samples.popFirst() }
    }
    private let format = MediaTrack(kind: .video, timescale: 30, width: 16, height: 16,
                                    descriptions: [Data([0,0,0,8,97,118,99,49]), Data([0,0,0,8,97,118,99,51])])
    private let sample = MediaSample(track: 0, dts: 0, cts: 1, duration: 3, sync: true, description: 0, region: 0, data: Data([1,2,3,4]))
    private func muxer(_ changed: [MediaSample], format secondFormat: MediaTrack? = nil) -> MP4Muxer {
        var opens = 0
        return MP4Muxer(inputs: [.init { [format, sample] in
            defer { opens += 1 }
            return Source(opens == 0 ? format : secondFormat ?? format, opens == 0 ? [sample] : changed)
        }])
    }

    func testChangedPresentationIsRejectedBeforeThePromisedFileLength() throws {
        let edits: [(inout MediaSample) -> Void] = [
            { $0.dts += 1 }, { $0.cts -= 1 }, { $0.duration += 1 }, { $0.sync.toggle() },
            { $0.description = 1 }, { $0.region = 1 }
        ]
        func rejected(_ m: MP4Muxer, file: StaticString = #filePath, line: UInt = #line) throws {
            let length = Int(try m.prepare().length), input = try m.reader()
            // A downstream writer may stop without issuing another read at EOF.
            XCTAssertThrowsError(try input.read(length), file: file, line: line)
            XCTAssertThrowsError(try input.read(1), "a failed reader cannot resume", file: file, line: line)
        }
        for edit in edits { var s = sample; edit(&s); try rejected(muxer([s])) }
        try rejected(muxer([])); try rejected(muxer([sample, sample]))
        var changed = format; changed.timescale = 60; try rejected(muxer([sample], format: changed))
        changed = format; changed.descriptions.reverse(); try rejected(muxer([sample], format: changed))
        let m = muxer([sample]), length = Int(try m.prepare().length), input = try m.reader()
        XCTAssertEqual(try input.read(-1), Data())
        let data = try input.read(length); XCTAssertEqual(data.count, length); XCTAssertEqual(data.suffix(4), sample.data)
        XCTAssertEqual(try input.read(1), Data())
    }

    func testIndependentSourceFormatsAndDiscontinuityRegionsAreNotComparedToEachOther() throws {
        let audio = MediaTrack(kind: .audio, timescale: 48_000, language: "eng", descriptions: [Data([0,0,0,8,109,112,52,97])])
        var next = sample; next.dts = 407; next.region = 1; next.description = 1
        var sound = sample; sound.dts = 48_000; sound.duration = 1_024; sound.data = Data([0x11, 0x77])
        let m = MP4Muxer(inputs: [.init { [format, sample] in Source(format, [sample, next]) },
                                    .init(kinds: [.audio], language: "ar") { Source(audio, [sound]) }])
        let plan = try m.prepare(), input = try m.reader()
        XCTAssertEqual(plan.videoCodec, "avc1"); XCTAssertEqual(plan.audioCodecs, ["mp4a"])
        XCTAssertNotNil(plan.regionShifts[1])
        var output = Data(); while true { let part = try input.read(19); if part.isEmpty { break }; output.append(part) }
        XCTAssertEqual(Int64(output.count), plan.length)
    }

    func testFailedReprepareInvalidatesTheOldPlanButNotAnAlreadyCreatedReader() throws {
        var available = true
        let m = MP4Muxer(inputs: [.init { [format, sample] in
            guard available else { throw FMError.invalidData }; return Source(format, [sample])
        }])
        let first = try m.prepare(), old = try m.reader()
        available = false
        XCTAssertThrowsError(try m.prepare()); XCTAssertNil(m.summary)
        available = true
        XCTAssertThrowsError(try m.reader(), "no stale header combined with partial new records")
        XCTAssertEqual(try old.read(Int(first.length)).suffix(4), sample.data)
        XCTAssertEqual(try m.prepare().length, first.length)
    }

    func testHeaderIntegerFieldsAreValidatedAtTheirDeclaredWidth() throws {
        for value in UInt32(0)...8 { XCTAssertEqual(try CodecSyntax.bitDepth(minusEight: value), value + 8) }
        for value in [UInt32(9), .max] { XCTAssertThrowsError(try CodecSyntax.bitDepth(minusEight: value)) }
        for previous in [Int32(0), 8, 255] {
            for delta in [Int32.min, -257, -128, -1, 0, 1, 127, 256, .max] {
                let sum = Int64(previous) + Int64(delta)
                XCTAssertEqual(CodecSyntax.scalingValue(previous: previous, delta: delta), Int32((sum % 256 + 256) % 256))
            }
        }
        for bad in [-1, Int(UInt16.max) + 1] {
            var a = sample; a.description = bad
            var b = sample; b.region = bad
            for invalid in [a, b] {
                let m = MP4Muxer(inputs: [.init { [format] in Source(format, [invalid]) }])
                XCTAssertThrowsError(try m.prepare()); XCTAssertNil(m.summary)
            }
        }
    }
}
