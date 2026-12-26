import Foundation
import XCTest
@testable import FileManagerCore

final class ReadingShelfByteTests: XCTestCase {
    func testDamagedButDecodablePageSizesDoNotPreventOpeningList() throws {
        var shelf = ReadingShelf()
        let a = try shelf.add(address: "https://example.test/one", title: "One")
        let b = try shelf.add(address: "https://example.test/two", title: "Two")
        shelf.update(a.id) { $0.bytes = .max }
        shelf.update(b.id) { $0.bytes = 1 }
        let reopened = try JSONDecoder().decode(ReadingShelf.self, from: JSONEncoder().encode(shelf))
        XCTAssertEqual(reopened.bytes, .max)
        XCTAssertEqual(reopened.entries.count, 2)
        shelf.update(a.id) { $0.bytes = 120 }
        XCTAssertEqual(shelf.bytes, 121)
    }
}
