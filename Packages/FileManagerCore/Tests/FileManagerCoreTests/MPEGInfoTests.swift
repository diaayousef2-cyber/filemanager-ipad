import Foundation
import XCTest
@testable import FileManagerCore

final class MPEGInfoTests: XCTestCase {
    func testAdaptiveProbeAndDisjointFallback() throws {
        let start = Data([0,0,1,0xb3,0x2d,1,0xe0,0x35, 0,0,1,0xb5,16,0,0,0, 0,0,1,0xb8,0,8,0,0])
        let finish = Data([0,0,1,0xb8,0,9,0,0, 0,0,1,0,0,15,255,248])
        for size in [131072, 131073, 800000, 1048576, 1048577, 3000000] {
            for far in [false, true] {
                var file = Data(repeating: 255, count: size)
                file.replaceSubrange(0..<start.count, with: start)
                let end = size - (far ? 70000 : 0)
                file.replaceSubrange((end-finish.count)..<end, with: finish)
                var ranges: [Range<Int>] = []
                let info = try MPEGInfo.probe(size: UInt64(size), timing: true) { offset, length in
                    let range = Int(offset)..<(Int(offset) + length)
                    XCTAssertFalse(ranges.contains { $0.overlaps(range) })
                    ranges.append(range)
                    return file.subdata(in: range)
                }
                XCTAssertEqual(info.width, 720); XCTAssertEqual(info.height, 480)
                XCTAssertEqual(info.seconds, 8 + 1.0 / 30)
                XCTAssertEqual(ranges.reduce(0) { $0 + $1.count }, far ? min(size, 1048576) : 131072)
            }
        }
        XCTAssertThrowsError(try MPEGInfo.probe(size: 1000000, timing: true) { _, _ in Data() })
    }

    func testMetadataRoundTripAndDamage() throws {
        let info = MPEGInfo(head: Data([0,0,1,0xb3,0x2d,1,0xe0,0x35, 0,0,1,0xb8,0,8,0,0, 0,0,1,0,0,15,255,248]), tail: Data())
        let cached = try XCTUnwrap(MPEGInfo(cached: XCTUnwrap(info.cacheData)))
        XCTAssertEqual(cached.seconds, info.seconds); XCTAssertEqual(cached.aspect, info.aspect)
        XCTAssertEqual(cached.width, 720); XCTAssertEqual(cached.height, 480)
        for text in ["", "[]", "[-1,1,1,1]", "[10,1,0,0]", "[12,1,1.5,2]", "[1,1,4096,4]"] {
            XCTAssertNil(MPEGInfo(cached: Data(text.utf8)))
        }
        XCTAssertNil(MPEGInfo(head: Data(), tail: Data()).cacheData)
    }

    func testAnamorphicSequenceAndPictureCount() {
        let header: [UInt8] = [0,0,1,0xb3,0x2d,0x01,0xe0,0x35, 0,0,1,0xb5,0x10,0,0,0]
        let group: [UInt8] = [0,0,1,0xb8,0,8,0,0]
        let picture: [UInt8] = [0,0,1,0,0,15,255,248]
        let padding: [UInt8] = [0,0,1,0,0,1,0xba,0x21]
        let data = Data(header + group + picture + padding + picture)
        let info = MPEGInfo(head: data, tail: Data())
        XCTAssertEqual(info.aspect, 16.0 / 9)
        XCTAssertEqual(info.seconds, 2.0 / 30)
        for n in 0..<header.count { XCTAssertNil(MPEGInfo(head: data.prefix(n), tail: Data()).seconds) }
    }

    func testVideoTimestampsAcrossWrapAndStreamIDs() {
        func packet(_ id: UInt8, _ pts: Int) -> Data {
            var bytes: [UInt8] = [0,0,1,id,0,8,128,128,5]
            bytes.append(UInt8(33 | ((pts >> 29) & 14)))
            bytes.append(UInt8(truncatingIfNeeded: pts >> 22))
            bytes.append(UInt8(truncatingIfNeeded: (pts >> 14) | 1))
            bytes.append(UInt8(truncatingIfNeeded: pts >> 7))
            bytes.append(UInt8(truncatingIfNeeded: (pts << 1) | 1))
            return Data(bytes)
        }
        let start = packet(224, (1 << 33) - 90000)
        XCTAssertEqual(MPEGInfo(head: start, tail: packet(224, 180000)).seconds, 3)
        XCTAssertNil(MPEGInfo(head: start, tail: packet(225, 180000)).seconds)
        for n in 0..<start.count { XCTAssertNil(MPEGInfo(head: start.prefix(n), tail: packet(224, 0)).seconds) }
    }
}
