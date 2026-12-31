import XCTest
@testable import FileManagerCore

final class BrowserSessionMarkTests: XCTestCase {
    func testFirstLetterInEveryScript() {
        XCTAssertEqual(BrowserSessionMark.letter(of: "everyday"), "E")
        XCTAssertEqual(BrowserSessionMark.letter(of: "  work"), "W")
        XCTAssertEqual(BrowserSessionMark.letter(of: "عمل"), "ع")
        XCTAssertEqual(BrowserSessionMark.letter(of: "مُحمد"), "م")
        XCTAssertEqual(BrowserSessionMark.letter(of: "أحمد"), "أ")
        XCTAssertEqual(BrowserSessionMark.letter(of: "(2) shop"), "2")
        XCTAssertEqual(BrowserSessionMark.letter(of: "🦊 Fox"), "F")
        XCTAssertEqual(BrowserSessionMark.letter(of: "🦊"), "🦊")
        XCTAssertEqual(BrowserSessionMark.letter(of: "—"), "—")
        XCTAssertEqual(BrowserSessionMark.letter(of: ""), "?")
    }
    func testSameLettersAreNumberedInTheirOrder() {
        let marks = BrowserSessionMark.marks([("Work", nil), ("عمل", nil), ("web", nil), ("Shop", nil), ("Wiki", "emoji:📚"), ("علوم", nil)])
        XCTAssertEqual(marks, [.letter("W", number: 1), .letter("ع", number: 1), .letter("W", number: 2), .letter("S", number: nil), .emoji("📚"), .letter("ع", number: 2)])
    }
    func testTheFirstSessionShowsAPersonUntilALetterIsChosen() {
        XCTAssertEqual(BrowserSessionMark.marks([("Everyday", nil), ("Evening", nil)]), [BrowserSessionMark.standard, .letter("E", number: nil)])
        XCTAssertEqual(BrowserSessionMark.marks([("Everyday", BrowserSessionMark.letterChosen), ("Evening", nil)]), [.letter("E", number: 1), .letter("E", number: 2)])
        XCTAssertEqual(BrowserSessionMark.marks([("Everyday", "symbol:star.fill")]), [.symbol("star.fill")])
    }
    func testChosenMarksAreKeptAndOthersRefused() {
        for mark in [BrowserSessionMark.symbol("star.fill"), .emoji("👩‍💻"), .emoji("🇯🇴"), .emoji("❤️"), .emoji("1️⃣")] { XCTAssertEqual(BrowserSessionMark.chosen(mark.stored), mark) }
        XCTAssertNil(BrowserSessionMark.chosen(nil))
        for bad in ["", "symbol:", "emoji:", "emoji:abc", "emoji:7", "else:1"] { XCTAssertNil(BrowserSessionMark.chosen(bad), bad) }
        XCTAssertEqual(BrowserSessionMark.emoji(in: "a🦊b🐼 "), "🐼")
        XCTAssertNil(BrowserSessionMark.emoji(in: "12#*"))
    }
}
