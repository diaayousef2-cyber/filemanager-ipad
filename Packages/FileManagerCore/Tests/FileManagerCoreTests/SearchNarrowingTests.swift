import XCTest
@testable import FileManagerCore

/// Searching a place that was arranged already, and choosing a run of its rows.
final class SearchNarrowingTests: XCTestCase {
    private struct Numbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state &+= 0x9E37_79B9_7F4A_7C15; var z = state; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB; return z ^ (z >> 31) }
    }
    private struct Row: ArrangeableItem {
        var id: String, name: String, kind: FileKind, size: Int64, modified: Date
        var deleted: Date?, anchor = false, childCount: Int?, added: Date?, created: Date?, duration: Double?
    }
    private func rows(_ count: Int, _ random: inout Numbers) -> [Row] {
        (0..<count).map { index in
            Row(id: "\(index)", name: ["IMG_", "Été ", "clip", "Notes "].randomElement(using: &random)! + String(Int.random(in: 0...(count * 2), using: &random)) + ".x", kind: FileKind.allCases.randomElement(using: &random)!,
                size: Int64.random(in: 0...900, using: &random), modified: Date(timeIntervalSinceReferenceDate: Double(Int.random(in: 0...40_000, using: &random))), added: Date(timeIntervalSinceReferenceDate: Double(Int.random(in: 0...40_000, using: &random))))
        }
    }

    func testNarrowingGivesWhatArrangingAgainWould() throws {
        var random = Numbers(state: 5)
        for round in 0..<300 {
            let source = rows(Int.random(in: 0...120, using: &random), &random), grouping: ExplorerGrouping = Bool.random(using: &random) ? .kind : .none
            // Imports are left out: their batches may join over items that a search hides.
            let sort = [SortKey.name, .date, .created, .size, .length, .kind].randomElement(using: &random)!
            let options = ExplorerArrangement.Options(sort: sort, ascending: Bool.random(using: &random), grouping: grouping)
            let whole = try ExplorerArrangement.arrange(source, query: ItemQuery(), options: options)
            XCTAssertEqual(whole.order.map { source[Int($0)].id }, whole.items.map(\.id))
            let query = ItemQuery(text: ["", "1", "ete", "IMG_2", "zzz"].randomElement(using: &random)!, kinds: Bool.random(using: &random) ? [.image, .text] : [], minimumSize: Bool.random(using: &random) ? 300 : nil)
            let again = try ExplorerArrangement.arrange(source, query: query, options: options)
            let narrow = try ExplorerArrangement.narrow(source, order: whole.order, query: query, grouping: grouping, checkpoint: {})
            XCTAssertEqual(narrow.items.map(\.id), again.items.map(\.id), "round \(round), \(sort)")
            XCTAssertEqual(narrow.sections, again.sections); XCTAssertEqual(narrow.order, again.order)
        }
        // An order of another list is never followed outside this one.
        XCTAssertEqual(try ExplorerArrangement.narrow(rows(3, &random), order: [2, 9, -1, 0], query: ItemQuery(), grouping: .none, checkpoint: {}).items.map(\.id), ["2", "0"])
    }
    func testNarrowingIsFastWithTwoHundredThousandRows() throws {
        var random = Numbers(state: 9)
        let source = rows(200_000, &random), options = ExplorerArrangement.Options()
        func time<T>(_ body: () throws -> T) rethrows -> (T, Double) { let start = Date(); let value = try body(); return (value, Date().timeIntervalSince(start) * 1000) }
        let (whole, first) = try time { try ExplorerArrangement.arrange(source, query: ItemQuery(), options: options) }
        let query = ItemQuery(text: "img")
        let (again, sorted) = try time { try ExplorerArrangement.arrange(source, query: query, options: options) }
        let (narrow, kept) = try time { try ExplorerArrangement.narrow(source, order: whole.order, query: query, grouping: .none, checkpoint: {}) }
        print("FILES 200,000 rows: arranged \(Int(first)) ms; a search sorted again \(Int(sorted)) ms, narrowed \(Int(kept)) ms, \(narrow.items.count) found")
        // One letter finds nearly everything, more letters nearly nothing.
        for text in ["i", "1", "img_1999"] {
            let query = ItemQuery(text: text)
            let (_, sorted) = try time { try ExplorerArrangement.arrange(source, query: query, options: options) }
            let (found, kept) = try time { try ExplorerArrangement.narrow(source, order: whole.order, query: query, grouping: .none, checkpoint: {}) }
            print("FILES “\(text)”: sorted again \(Int(sorted)) ms, narrowed \(Int(kept)) ms, \(found.items.count) found")
        }
        XCTAssertEqual(narrow.items.map(\.id), again.items.map(\.id))
        XCTAssertLessThan(kept, sorted)
    }
    func testARunOfRowsPassesOverFoldedSections() {
        let sections = [("a", 0..<4), ("b", 4..<9), ("c", 9..<12)].map { ExplorerSection(id: $0.0, title: $0.0, symbol: nil, kind: nil, range: $0.1) }
        let map = ListingMap(sections: sections, folded: ["b"], count: 12)
        XCTAssertEqual(map.rows(between: 2, and: 10), [2..<4, 9..<11]); XCTAssertEqual(map.rows(between: 10, and: 2), [2..<4, 9..<11])
        XCTAssertEqual(map.rows(between: 5, and: 6), []); XCTAssertEqual(map.rows(between: 3, and: 3), [3..<4])
        XCTAssertEqual(map.rows(between: -1, and: 3), []); XCTAssertEqual(ListingMap().rows(between: 0, and: 5), [])
    }
}
