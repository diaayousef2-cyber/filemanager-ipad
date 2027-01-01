import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// The app's real public ReadingList, offline packets and browser tab model. No fixture server.
@MainActor final class ComprehensiveBrowserOfflineReadingTests: XCTestCase {
    private var root: URL!
    private let base = "http://127.0.0.1:8765/"
    private let start = Date(timeIntervalSince1970: 1_780_000_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("offline-reading-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDown() async throws { if let root { try FileManager.default.removeItem(at: root) } }

    private func article(_ entry: ReadingEntry, words: String, title: String? = nil) throws -> ReadingPacket {
        var rendered = entry
        rendered.kind = .article
        if let title { rendered.title = title }
        return try ReadingPacket(entry: rendered, body: Data(("<p>" + words + "</p>").utf8),
                                 text: words, pictures: [], thumbnail: nil)
    }
    private func browser(_ store: PublicReadingStore) async throws -> (BrowserModel, ReadingList) {
        let model = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        let list = ReadingList(model: model, store: store)
        model.readingList = list
        await list.prepare()
        XCTAssertTrue(list.ready); XCTAssertNil(list.problem)
        return (model, list)
    }
    private func expectSearch(_ query: String, _ ids: Set<UUID>, _ list: ReadingList, line: UInt = #line) async {
        let result = await list.search(query)
        XCTAssertEqual(result, ids, query, line: line)
    }
    private func show(_ entry: UUID, in model: BrowserModel, line: UInt = #line) async throws -> UUID {
        model.readSaved(entry)
        let deadline = ContinuousClock.now + .seconds(12)
        repeat {
            if model.readerArticles[model.selectedTab]?.saved == entry { return model.selectedTab }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        XCTFail("Saved page did not open: \(entry)", line: line); throw CancellationError()
    }

    func testRefreshingSavedEditionUpdatesBodySearchAndPreservesProgressAndReadMarkAfterRestart() async throws {
        let store = PublicReadingStore(root: root.appendingPathComponent("Articles"))
        var shelf = ReadingShelf()
        let first = try shelf.add(address: base + "one", title: "Harbour", date: start)
        let second = try shelf.add(address: base + "two", title: "Hill", date: start.addingTimeInterval(1))
        let previous = try article(first, words: "Collect shellfish at low tide")
        let other = try article(second, words: "The windmill stands on the hill")
        try await store.publish(previous); try await store.publish(other)
        shelf.adopt([previous.entry, other.entry]); shelf.stop(first.id, at: 0.45)
        try await store.saveList(JSONEncoder().encode(shelf))
        let (model, list) = try await browser(store); defer { model.tearDown() }
        await expectSearch("shellfish", [first.id], list)
        await expectSearch("windmill", [second.id], list)
        list.mark([first.id], read: true)
        try await list.publish(try article(first, words: "Follow the ferry at high tide", title: "Harbour update"))
        await expectSearch("shellfish", [], list); await expectSearch("update ferry", [first.id], list)
        let current = try await list.document(first.id) { true }
        XCTAssertEqual(current.0.title, "Harbour update"); XCTAssertEqual(current.0.position, 0.45, accuracy: 0.00001)
        XCTAssertTrue(current.0.read); XCTAssertEqual(current.2, "Follow the ferry at high tide")
        XCTAssertEqual(String(decoding: current.1, as: UTF8.self), "<p>Follow the ferry at high tide</p>")
        await list.finishClosing(); model.tearDown()
        let (again, reopened) = try await browser(store); defer { again.tearDown() }
        XCTAssertEqual(reopened.shelf.entries.map(\.id), [second.id, first.id])
        XCTAssertEqual(reopened.shelf[first.id]?.read, true)
        await expectSearch("shellfish", [], reopened); await expectSearch("update ferry", [first.id], reopened)
        await expectSearch("windmill", [second.id], reopened)
    }

    func testMissingOfflineCopyCanBeReplacedWithoutDeletingItsRowMarkOrOtherPacket() async throws {
        let store = PublicReadingStore(root: root.appendingPathComponent("Articles"))
        var shelf = ReadingShelf()
        let keep = try shelf.add(address: base + "keep", title: "Keep", date: start)
        let missing = try shelf.add(address: base + "lost", title: "Lost", date: start.addingTimeInterval(1))
        let a = try article(keep, words: "usable offline today"), b = try article(missing, words: "old edition")
        try await store.publish(a)
        shelf.adopt([a.entry, b.entry]); shelf.stop(missing.id, at: 0.6)
        try await store.saveList(JSONEncoder().encode(shelf))
        let (model, list) = try await browser(store); defer { model.tearDown() }
        let unavailable = try XCTUnwrap(list.shelf[missing.id])
        XCTAssertFalse(unavailable.saved); XCTAssertNotNil(unavailable.failure)
        XCTAssertEqual(unavailable.position, 0.6, accuracy: 0.00001)
        await expectSearch("usable offline", [keep.id], list)
        await expectSearch("edition", [], list)
        // A completed save of this same entry repairs the missing copy, not a duplicate row.
        try await list.publish(try article(missing, words: "new edition to read"))
        await expectSearch("edition", [missing.id], list)
        XCTAssertNil(list.shelf[missing.id]?.failure)
        XCTAssertEqual(list.shelf.entries.map(\.id), [missing.id, keep.id])
        XCTAssertEqual(list.shelf[missing.id]?.position, unavailable.position)
        let actual = try await list.document(keep.id) { true }
        XCTAssertEqual(actual.2, "usable offline today")
        let disk = try await store.pages(); XCTAssertEqual(disk, [keep.id, missing.id])
    }

    func testTwoDifferentOfflineArticlesCannotBeMistakenForDuplicateBlankTabs() async throws {
        let store = PublicReadingStore(root: root.appendingPathComponent("Articles"))
        var shelf = ReadingShelf()
        let a = try shelf.add(address: base + "first", title: "First article", date: start)
        let b = try shelf.add(address: base + "second", title: "Second article", date: start.addingTimeInterval(1))
        try await store.publish(try article(a, words: "east coast"))
        try await store.publish(try article(b, words: "west coast"))
        let (model, _) = try await browser(store); defer { model.tearDown() }
        let original = model.selectedTab
        let first = try await show(a.id, in: model), second = try await show(b.id, in: model)
        XCTAssertEqual(first, original); XCTAssertNotEqual(first, second)
        XCTAssertEqual(model.tab(first)?.address, "about:blank"); XCTAssertEqual(model.tab(second)?.address, "about:blank")
        model.newTab(); let empty = model.selectedTab
        let before = model.tabs.map(\.id)
        model.closeDuplicateTabs()
        XCTAssertEqual(model.tabs.map(\.id), before)
        let broughtBack = try await show(a.id, in: model)
        XCTAssertEqual(broughtBack, first)
        XCTAssertEqual(model.tabs.map(\.id), before)
        XCTAssertEqual(model.readerArticles[first]?.text, "east coast")
        XCTAssertEqual(model.readerArticles[second]?.text, "west coast")
        model.closeTab(empty)
        XCTAssertEqual(Set(model.tabs.map(\.id)), [first, second])
    }

    func testMultiDeleteUndoAndFinalDeleteAgreeAcrossSearchListAndOfflineStorage() async throws {
        let store = PublicReadingStore(root: root.appendingPathComponent("Articles"))
        var shelf = ReadingShelf()
        let rows = try (1...4).map { n in
            try shelf.add(address: base + "page\(n)", title: "Edition \(n)", date: start.addingTimeInterval(Double(n)))
        }
        for (i, entry) in rows.enumerated() {
            try await store.publish(try article(entry, words: i.isMultiple(of: 2) ? "orange notebook" : "green notebook"))
        }
        let (model, list) = try await browser(store); defer { model.tearDown() }
        let orange: Set<UUID> = [rows[0].id, rows[2].id], green: Set<UUID> = [rows[1].id, rows[3].id]
        let order = list.shelf.entries.map(\.id)
        await expectSearch("orange", orange, list); list.delete(orange)
        await expectSearch("orange", [], list); await expectSearch("green", green, list)
        list.undoDelete()
        XCTAssertEqual(list.shelf.entries.map(\.id), order)
        await expectSearch("orange", orange, list)
        list.delete(orange); list.finishDeleting()
        await list.finishClosing(); model.tearDown()
        let (again, restored) = try await browser(store); defer { again.tearDown() }
        await expectSearch("orange", [], restored); await expectSearch("green", green, restored)
        XCTAssertEqual(Set(restored.shelf.entries.map(\.id)), green)
        // Cleanup of a durable discard may finish asynchronously when reopening.
        let end = ContinuousClock.now + .seconds(8)
        var disk = try await store.pages()
        while disk != green, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(40)); disk = try await store.pages()
        }
        XCTAssertEqual(disk, green)
    }
}
