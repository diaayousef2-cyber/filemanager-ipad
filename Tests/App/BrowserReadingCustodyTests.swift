import Foundation
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// No web traffic or device storage injection. The store models a durable catalog, independent
/// packets, a full disk, and one actor suspension between retrieving a body and its text.
private actor CustodyReadingStore: ReadingStore {
    var disk: ReadingShelf
    var packets: [UUID: ReadingPacket]
    private var rejectWrites = false, rejectCleanup = false, pauseNextBody = false
    private var bodyGate: CheckedContinuation<Void, Never>?
    private(set) var unlinks = 0, textReads = 0
    private(set) var unordered: Set<UUID> = []
    var waiting: Bool { bodyGate != nil }
    init(_ shelf: ReadingShelf, _ packets: [ReadingPacket]) {
        disk = shelf; self.packets = Dictionary(uniqueKeysWithValues: packets.map { ($0.entry.id, $0) })
    }
    func configure(writesFail: Bool = false, cleanupFails: Bool = false, pauseBody: Bool = false) {
        rejectWrites = writesFail; rejectCleanup = cleanupFails; pauseNextBody = pauseBody
    }
    func releaseBody() { bodyGate?.resume(); bodyGate = nil }
    func list() throws -> (data: Data?, damaged: Bool) { (try JSONEncoder().encode(disk), false) }
    func setListAside() throws { throw FMError.invalidData }
    func saveList(_ data: Data) throws {
        if rejectWrites { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        disk = try JSONDecoder().decode(ReadingShelf.self, from: data)
    }
    func pages() -> Set<UUID> { Set(packets.keys) }
    func publish(_ packet: ReadingPacket) { packets[packet.entry.id] = packet }
    func file(_ id: UUID, _ name: String) async throws -> Data {
        guard let data = packets[id]?.files[name] else { throw CocoaError(.fileNoSuchFile) }
        if name == ReadingPacket.bodyFile, pauseNextBody {
            pauseNextBody = false
            await withCheckedContinuation { bodyGate = $0 }
        }
        if name == ReadingPacket.textFile { textReads += 1 }
        return data
    }
    func remove(_ ids: Set<UUID>) throws {
        unlinks += 1
        unordered.formUnion(ids.subtracting(disk.discarded))
        if rejectCleanup { throw CocoaError(.fileWriteNoPermission) }
        for id in ids { packets[id] = nil }
    }
}

@MainActor final class BrowserReadingCustodyTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func packet(_ entry: ReadingEntry, edition: String) throws -> ReadingPacket {
        var entry = entry; entry.kind = .article
        return try ReadingPacket(entry: entry, body: Data(("<p>" + edition + "</p>").utf8),
                                 text: edition, pictures: [], thumbnail: nil)
    }

    private func fixture(discardFirst: Bool = false, cleanupFails: Bool = false) async throws -> (BrowserModel, ReadingList, CustodyReadingStore, [UUID]) {
        var shelf = ReadingShelf(), packets: [ReadingPacket] = []
        for title in ["First", "Second"] {
            let entry = try shelf.add(address: "https://example.invalid/" + title, title: title)
            let page = try packet(entry, edition: title); packets.append(page)
            shelf.update(entry.id) { $0 = page.entry }
        }
        let ids = packets.map(\.entry.id)
        if discardFirst { _ = shelf.remove([ids[0]]) }
        let store = CustodyReadingStore(shelf, packets)
        await store.configure(cleanupFails: cleanupFails)
        let browser = BrowserModel(snapshotURL: folder.appendingPathComponent("Tabs.json"), shield: try BrowserShield.fixture(in: folder))
        let list = ReadingList(model: browser, store: store); browser.readingList = list
        await list.prepare()
        return (browser, list, store, ids)
    }

    func testFailedDeleteCatalogNeverUnlinksTheOnlyOfflinePacketAndRetryIsOrdered() async throws {
        let (browser, list, store, ids) = try await fixture(); defer { browser.tearDown() }
        let id = ids[0]
        await store.configure(writesFail: true)
        list.delete([id]); list.finishDeleting()
        try await wait { list.saveProblem != nil }
        let old = await store.disk, packets = await store.pages(), unlinks = await store.unlinks
        XCTAssertNotNil(old[id], "last good catalog still refers to this article")
        XCTAssertTrue(packets.contains(id)); XCTAssertEqual(unlinks, 0)
        let body = try await store.file(id, ReadingPacket.bodyFile)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "<p>First</p>")
        await store.configure()
        list.retryPendingSave()
        try await wait { !list.shelf.discarded.contains(id) && !list.shelf.entries.contains(where: { $0.id == id }) }
        await list.finishClosing()
        let final = await store.disk, remaining = await store.pages(), unordered = await store.unordered
        XCTAssertNil(final[id]); XCTAssertTrue(final.discarded.isEmpty); XCTAssertEqual(remaining, [ids[1]])
        XCTAssertTrue(unordered.isEmpty, "all unlinks must be backed by a durable tombstone")
    }

    func testReopeningWithUnremovableDiscardStillShowsRemainingPagesAndCanRetry() async throws {
        let (browser, list, store, ids) = try await fixture(discardFirst: true, cleanupFails: true); defer { browser.tearDown() }
        try await wait { list.saveProblem != nil }
        XCTAssertTrue(list.ready); XCTAssertNil(list.problem); XCTAssertNotNil(list.shelf[ids[1]])
        let before = await store.pages(); XCTAssertEqual(before, Set(ids))
        await store.configure()
        list.retryPendingSave()
        try await wait { list.shelf.discarded.isEmpty }
        await list.finishClosing()
        let after = await store.pages(), unordered = await store.unordered
        XCTAssertEqual(after, [ids[1]]); XCTAssertTrue(unordered.isEmpty)
    }

    func testNoOpDeleteDoesNotExpireRealUndo() async throws {
        let (browser, list, store, ids) = try await fixture(); defer { browser.tearDown() }
        list.delete([ids[0]])
        list.delete([UUID()])
        XCTAssertEqual(list.removed.map(\.entry.id), [ids[0]])
        list.undoDelete(); await list.finishClosing()
        let reopened = await store.disk, files = await store.pages(), unlinks = await store.unlinks
        XCTAssertTrue(reopened.discarded.isEmpty); XCTAssertNotNil(reopened[ids[0]])
        XCTAssertEqual(files, Set(ids)); XCTAssertEqual(unlinks, 0)
    }

    func testDelayedOfflineOpenDoesNotReadTextOrShowArticleInAnotherProfile() async throws {
        let (browser, _, store, ids) = try await fixture(); defer { browser.tearDown() }
        await store.configure(pauseBody: true)
        browser.readSaved(ids[0])
        let open = try XCTUnwrap(browser.savedOpening?.task)
        try await wait { await store.waiting }
        let original = browser.selectedTab
        browser.enterIncognito()
        await store.releaseBody(); await open.value
        XCTAssertNil(browser.readerArticles[original]); XCTAssertNil(browser.readerArticles[browser.selectedTab])
        let reads = await store.textReads; XCTAssertEqual(reads, 0); XCTAssertNil(browser.error)
    }

    func testReplacingAnOfflinePacketDuringReadDoesNotMixEditions() async throws {
        let (browser, list, store, ids) = try await fixture(); defer { browser.tearDown() }
        await store.configure(pauseBody: true)
        browser.readSaved(ids[0]); let open = try XCTUnwrap(browser.savedOpening?.task)
        try await wait { await store.waiting }
        try await list.publish(packet(try XCTUnwrap(list.shelf[ids[0]]), edition: "replacement"))
        await store.releaseBody(); await open.value
        let article = try XCTUnwrap(browser.readerArticles[browser.selectedTab])
        XCTAssertEqual(article.html, "<p>replacement</p>"); XCTAssertEqual(article.text, "replacement")
        XCTAssertEqual(browser.tabs.count, 1)
    }

    func testOnlyTheMostRecentExplicitOpenWins() async throws {
        let (browser, _, store, ids) = try await fixture(); defer { browser.tearDown() }
        await store.configure(pauseBody: true)
        browser.readSaved(ids[0]); let first = try XCTUnwrap(browser.savedOpening?.task)
        try await wait { await store.waiting }
        browser.readSaved(ids[1]); let second = try XCTUnwrap(browser.savedOpening?.task)
        await second.value; await store.releaseBody(); await first.value
        XCTAssertEqual(browser.tabs.count, 1); XCTAssertEqual(browser.readerArticles[browser.selectedTab]?.saved, ids[1])
        XCTAssertNil(browser.error)
    }

    func testSavedReaderAllowsItsLocalPresentationNotAutomaticWebNavigation() throws {
        for address in ["about:blank", "about:blank#chapter-2"] {
            XCTAssertTrue(ReaderWebView.Coordinator.allowsPresentation(at: URL(string: address), kind: .other, saved: true))
        }
        let online = try XCTUnwrap(URL(string: "https://example.invalid/article"))
        XCTAssertFalse(ReaderWebView.Coordinator.allowsPresentation(at: online, kind: .other, saved: true))
        XCTAssertTrue(ReaderWebView.Coordinator.allowsPresentation(at: online, kind: .other, saved: false))
    }

    private func wait(_ condition: () async -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { XCTFail("Expected state not reached", line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
