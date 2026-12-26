import Foundation
import XCTest
@testable import FileManagerCore

final class InventoryLoadTests: XCTestCase {
    func testArbitraryOrderVisibilityAgreesWithIndependentParentWalk() throws {
        var seed: UInt64 = 0x1A7E_600D
        func next(_ upper: Int) -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1; return Int((seed >> 32) % UInt64(upper)) }
        for run in 0..<45 {
            var rows: [FileManagerCore.LibraryItem] = [], folders: [UUID] = []
            for index in 0..<420 {
                let parent = !folders.isEmpty && next(5) != 0 ? folders[next(folders.count)] : nil
                let folder = index < 3 || next(9) == 0
                var row = FileManagerCore.LibraryItem(parent: parent, name: "row-\(index)", folder: folder)
                if run != 0, next(7) == 0 { row.trashed = .distantPast }
                rows.append(row)
                if folder { folders.append(row.id) }
            }
            let original = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            // The source is unordered; a child's record can precede all of its ancestors.
            for i in rows.indices.reversed() { rows.swapAt(i, next(i + 1)) }
            let inventory = try Inventory(rows, strictNames: true)
            var visible: [UUID: Int] = [:]
            for row in rows {
                var cursor: FileManagerCore.LibraryItem? = row, hidden = false
                while let current = cursor {
                    if current.trashed != nil { hidden = true; break }
                    cursor = current.parent.flatMap { original[$0] }
                }
                XCTAssertEqual(inventory.isHidden(row.id), hidden)
                if !hidden, let parent = row.parent { visible[parent, default: 0] += 1 }
            }
            XCTAssertEqual(inventory.visibleCounts, visible)
        }
    }

    func testExactDepthBoundaryCyclesAndInvalidParents() throws {
        var rows = [FileManagerCore.LibraryItem(name: "root", folder: true)]
        for index in 1...Inventory.maximumDepth {
            rows.append(.init(parent: rows.last!.id, name: "level-\(index)", folder: true))
        }
        XCTAssertNoThrow(try Inventory(Array(rows.reversed()), strictNames: false))
        let tooDeep = rows + [FileManagerCore.LibraryItem(parent: rows.last!.id, name: "too deep")]
        XCTAssertThrowsError(try Inventory(tooDeep, strictNames: false))
        var cycle = rows
        cycle[0].parent = cycle[1].id
        XCTAssertThrowsError(try Inventory(cycle, strictNames: false))
        var bad = rows
        bad[0].folder = false
        XCTAssertThrowsError(try Inventory(bad, strictNames: false))
        bad = rows; bad[1].parent = UUID()
        XCTAssertThrowsError(try Inventory(bad, strictNames: false))
        let hidden = try Inventory([], strictNames: true)
        XCTAssertTrue(hidden.visibleCounts.isEmpty)
    }
}
