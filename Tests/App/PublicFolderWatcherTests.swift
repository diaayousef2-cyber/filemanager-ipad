import Foundation
import XCTest
@testable import FileManager

final class PublicFolderWatcherTests: XCTestCase {
    func testBurstsCoalesceWithBoundedMonotonicLatency() throws {
        var window = PublicFolderEventWindow()
        let start = ContinuousClock().now, token = window.registration
        let first = try XCTUnwrap(window.schedule(token, now: start))
        XCTAssertEqual(start.duration(to: first), .milliseconds(300))
        for _ in 0..<1_000 { XCTAssertNil(window.schedule(token, now: start)) }
        XCTAssertTrue(window.delivered(token, now: first))
        let second = try XCTUnwrap(window.schedule(token, now: first.advanced(by: .milliseconds(10))))
        XCTAssertEqual(first.duration(to: second), .seconds(1))
        XCTAssertTrue(window.delivered(token, now: second))
        let later = second.advanced(by: .seconds(20))
        XCTAssertEqual(window.schedule(token, now: later), later.advanced(by: .milliseconds(300)))
    }

    func testRetiredSourceCannotScheduleOrClearReplacementDelivery() throws {
        var window = PublicFolderEventWindow()
        let now = ContinuousClock().now, first = window.registration
        XCTAssertNotNil(window.schedule(first, now: now))
        window.invalidate()
        let next = window.registration
        XCTAssertNil(window.schedule(first, now: now))
        XCTAssertNotNil(window.schedule(next, now: now))
        XCTAssertFalse(window.delivered(first, now: now))
        XCTAssertNil(window.schedule(next, now: now))
        XCTAssertTrue(window.delivered(next, now: now))
        XCTAssertFalse(window.delivered(next, now: now))
    }
}
