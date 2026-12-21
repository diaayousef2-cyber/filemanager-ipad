import Foundation
import XCTest
@testable import FileManagerCore

final class BookmarkMoveTests: XCTestCase {
    func testForwardMarkPreservesOriginAndEscapedPathButIgnoresQueryAndFragment() throws {
        func url(_ string: String) throws -> URL { try XCTUnwrap(URL(string: string)) }
        let mark = BrowserForwardMark(depth: 2, url: try url("https://example.org:443/a%2Fb?start=1"))
        XCTAssertEqual(mark.place(depth: 2, url: try url("https://EXAMPLE.org/a%2Fb?start=2#here"), ahead: []), .here)
        for wrong in ["http://example.org/a%2Fb", "https://example.org:8443/a%2Fb", "https://example.org/a/b"] {
            XCTAssertEqual(mark.place(depth: 2, url: try url(wrong), ahead: []), .gone)
            XCTAssertEqual(mark.place(depth: 1, url: nil, ahead: [try url(wrong)]), .gone)
        }
        XCTAssertEqual(mark.place(depth: 1, url: nil, ahead: [try url("https://example.org/a%2Fb#ok")]), .behind)
    }

    func testDeepestBookmarkCountsWhenAnAncestorMovesAndPickerAgrees() throws {
        var tree = BookmarkTree()
        let box = try tree.addFolder(title: "Box", in: nil)
        let inside = try tree.addFolder(title: "Inside", in: box)
        let bookmark = try tree.add(title: "Page", address: "https://site.example/", in: inside)
        var chain: [UUID] = []
        for depth in 1...BookmarkTree.maximumDepth {
            chain.append(try tree.addFolder(title: "Level \(depth)", in: chain.last))
        }
        let before = tree
        XCTAssertThrowsError(try tree.move(box, to: chain[5])) { XCTAssertEqual($0 as? BookmarkError, .tooDeep) }
        XCTAssertEqual(tree, before)
        let destinations = Set(tree.destinations(for: box).map(\.folder.id))
        XCTAssertFalse(destinations.contains(box))
        XCTAssertFalse(destinations.contains(inside))
        XCTAssertTrue(destinations.contains(chain[4]))
        XCTAssertFalse(destinations.contains(chain[5]))
        try tree.move(box, to: chain[4])
        XCTAssertEqual(tree.depth(of: bookmark), BookmarkTree.maximumDepth)
        XCTAssertEqual(try JSONDecoder().decode(BookmarkTree.self, from: JSONEncoder().encode(tree)), tree)
    }

    func testDamagedSavedRecordCannotEraseOtherBookmarksOrShadowAValidCopy() throws {
        let folder = BrowserBookmark(title: "Group", address: nil, parent: nil)
        let valid = BrowserBookmark(title: "Home", address: "https://example.com/", parent: folder.id)
        var duplicate = valid
        duplicate.address = "not a web address"
        let entries = try [folder, duplicate, valid].map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
        let data = try JSONSerialization.data(withJSONObject: [entries[0], ["id": 17], entries[1], entries[2], NSNull()])
        let tree = try JSONDecoder().decode(BookmarkTree.self, from: data)
        XCTAssertEqual(tree.items, [folder, valid])
        XCTAssertEqual(tree.listed(in: folder.id), [valid])
    }

    func testMixedSourceBatchDropsAtTheVisibleGap() throws {
        var tree = BookmarkTree()
        let boxes = try ["A", "B", "C"].map { try tree.addFolder(title: $0, in: nil) }
        let bookmarks = try (0..<20).map { try tree.add(title: "Site", address: "https://example.com/\($0)", in: boxes[$0 % 3]) }
        var seed: UInt64 = 0x13B00C5
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(n))
        }
        for _ in 0..<500 {
            let parent = boxes[next(boxes.count)], before = tree.listed(in: parent).map(\.id)
            let gap = next(before.count + 1)
            let selection = (0...next(5)).map { _ in bookmarks[next(bookmarks.count)] }
            var seen: Set<UUID> = []
            let unique = selection.filter { seen.insert($0).inserted }
            let expected = before[..<gap].filter { !seen.contains($0) } + unique + before[gap...].filter { !seen.contains($0) }
            try tree.place(selection, in: parent, atListed: gap)
            XCTAssertEqual(tree.listed(in: parent).map(\.id), expected)
            XCTAssertNil(tree.consistencyProblem())
        }
    }

    func testHistorySalvagesIndividualRecordsAndSaturatesExtremeVisitCounts() throws {
        let profile = UUID(), entry = HistoryEntry(title: "Keep", address: "https://example.org/item", date: Date(), session: profile, visits: Int.max)
        let record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))
        let bytes = try JSONSerialization.data(withJSONObject: [NSNull(), record, ["id": 0]])
        var history = try JSONDecoder().decode(BrowsingHistory.self, from: bytes)
        XCTAssertEqual(history.entries.map(\.address), [entry.address])
        XCTAssertEqual(history.entries.first?.visits, 1_000_000)
        history.record(title: "Visited", address: entry.address, session: profile)
        XCTAssertEqual(history.entries.first?.visits, 1_000_000)
        XCTAssertThrowsError(try JSONDecoder().decode(BrowsingHistory.self, from: Data("{}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(BrowsingHistory.self, from: Data("[null,{}]".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(BookmarkTree.self, from: Data("[null,{}]".utf8)))
        XCTAssertTrue(try JSONDecoder().decode(BrowsingHistory.self, from: Data("[]".utf8)).entries.isEmpty)
    }

    func testInvalidEditCannotRenameAndBatchDropIsAtomic() throws {
        var tree = BookmarkTree()
        let a = try tree.add(title: "A", address: "https://a.example/", in: nil)
        let b = try tree.add(title: "B", address: "https://b.example/", in: nil)
        let c = try tree.add(title: "C", address: "https://c.example/", in: nil)
        let folder = try tree.addFolder(title: "Box", in: nil)
        let child = try tree.add(title: "Inside", address: "https://inside.example/", in: folder)
        let before = tree
        XCTAssertThrowsError(try tree.update(a, title: "Wrong", address: "invalid")) { XCTAssertEqual($0 as? BookmarkError, .invalidAddress) }
        XCTAssertEqual(tree, before)
        XCTAssertThrowsError(try tree.place([a, UUID()], in: folder, atListed: 0))
        XCTAssertEqual(tree, before)
        XCTAssertThrowsError(try tree.place([b, folder], in: folder, atListed: nil))
        XCTAssertEqual(tree, before)
        try tree.place([c, a, c], in: nil, atListed: 1)
        XCTAssertEqual(tree.listed(in: nil).map(\.id), [c, a, b, folder])
        try tree.place([child, folder, a], in: nil, atListed: 0)
        XCTAssertEqual(tree.listed(in: nil).map(\.id), [folder, a, c, b])
        XCTAssertEqual(tree.listed(in: folder).map(\.id), [child])
        XCTAssertNil(tree.consistencyProblem())
        XCTAssertEqual(try tree.remove([folder, child, b]), 3)
        XCTAssertEqual(tree.listed(in: nil).map(\.id), [a, c])
    }
}
