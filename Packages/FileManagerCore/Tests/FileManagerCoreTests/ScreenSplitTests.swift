import XCTest
@testable import FileManagerCore

final class ScreenSplitTests: XCTestCase {
    func testOnlyAWindowWithRoomForBothIsShared() {
        XCTAssertTrue(ScreenSplit.fits(680)); XCTAssertTrue(ScreenSplit.fits(834))
        XCTAssertFalse(ScreenSplit.fits(679)); XCTAssertFalse(ScreenSplit.fits(0)); XCTAssertFalse(ScreenSplit.fits(.nan)); XCTAssertFalse(ScreenSplit.fits(.infinity))
    }
    func testNeitherScreenGetsTooNarrow() {
        var split = ScreenSplit(leading: .files)
        XCTAssertEqual([split.width(of: .files, in: 1200), split.width(of: .browser, in: 1200)], [600, 600])
        split.setShare(0.1, in: 1200)
        XCTAssertEqual([split.width(of: .files, in: 1200), split.width(of: .browser, in: 1200)], [340, 860])
        split.setShare(2, in: 1200); XCTAssertEqual(split.width(of: .browser, in: 1200), 340)
        split.setShare(.nan, in: 1200); XCTAssertEqual(split.width(of: .browser, in: 1200), 340)
        // Turned upright the same share gives way to the least width; too narrow for a moment, both have half.
        XCTAssertEqual([split.width(of: .files, in: 700), split.width(of: .browser, in: 700)], [360, 340])
        XCTAssertEqual([split.width(of: .files, in: 500), split.width(of: .browser, in: 500)], [250, 250])
        XCTAssertEqual(split.width(of: .files, in: 0), 0)
    }
    func testOneScreenKeepsItsWidthWhileTheOtherTakesTheChange() {
        var split = ScreenSplit(leading: .files, share: 0.5)
        for width in [1200.0, 1000, 940, 900, 760, 680] {
            split.setShare(split.holding(.files, at: 420, in: width), in: width)
            XCTAssertEqual(split.width(of: .files, in: width), min(420, width - 340), accuracy: 1, "\(width)")
            split.setShare(split.holding(.browser, at: 420, in: width), in: width)
            XCTAssertEqual(split.width(of: .browser, in: width), min(420, width - 340), accuracy: 1, "\(width)")
        }
        XCTAssertEqual(split.holding(.files, at: .nan, in: 900), split.share); XCTAssertEqual(split.holding(.files, at: 400, in: 0), split.share)
    }
    func testChangingSidesKeepsTheWidths() {
        var split = ScreenSplit(leading: .files)
        split.setShare(0.66, in: 1000); split.swap()
        XCTAssertEqual(split.leading, .browser)
        XCTAssertEqual([split.width(of: .files, in: 1000), split.width(of: .browser, in: 1000)], [660, 340])
    }
    func testTheDividerStopsAtTheLeastWidthAndClosesBeyondIt() {
        let split = ScreenSplit(leading: .browser)
        XCTAssertNil(split.divided(at: 500, in: 1000).closes); XCTAssertEqual(split.divided(at: 505, in: 1000).share, 0.5, "the middle holds")
        XCTAssertEqual(split.divided(at: 200, in: 1000).share, 0.34); XCTAssertNil(split.divided(at: 200, in: 1000).closes)
        XCTAssertEqual(split.divided(at: 169, in: 1000).closes, .browser); XCTAssertEqual(split.divided(at: -40, in: 1000).closes, .browser)
        XCTAssertEqual(split.divided(at: 831, in: 1000).closes, .files); XCTAssertEqual(split.divided(at: 831, in: 1000).share, 0.66)
        XCTAssertNil(split.divided(at: .nan, in: 1000).closes)
    }
    func testTheButtonLandsAtASideButNotInItsOwnCorner() {
        func side(_ x: Double, _ y: Double, _ width: Double = 1200) -> Bool? { ScreenSplit.landsLeft(x: x, y: y, in: width) }
        XCTAssertNil(side(38, 59), "still in the corner"); XCTAssertNil(side(300, 60), "along the bar")
        XCTAssertEqual(side(100, 400), true); XCTAssertEqual(side(480, 110), true)
        XCTAssertNil(side(600, 400), "between the halves")
        XCTAssertEqual(side(720, 400), false); XCTAssertEqual(side(1190, 30), false, "the other corner is far enough")
        // What is shown holds on until the finger has clearly left.
        XCTAssertEqual(ScreenSplit.landsLeft(x: 530, y: 90, in: 1200, now: true), true); XCTAssertNil(ScreenSplit.landsLeft(x: 550, y: 400, in: 1200, now: true)); XCTAssertNil(ScreenSplit.landsLeft(x: 300, y: 80, in: 1200, now: true))
        XCTAssertEqual(ScreenSplit.landsLeft(x: 670, y: 400, in: 1200, now: false), false); XCTAssertNil(ScreenSplit.landsLeft(x: 650, y: 400, in: 1200, now: false))
        XCTAssertNil(side(100, 400, 600)); XCTAssertNil(side(.nan, 400))
    }
    func testAStoredShareIsMadeSafe() throws {
        let stored = try JSONDecoder().decode(ScreenSplit.self, from: Data(#"{"leading":"browser","share":7,"used":"files"}"#.utf8))
        XCTAssertEqual(stored, ScreenSplit(leading: .browser, share: 1, used: .files))
        XCTAssertEqual(try JSONDecoder().decode(ScreenSplit.self, from: JSONEncoder().encode(stored)), stored)
    }
}
