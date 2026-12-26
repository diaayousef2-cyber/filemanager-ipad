import Foundation
import XCTest
@testable import FileManagerCore

final class ArrangementWorkTests: XCTestCase {
    private final class Reads {
        var names = 0, dates = 0, durations = 0
    }

    private struct Item: ArrangeableItem {
        let id: String
        let reads: Reads
        var title: String
        var createdAt = 0.0
        var changedAt = 0.0
        var name: String { reads.names += 1; return title }
        var kind: FileKind { .video }
        var size: Int64 { 1 }
        var modified: Date { reads.dates += 1; return Date(timeIntervalSinceReferenceDate: changedAt) }
        var added: Date? { reads.dates += 1; return Date(timeIntervalSinceReferenceDate: createdAt) }
        var created: Date? { nil }
        var deleted: Date? { nil }
        var duration: Double? { reads.durations += 1; return nil }
        var anchor: Bool { false }
        var childCount: Int? { nil }
    }

    func testCompleteManualOrderAvoidsUnrelatedMetadataAndUnicodeFolds() throws {
        let counts = Reads()
        let items = (0..<8192).map { Item(id: String($0), reads: counts, title: "Éclair \($0)") }
        let ranks = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, items.count - $0.offset) })
        let sorted = try ExplorerArrangement.arrange(items, query: .init(), options: .init(sort: .manual), manual: ranks)
        XCTAssertEqual(sorted.items.map(\.id), Array(items.reversed()).map(\.id))
        XCTAssertEqual(counts.names, 0)
        XCTAssertEqual(counts.dates, 0)
        XCTAssertEqual(counts.durations, 0)
    }

    func testManualFallbackUsesRankedBridgeAcrossImportBatches() throws {
        let counts = Reads()
        // A ranked middle arrival groups both unranked items into the same
        // five-second chain. Their original modification dates then win.
        let items = [
            Item(id: "first", reads: counts, title: "A", createdAt: 0, changedAt: 300),
            Item(id: "middle", reads: counts, title: "B", createdAt: 4, changedAt: 200),
            Item(id: "last", reads: counts, title: "C", createdAt: 8, changedAt: 100),
        ]
        let sorted = try ExplorerArrangement.arrange(items, query: .init(), options: .init(sort: .manual), manual: ["middle": 0])
        XCTAssertEqual(sorted.items.map(\.id), ["middle", "last", "first"])
        XCTAssertEqual(counts.names, 0)
        XCTAssertEqual(counts.durations, 0)
    }
}
