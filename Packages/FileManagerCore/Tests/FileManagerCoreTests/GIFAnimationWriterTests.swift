import Foundation
import XCTest
@testable import FileManagerCore

final class GIFAnimationWriterTests: XCTestCase {
    // Independently encoded, 3×2, full-canvas red and green GIF87a frames.
    private let red = Data(base64Encoded: "R0lGODdhAwACAIEAAP8AAAAAAAAAAAAAACwAAAAAAwACAAAIBgABCBwYEAA7")!
    private let green = Data(base64Encoded: "R0lGODdhAwACAIEAAACAAAAAAAAAAAAAACwAAAAAAwACAAAIBgABCBwYEAA7")!

    func testOneLoopExtensionPaletteReuseLocalPaletteAndLongHold() throws {
        var blocks: [Data] = []
        var writer = GIFAnimationWriter(loops: 6) { blocks.append($0) }
        try writer.append(red, hundredths: 3)
        try writer.append(green, hundredths: 5)
        try writer.append(red, hundredths: 65_538)
        try writer.finish()
        XCTAssertEqual(blocks.count, 6)
        XCTAssertEqual(String(decoding: blocks[0].prefix(6), as: UTF8.self), "GIF89a")
        XCTAssertEqual(Array(blocks[0].suffix(5)), [3, 1, 6, 0, 0])
        let images = Array(blocks[1...4])
        XCTAssertEqual(images.map { UInt16($0[4]) | UInt16($0[5]) << 8 }, [3, 5, 65_535, 3])
        XCTAssertEqual(images.map { $0[17] & 0x80 != 0 }, [false, true, false, false])
        XCTAssertEqual(blocks.last, Data([0x3B]))
        XCTAssertThrowsError(try writer.finish())
        XCTAssertThrowsError(try writer.append(red, hundredths: 2))
    }

    func testRejectsTruncationBeforeWritingAnInvalidFrameAndRespectsDataSliceIndices() throws {
        var out = Data(), writer = GIFAnimationWriter(loops: -1) { out.append($0) }
        for n in 0..<red.count { XCTAssertThrowsError(try writer.append(red.prefix(n), hundredths: 2)) }
        XCTAssertTrue(out.isEmpty); XCTAssertThrowsError(try writer.finish())
        let prefix = Data(repeating: 123, count: 13), padded = prefix + red
        try writer.append(padded.dropFirst(prefix.count), hundredths: 2)
        let count = out.count
        var resized = red; resized[6] = 4; resized[30] = 4
        XCTAssertThrowsError(try writer.append(resized, hundredths: 2))
        XCTAssertEqual(out.count, count)
        var withComment = green; withComment.removeLast(); withComment.append(contentsOf: [0x21, 0xfe, 1, 65, 0, 0x3b])
        try writer.append(withComment, hundredths: 2); try writer.finish()
    }

    func testTimingHasNoDriftAndCapPreservesEntireMovieAndReturnTrip() throws {
        var s = GIFExportSettings(); s.frameRate = 30
        let plan = try XCTUnwrap(ExportPlanning.GIFFramePlan(duration: 10, settings: s))
        XCTAssertEqual(plan.count, 300); XCTAssertEqual(plan.reduce(0) { $0 + $1.hundredths }, 1000)
        XCTAssertEqual(Set(plan.map(\.hundredths)), [3, 4])
        s.boomerang = true
        let long = try XCTUnwrap(ExportPlanning.GIFFramePlan(duration: 120, settings: s))
        XCTAssertEqual(long.count, 1800); XCTAssertEqual(long.forwardCount, 901)
        XCTAssertEqual(long[900].sourceTime, 120 - 1.0 / 30, accuracy: 0.000001)
        XCTAssertEqual(long[901], long[899]); XCTAssertEqual(long.last, long[1])
        XCTAssertEqual(long.prefix(901).reduce(0) { $0 + $1.hundredths }, 12_000)
        XCTAssertNil(ExportPlanning.GIFFramePlan(duration: .greatestFiniteMagnitude, settings: s))
        XCTAssertEqual(ExportPlanning.videoBytes(duration: .greatestFiniteMagnitude, videoBitrate: Int.max, audioKbps: Int.max), Int64.max)
        XCTAssertEqual(ExportPlanning.gifBytes(duration: 2, width: Int.max, height: Int.max, settings: s), Int64.max)
    }

    func testSeededPlansStayBoundedAndMatchCentisecondTimeline() throws {
        var r: UInt64 = 0x676966
        func next(_ bound: Int) -> Int { r = r &* 6_364_136_223_846_793_005 &+ 1; return Int((r >> 32) % UInt64(bound)) }
        for _ in 0..<2_048 {
            var s = GIFExportSettings()
            s.frameRate = Double(1 + next(50)); s.speed = [0.125, 0.5, 1, 1.25, 2, 8][next(6)]
            s.boomerang = next(2) == 0
            let duration = Double(1 + next(100_000)) / 100
            let plan = try XCTUnwrap(ExportPlanning.GIFFramePlan(duration: duration, settings: s))
            XCTAssertLessThanOrEqual(plan.count, ExportPlanning.gifFrameLimit)
            let forward = plan.prefix(plan.forwardCount)
            XCTAssertEqual(forward.reduce(0) { $0 + $1.hundredths }, max(2 * plan.forwardCount, Int((duration / s.speed * 100).rounded())))
            XCTAssertTrue(forward.allSatisfy { $0.sourceTime >= 0 && $0.sourceTime < duration && (2...65_535).contains($0.hundredths) })
            if plan.count > plan.forwardCount { XCTAssertEqual(plan.last, plan[1]) }
        }
    }
}
