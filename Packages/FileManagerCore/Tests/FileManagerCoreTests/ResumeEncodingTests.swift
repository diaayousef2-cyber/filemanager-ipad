import Foundation
import XCTest
@testable import FileManagerCore

final class ResumeEncodingTests: XCTestCase {
    static func largeBook() -> ResumeBook {
        // Each path component is shorter than 255 bytes. The fixture tests the
        // resume-key contract in memory and need not create 2,000 actual files.
        let parent = String(repeating: String(repeating: "n", count: 127) + "/", count: 18)
        var book = ResumeBook()
        for i in 0..<ResumeBook.capacity {
            _ = book.record(key: parent + "\(i).mp4", name: "Film \(i).mp4", position: 100 + Double(i),
                            duration: 7200, now: Date(timeIntervalSince1970: Double(i)))
        }
        return book
    }
    func testEveryValidLargeRecordRoundTripsWithoutExtraEscaping() throws {
        let book = Self.largeBook()
        let oldEncoding = try JSONEncoder().encode(book), bytes = try book.encoded()
        XCTAssertGreaterThan(bytes.count, 4 * 1_048_576)
        XCTAssertLessThanOrEqual(bytes.count, oldEncoding.count)
        XCTAssertEqual(try ResumeBook.decode(oldEncoding), book)
        XCTAssertEqual(try ResumeBook.decode(bytes), book)
        XCTAssertEqual(try book.encoded(), bytes)
    }
    func testLongDisplayNameRecoversAndInvalidRelocationCannotPoisonOtherRecords() throws {
        let family = "👩‍👩‍👧‍👦", huge = String(repeating: family, count: 255)
        let legacy: [String: Any] = ["points": ["a": ["name": huge, "position": 123.25, "duration": 1000, "updated": 721]]]
        var book = try ResumeBook.decode(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(book.position(for: "a"), 123.25)
        XCTAssertEqual(book.points["a"]?.name, String(repeating: family, count: 1024 / family.utf8.count))
        XCTAssertTrue(book.record(key: "b", name: huge, position: 200, duration: 1000, now: .distantPast))
        XCTAssertFalse(book.record(key: "c", name: "c", position: 200, duration: 1000, now: Date(timeIntervalSinceReferenceDate: .infinity)))
        let before = book
        book.relocate { $0 == "a" ? String(repeating: "a", count: 4097) : $0 }
        XCTAssertEqual(book, before)
        XCTAssertEqual(try ResumeBook.decode(book.encoded()), before)
    }
}
