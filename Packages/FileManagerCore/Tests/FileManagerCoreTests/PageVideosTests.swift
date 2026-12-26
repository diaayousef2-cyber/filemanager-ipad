import XCTest
@testable import FileManagerCore

final class PageVideosTests: XCTestCase {
    /// A page that goes from video to video for hours: what is saved of the capture has to be readable again.
    func testACaptureOfAPageWithEndlessVideosCanBeReadAgain() throws {
        var state = CaptureState()
        let meant = state.group(duration: 5_000, live: false)
        _ = try state.slot(group: meant, sound: false)
        for number in 1...900 { _ = state.group(duration: Double(number) * 4, live: false) }
        XCTAssertEqual(state.group(duration: 5_000.4, live: false), meant)
        let read = try JSONDecoder().decode(CaptureState.self, from: JSONEncoder().encode(state))
        XCTAssertLessThanOrEqual(read.groups.count, 256); XCTAssertEqual(read.slots.count, 1)
        XCTAssertEqual(read.groups[read.slots[0].group].duration, 5_000)
    }
}
