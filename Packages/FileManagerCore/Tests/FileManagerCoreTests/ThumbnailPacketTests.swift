import XCTest
@testable import FileManagerCore

final class ThumbnailPacketTests: XCTestCase {
    func testFrameOnlyAndTaggedPacketsRecoverDurationWithoutAnotherDiskFile() throws {
        for count in 1...LiveFramePlan.maximumFrames {
            let frames = (0..<count).map { Data([UInt8($0 & 255), 42]) }
            let previous = try XCTUnwrap(ThumbnailPacket(parts: frames, expectedFrames: count))
            XCTAssertEqual(previous.frames, frames); XCTAssertNil(previous.duration)
            let parts = ThumbnailPacket(frames: frames, duration: 12.25).parts
            let read = try XCTUnwrap(ThumbnailPacket(parts: parts, expectedFrames: count))
            XCTAssertEqual(read.frames, frames); XCTAssertEqual(read.duration, 12.25)
            var broken = parts; broken[broken.count - 1][0] = 0
            XCTAssertNil(ThumbnailPacket(parts: broken, expectedFrames: count))
        }
        for invalid in [Double.nan, .infinity, -1, 0] {
            XCTAssertEqual(ThumbnailPacket(frames: [Data([1])], duration: invalid).parts, [Data([1])])
        }
        XCTAssertNil(ThumbnailPacket(parts: [], expectedFrames: Int.max))
        XCTAssertNil(ThumbnailPacket(parts: [Data([1]), Data(repeating: 0, count: 12)], expectedFrames: 1))
    }
}
