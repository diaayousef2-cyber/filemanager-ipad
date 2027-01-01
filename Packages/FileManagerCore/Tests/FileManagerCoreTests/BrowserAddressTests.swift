import Foundation
import XCTest
@testable import FileManagerCore

final class BrowserAddressTests: XCTestCase {
    func testTabDraggingProjectsTheSameSlotThroughLTRAndRTL() {
        for count in [1,2,100] { for width in [320.0,640.0,1024.0] {
            let layout = BrowserTabStripLayout(count: count, selected: count / 2, viewport: width)
            for rtl in [false,true] { for i in 0..<count {
                let logical = layout.start(i), tile = layout.width(i)
                let x = BrowserTabAxis.physicalStart(logical, width: tile, container: width, rtl: rtl)
                XCTAssertEqual(BrowserTabAxis.start(minX: x, maxX: x+tile, inMin: 0, inMax: width, rtl: rtl), logical, accuracy: 0.00001)
                let middle = layout.centering(i)
                XCTAssertEqual(BrowserTabAxis.offset(BrowserTabAxis.offset(middle, maximum: layout.furthest, rtl: rtl), maximum: layout.furthest, rtl: rtl), middle, accuracy: 0.00001)
            } }
        } }
        XCTAssertEqual(BrowserTabPins.slot(at: .greatestFiniteMagnitude, offset: .greatestFiniteMagnitude, count: 100), 99)
        XCTAssertEqual(BrowserTabPins.slot(at: 0, offset: 0, count: .min), 0)
    }
    func testAuthorityEndsAtQueryOrFragmentEvenWithoutASlash() {
        XCTAssertTrue(BrowserSuggestion.Index.samePage("http://WWW.Example.test/?q=VALUE", "https://example.test?q=VALUE"))
        XCTAssertFalse(BrowserSuggestion.Index.samePage("https://example.test?q=Cat", "https://example.test?q=cat"))
        XCTAssertFalse(BrowserSuggestion.Index.samePage("https://example.test#Post", "https://example.test#post"))
        XCTAssertFalse(BrowserSuggestion.Index.samePage("https://example.test?q=tail/", "https://example.test?q=tail"))
        XCTAssertFalse(BrowserSuggestion.Index.samePage("https://example.test/#tail/", "https://example.test#tail"))
        let tab = UUID()
        let index = BrowserSuggestion.Index(tabs: [(tab, "One", "https://example.test?q=Cat")], bookmarks: [
            BrowserBookmark(title: "Alias", address: "http://WWW.EXAMPLE.test/?q=Cat", parent: nil),
            BrowserBookmark(title: "Two", address: "https://example.test?q=cat", parent: nil)], history: [])
        XCTAssertEqual(index.count, 2)
        XCTAssertEqual(Set(index.rank("example").map(\.address)), ["https://example.test?q=Cat", "https://example.test?q=cat"])
        XCTAssertEqual(index.rank("Alias").first?.source, .tab(tab))
    }
    func testDuplicateRowIDsInRecoveredHistoryNeverDeleteOtherPages() throws {
        let id = UUID(), session = UUID()
        let entries = ["first","second"].map { HistoryEntry(id: id, title: $0, address: "https://example.test/\($0)", date: Date(), session: session) }
        var history = try JSONDecoder().decode(BrowsingHistory.self, from: JSONEncoder().encode(entries))
        XCTAssertEqual(Set(history.entries.map(\.id)).count, 2)
        history.remove(ids: [try XCTUnwrap(history.entries.first?.id)])
        XCTAssertEqual(history.entries.count, 1)
    }
}
