import XCTest
@testable import FileManagerCore

/// Where a tab opened from a page goes, and how far a page rises for the keyboard.
final class BrowserPlacesTests: XCTestCase {
    func testATabGoesBehindWhatItsPageOpenedBefore() {
        func place(_ opener: Int, _ order: [Int], _ openers: [Int: Int] = [:], pinned: Int = 0) -> Int {
            BrowserTabChain.place(openedFrom: opener, order: order, links: openers.mapValues { BrowserTabLink($0) }, pinned: pinned)
        }
        XCTAssertEqual(place(1, [1, 9]), 1, "right after its page")
        XCTAssertEqual(place(1, [1, 2, 3, 9], [2: 1, 3: 1]), 3, "older to newer")
        XCTAssertEqual(place(1, [1, 2, 4, 3, 9], [2: 1, 3: 1, 4: 2]), 4, "past what those opened in turn")
        XCTAssertEqual(place(2, [1, 2, 4, 3, 9], [2: 1, 3: 1, 4: 2]), 3, "before the next one of the page above")
        XCTAssertEqual(place(1, [1, 9, 2], [2: 1]), 1, "one that was moved away does not count")
        XCTAssertEqual(place(1, [2, 1, 9], [2: 1]), 2, "nor one put before its page")
        XCTAssertEqual(place(7, [1, 2]), 2, "its page is closed")
        XCTAssertEqual(place(1, [1, 2, 9], [1: 2, 2: 1]), 2, "never round in circles")
    }
    func testFromPinnedTabsBehindTheCircles() {
        let openers = [11: 1, 12: 1, 21: 2].mapValues { BrowserTabLink($0) }
        XCTAssertEqual(BrowserTabChain.place(openedFrom: 1, order: [1, 2, 9], links: [:], pinned: 2), 2)
        XCTAssertEqual(BrowserTabChain.place(openedFrom: 1, order: [1, 2, 21, 11, 12, 9], links: openers, pinned: 2), 5)
        XCTAssertEqual(BrowserTabChain.place(openedFrom: 2, order: [1, 2, 21, 11, 12, 9], links: openers, pinned: 2), 3)
        XCTAssertEqual(BrowserTabChain.place(openedFrom: 1, order: [1, 2, 9, 11], links: openers, pinned: 2), 2)
    }
    func testOnlyADockedKeyboardCoversThePage() {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800)
        func cover(_ keyboard: CGRect, _ view: CGRect = CGRect(x: 0, y: 30, width: 1200, height: 750)) -> CGFloat { KeyboardOverlap.height(keyboard: keyboard, view: view, screen: screen) }
        XCTAssertEqual(cover(CGRect(x: 0, y: 400, width: 1200, height: 400)), 380, "from the page's own lower edge")
        XCTAssertEqual(cover(CGRect(x: 0, y: 800, width: 1200, height: 400)), 0, "put away")
        XCTAssertEqual(cover(.zero), 0)
        XCTAssertEqual(cover(CGRect(x: 700, y: 500, width: 320, height: 300)), 0, "floating")
        XCTAssertEqual(cover(CGRect(x: 0, y: 250, width: 1200, height: 400)), 0, "moved up")
        XCTAssertEqual(cover(CGRect(x: 0, y: 400, width: 1200, height: 400), CGRect(x: 100, y: 20, width: 500, height: 300)), 0, "a window above it")
        XCTAssertEqual(cover(CGRect(x: 0, y: 400, width: 1200, height: 400), CGRect(x: 100, y: 380, width: 500, height: 400)), 240, "something is always left")
        XCTAssertEqual(cover(CGRect(x: 0, y: CGFloat.infinity, width: 1200, height: 400)), 0)
    }
}
