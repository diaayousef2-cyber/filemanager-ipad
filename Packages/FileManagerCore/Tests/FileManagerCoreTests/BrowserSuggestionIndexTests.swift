import Foundation
import XCTest
@testable import FileManagerCore

final class BrowserSuggestionIndexTests: XCTestCase {
    func testOnePageIsOfferedOnceAndKeepsTheChipOfItsTab() {
        let address = "https://example.test/document", tab = UUID(), session = UUID()
        let index = BrowserSuggestion.Index(tabs: [(id: tab, title: "Blue sky", address: address)], bookmarks: [
            BrowserBookmark(title: "A green thing", address: "http://www.example.test/document/", parent: nil),
            BrowserBookmark(title: "Blue bookmark", address: "https://example.test/other", parent: nil)
        ], history: [HistoryEntry(title: "Red visit", address: address, date: Date(), session: session, visits: 20)])
        let open = BrowserSuggestion(title: "Blue sky", address: address, source: .tab(tab))
        XCTAssertEqual(index.count, 2)
        XCTAssertEqual(index.rank("BLUE"), [open, BrowserSuggestion(title: "Blue bookmark", address: "https://example.test/other", source: .bookmark)])
        XCTAssertEqual(index.rank("blue", limit: 1), [open])
        XCTAssertEqual(index.rank("green"), [open])
        XCTAssertEqual(index.rank("red"), [open])
        XCTAssertTrue(index.rank("", limit: 7).isEmpty)
        XCTAssertTrue(index.rank("blue", limit: -5).isEmpty)
    }

    func testTextOutsideAsciiMatchesAndEqualPagesKeepTheirOrder() {
        let books = (0..<145).map { i in BrowserBookmark(title: "موسيقى DÍA \(i)", address: "https://www.site.test/collection/\(i)", parent: nil) }
        let index = BrowserSuggestion.Index(tabs: [], bookmarks: books, history: [])
        XCTAssertEqual(index.rank("collection د", limit: 3), [])
        XCTAssertEqual(index.rank("موسيقى", limit: 3).map(\.title), Array(books.prefix(3)).map(\.title))
        XCTAssertEqual(index.rank(" collection   dia ", limit: 200).count, 145)
        XCTAssertEqual(index.rank("140").first?.title, books[140].title)
    }

    func testRevisitKeepsHistoryIdentityAndRecentLimitNeverLeaksAnotherProfile() {
        let p = UUID(), other = UUID(), a = "https://site.test/a", b = "https://site.test/b"
        var history = BrowsingHistory()
        history.record(title: "Old", address: a, session: p, date: .distantPast)
        let id = history.entries.first?.id
        history.record(title: "Other profile", address: a, session: other)
        history.record(title: "Middle", address: b, session: p)
        history.record(title: "New", address: a, session: p)
        XCTAssertEqual(history.search("", session: p, limit: 1).map(\.id), id.map { [$0] } ?? [])
        XCTAssertEqual(history.search("  \n", session: p, limit: 2).map(\.title), ["New", "Middle"])
        XCTAssertEqual(history.search("", session: p, limit: 1).first?.visits, 2)
        XCTAssertEqual(history.search("", session: p, limit: 0), [])
        XCTAssertEqual(history.search("other", session: p, limit: 3), [])
        XCTAssertEqual(history.search("", session: other, limit: 1).map(\.title), ["Other profile"])
    }
}
