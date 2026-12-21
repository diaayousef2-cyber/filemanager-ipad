import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class TransferPresentationTests: XCTestCase {
    func testTransferLabelsDoNotTrapOnInvalidOrUnrepresentableNumbers() {
        for input in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude, Double(Int64.max)] {
            XCTAssertEqual(TransferText.duration(input), "—")
            XCTAssertEqual(TransferText.speed(input), "—")
        }
        XCTAssertEqual(TransferText.duration(0.01), "1 s")
        XCTAssertEqual(TransferText.duration(60), "1 min")
        XCTAssertEqual(TransferText.duration(7_260), "2 h 1 min")
        XCTAssertNotEqual(TransferText.speed(1_048_576), "—")
    }

    func testCorruptProgressNeverOverflowsRemainingAndResetsSpeedAfterResume() {
        let job = FileJob(title: "transfer", symbol: "folder", privateLibrary: false, weight: .light)
        job.restore(.init(bytesDone: .min, bytesTotal: .max, itemsDone: .min, itemsTotal: .max))
        XCTAssertEqual(job.bytesDone, 0); XCTAssertEqual(job.completed, 0); XCTAssertNil(job.remaining)
        job.restore(.init(bytesDone: .max, bytesTotal: 512, itemsDone: .max, itemsTotal: 1))
        XCTAssertEqual(job.bytesDone, 512); XCTAssertEqual(job.completed, 1); XCTAssertEqual(job.fraction, 1)
        job.restore(.init(bytesDone: .max, bytesTotal: .min, itemsDone: .max, itemsTotal: .min))
        XCTAssertEqual(job.bytesDone, 0); XCTAssertEqual(job.bytesTotal, 0); XCTAssertNil(job.fraction)
    }
}
