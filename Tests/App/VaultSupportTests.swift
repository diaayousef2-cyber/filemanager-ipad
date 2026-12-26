import XCTest
@testable import FileManager

@MainActor final class VaultSupportTests: XCTestCase {
    func testSixDotsKeepTheirNativeSpacingAndLegacyDigitsFitCompactKeypad() {
        for width: CGFloat in [52, 64, 80] {
            let usual = PasscodePad.dotMetrics(6, key: width)
            XCTAssertEqual(usual.gap, 14); XCTAssertEqual(usual.diameter, 13)
            for count in 6...16 {
                let dots = PasscodePad.dotMetrics(count, key: width)
                XCTAssertGreaterThanOrEqual(dots.diameter, 7)
                XCTAssertLessThanOrEqual(dots.diameter * CGFloat(count) + dots.gap * CGFloat(count - 1), width * 3.55 + 0.001)
            }
        }
    }
    func testDismissedVaultWindowDoesNotSpinWaitingForAnotherWindow() async {
        var waits = 0
        let ready = await VaultWindowWait.untilReady(while: { waits < 2 }) {
            waits += 1; throw CancellationError()
        }
        XCTAssertFalse(ready); XCTAssertEqual(waits, 1)
        let idle = await VaultWindowWait.untilReady(while: { false }) { XCTFail("An idle window must not wait") }
        XCTAssertTrue(idle)
    }
    func testLateBackgroundDeadlineCannotCancelNextQueueAndCompletionIsIdempotent() {
        var requests = BackgroundSubmission()
        let first = requests.begin()
        XCTAssertTrue(requests.cancel())  // The short first job finished before the system answered.
        XCTAssertFalse(requests.cancel())
        let second = requests.begin()
        XCTAssertFalse(requests.take(first))
        XCTAssertTrue(requests.pending)
        XCTAssertTrue(requests.take(second))
        XCTAssertFalse(requests.pending)
        XCTAssertFalse(requests.take(second))
    }
}
