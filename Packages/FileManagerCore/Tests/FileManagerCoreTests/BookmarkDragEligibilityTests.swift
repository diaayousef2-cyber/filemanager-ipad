import Foundation
import XCTest
@testable import FileManagerCore

final class BookmarkDragEligibilityTests: XCTestCase {
    func testHoverTargetsMatchFinalMoveAcrossDepthCyclesAndMultiDrags() throws {
        var tree = BookmarkTree()
        var spine: [UUID] = []
        for level in 1...BookmarkTree.maximumDepth {
            spine.append(try tree.addFolder(title: "Level " + String(level), in: spine.last))
        }
        let spare = try tree.addFolder(title: "Other", in: nil)
        let leaf = try tree.add(title: "Leaf", address: "https://example.invalid/", in: spare)
        let targets = [Optional<UUID>.none] + (spine + [spare]).map(Optional.some)
        let selections = [[spine[0]], [spine[3]], [spine[7]], [spare], [leaf], [spare, leaf], [spine[3], spare], [spine[3], spine[5]]]
        for moving in selections {
            let eligible = try XCTUnwrap(tree.dropFolders(for: Set(moving)))
            for target in targets {
                var check = tree
                let succeeds: Bool
                do { try check.place(moving, in: target, atListed: nil); succeeds = true }
                catch { succeeds = false }
                let preview = target.map(eligible.contains) ?? true
                XCTAssertEqual(preview, succeeds, "The hover must agree with drop, even at the depth limit.")
            }
        }
        XCTAssertNil(tree.dropFolders(for: [])); XCTAssertNil(tree.dropFolders(for: [leaf, UUID()]))
    }

    func testOpenedBookmarkFolderFollowsMovesAndRemovedAncestorsFallBack() throws {
        var tree = BookmarkTree()
        let a = try tree.addFolder(title: "A", in: nil), b = try tree.addFolder(title: "B", in: a)
        let c = try tree.addFolder(title: "C", in: b), d = try tree.addFolder(title: "D", in: nil)
        let previous = [a, b, c]
        XCTAssertEqual(tree.currentFolderPath(previous: previous), previous)
        try tree.move(b, to: d)
        let moved = tree.currentFolderPath(previous: previous)
        XCTAssertEqual(moved, [d, b, c])
        _ = try tree.remove(b)
        XCTAssertEqual(tree.currentFolderPath(previous: moved), [d])
        _ = try tree.remove(d)
        XCTAssertTrue(tree.currentFolderPath(previous: moved).isEmpty)
    }
}
