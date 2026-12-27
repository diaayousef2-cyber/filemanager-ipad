import Foundation
import XCTest
@testable import FileManagerCore

/// Clear, generated ISO-BMFF boxes. No network, decoder, sample media, or disk spool required.
final class FragmentStreamingTests: XCTestCase {
    private func track(_ id: UInt32, _ type: String, scale: UInt32, empty: UInt32 = 0, media: Int32 = 0) -> Data {
        let header = BoxWriter.full("tkhd") { $0.zeros(8); $0.u32(id); $0.zeros(60); $0.u32(16 << 16); $0.u32(16 << 16) }
        let edits = BoxWriter.box("edts", BoxWriter.full("elst") { writer in
            writer.u32(empty == 0 ? 1 : 2)
            if empty != 0 { writer.u32(empty); writer.i32(-1); writer.u32(1 << 16) }
            writer.u32(0); writer.i32(media); writer.u32(1 << 16)
        })
        let mdhd = BoxWriter.full("mdhd") { $0.zeros(8); $0.u32(scale); $0.u32(0); $0.u16(0) }
        let hdlr = BoxWriter.full("hdlr") { $0.u32(0); $0.fourCC(type) }
        let entry = BoxWriter.box(type == "vide" ? "avc1" : "mp4a", Data())
        let stsd = BoxWriter.full("stsd") { $0.u32(1); $0.bytes(entry) }
        return BoxWriter.box("trak", header + edits + BoxWriter.box("mdia", mdhd + hdlr + BoxWriter.box("minf", BoxWriter.box("stbl", stsd))))
    }

    private func movie(_ tracks: [Data]) -> Data {
        BoxWriter.box("moov", BoxWriter.full("mvhd") { $0.zeros(8); $0.u32(1000) } + tracks.reduce(Data(), +))
    }

    private func run(_ track: UInt32, decode: UInt64? = 0, duration: UInt32 = 1, size: UInt32, count: UInt32,
                     offset: Int32? = nil, composition: Int32? = nil) -> Data {
        let header = BoxWriter.full("tfhd", flags: 0x020018) { $0.u32(track); $0.u32(duration); $0.u32(size) }
        let time = decode.map { tick in BoxWriter.full("tfdt", version: 1) { $0.u64(tick) } } ?? Data()
        let samples = BoxWriter.full("trun", version: 1, flags: (offset != nil ? 1 : 0) | (composition != nil ? 0x800 : 0)) { writer in
            writer.u32(count)
            if let offset { writer.i32(offset) }
            if let composition { for _ in 0..<count { writer.i32(composition) } }
        }
        return BoxWriter.box("traf", header + time + samples)
    }

    private final class VirtualBody: MediaByteSource {
        let head: Data, bodyCount: Int64
        private(set) var consumed: Int64 = 0, largestRequest = 0
        init(_ head: Data, count: Int64) { self.head = head; bodyCount = count }
        func read(_ count: Int) throws -> Data {
            largestRequest = max(largestRequest, count)
            guard count <= 1_048_576 else { throw FMError.tooLarge }
            let n = Int(min(Int64(count), Int64(head.count) + bodyCount - consumed))
            var part = Data()
            if consumed < head.count {
                let from = Int(consumed), amount = min(n, head.count - from)
                part = head.subdata(in: from..<(from + amount))
            }
            if part.count < n { part.append(Data(repeating: 0x39, count: n - part.count)) }
            consumed += Int64(n)
            return part
        }
    }

    func testPackedAudioAdvertisedButIncompleteFrameCannotPublishValidPrefix() throws {
        // Generated ADTS header: 16-byte frame (7 header + 9 payload); no decoder needed.
        let payload = Data(repeating: 0xE5, count: 9)
        let frame = Data([0xFF, 0xF1, 0x4C, 0x80, 0x02, 0x1F, 0xFC]) + payload
        let complete = PackedAudioSource(DataByteSource(frame))
        XCTAssertEqual(try complete.next()?.data, payload)
        XCTAssertNil(try complete.next())

        let truncated = frame + Data(frame.prefix(10))
        let muxer = MP4Muxer(inputs: [MP4Muxer.Input(kinds: [.audio]) { PackedAudioSource(DataByteSource(truncated)) }])
        XCTAssertThrowsError(try muxer.prepare())
        XCTAssertNil(muxer.summary)
        XCTAssertThrowsError(try muxer.reader())
    }

    func testFirstSamplesDoNotRequireReadingGigabyteMdat() throws {
        let size: UInt32 = 1_048_576
        let moov = movie([track(1, "vide", scale: 30)])
        let moof = BoxWriter.box("moof", run(1, size: size, count: 4096))
        for toEOF in [false, true] {
            var header = BoxWriter()
            if toEOF { header.u32(0); header.fourCC("mdat") }
            else { header.u32(1); header.fourCC("mdat"); header.u64(4_294_967_296 + 16) }
            let bytes = VirtualBody(moov + moof + header.data, count: 4_294_967_296)
            let source = FragmentSampleSource(bytes)
            for index in 0..<3 {
                let frame = try XCTUnwrap(source.next())
                XCTAssertEqual(frame.dts, Int64(index)); XCTAssertEqual(frame.duration, 1)
                XCTAssertEqual(frame.data, Data(repeating: 0x39, count: Int(size)))
            }
            XCTAssertLessThanOrEqual(bytes.consumed, 4 * 1_048_576)
            XCTAssertLessThanOrEqual(bytes.largestRequest, 1_048_576)
        }
    }

    func testNewTimescalePreservesEmptyEditMediaTimeRoundingAndComposition() throws {
        let first = movie([track(1, "vide", scale: 1000)]) + BoxWriter.box("moof", run(1, size: 1, count: 1)) + BoxWriter.box("mdat", Data([0xA1]))
        let later = movie([track(7, "vide", scale: 48_000, empty: 125, media: 12_000)])
            + BoxWriter.box("moof", run(7, decode: 480_015, duration: 1601, size: 1, count: 4, composition: -2400))
            + BoxWriter.box("mdat", Data([1, 2, 3, 4]))
        let source = FragmentSampleSource(DataByteSource(first + later), discontinuities: [Int64(first.count)])
        let lead = try XCTUnwrap(source.next())
        XCTAssertEqual(lead.data, Data([0xA1])); XCTAssertEqual(lead.dts, 0)
        // (decode + n*1601 - mediaTime + 125 ms) / 48, rounded at each endpoint.
        let expected: [Int64] = [9875, 9909, 9942, 9975, 10009]
        for i in 0..<4 {
            let f = try XCTUnwrap(source.next())
            XCTAssertEqual(f.data, Data([UInt8(i + 1)])); XCTAssertEqual(f.region, 1); XCTAssertEqual(f.dts, expected[i])
            XCTAssertEqual(f.duration, UInt32(expected[i + 1] - expected[i])); XCTAssertEqual(f.cts, -50)
        }
        XCTAssertNil(try source.next())
    }

    func testLargeClockAndImplicitDecodeAcrossTimebases() throws {
        let first = movie([track(1, "vide", scale: 1000)])
            + BoxWriter.box("moof", run(1, decode: 1000, duration: 40, size: 1, count: 1)) + BoxWriter.box("mdat", Data([1]))
        let second = movie([track(1, "vide", scale: 2000, media: 200)])
            + BoxWriter.box("moof", run(1, decode: nil, duration: 80, size: 1, count: 1)) + BoxWriter.box("mdat", Data([2]))
        let third = BoxWriter.box("moof", run(1, decode: 9_007_199_254_741_193, duration: 80, size: 1, count: 1))
            + BoxWriter.box("mdat", Data([3]))
        let source = FragmentSampleSource(DataByteSource(first + second + third))
        XCTAssertEqual(try source.next()?.dts, 1000)
        XCTAssertEqual(try source.next()?.dts, 1040)
        XCTAssertEqual(try source.next()?.dts, 4_503_599_627_370_497)
        XCTAssertNil(try source.next())
    }

    func testImplicitOffsetsIncludeUnselectedTrackAndExplicitTracksCanBeOutOfTableOrder() throws {
        let meta = movie([track(1, "vide", scale: 1000), track(2, "soun", scale: 1000)])
        let separate = BoxWriter.box("moof", run(2, size: 2, count: 1) + run(1, size: 3, count: 1))
        let onlyVideo = FragmentSampleSource(DataByteSource(meta + separate + BoxWriter.box("mdat", Data([1, 2, 7, 8, 9]))), kinds: [.video])
        XCTAssertEqual(try onlyVideo.next()?.data, Data([7, 8, 9])); XCTAssertNil(try onlyVideo.next())
        func declared(at origin: Int32) -> Data {
            BoxWriter.box("moof", run(2, size: 2, count: 1, offset: origin + 3) + run(1, size: 3, count: 1, offset: origin))
        }
        let explicit = declared(at: Int32(declared(at: 0).count + 8))
        let both = FragmentSampleSource(DataByteSource(meta + explicit + BoxWriter.box("mdat", Data([7, 8, 9, 1, 2]))))
        XCTAssertEqual(try both.next()?.data, Data([7, 8, 9])); XCTAssertEqual(try both.next()?.data, Data([1, 2])); XCTAssertNil(try both.next())
    }

    func testMultipleMediaBoxesAndInterruptedLastSample() throws {
        let initBox = movie([track(1, "vide", scale: 30)])
        func fragment(at offset: Int32) -> Data {
            BoxWriter.box("moof", run(1, decode: 0, size: 2, count: 1, offset: offset)
                + run(1, decode: 1, size: 3, count: 1, offset: offset + 10))
        }
        let moof = fragment(at: Int32(fragment(at: 0).count + 8))
        let stream = initBox + moof + BoxWriter.box("mdat", Data([1, 2])) + BoxWriter.box("mdat", Data([3, 4, 5]))
        let source = FragmentSampleSource(DataByteSource(stream))
        XCTAssertEqual(try source.next()?.data, Data([1, 2]))
        XCTAssertEqual(try source.next()?.data, Data([3, 4, 5])); XCTAssertNil(try source.next())
        let interrupted = FragmentSampleSource(DataByteSource(stream.dropLast()))
        XCTAssertEqual(try interrupted.next()?.data, Data([1, 2]))
        XCTAssertThrowsError(try interrupted.next())
        XCTAssertThrowsError(try FragmentSampleSource(DataByteSource(initBox + moof)).next())
    }
}
