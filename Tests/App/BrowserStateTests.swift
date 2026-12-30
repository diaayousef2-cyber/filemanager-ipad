import FileManagerCore
import Foundation
import XCTest
import UIKit
@testable import FileManager

/// Suspend *after* the store has published the page, before its caller resumes on the UI actor.
/// This tests the ordering at the real protocol boundary without sleeping or needing a website.
private actor SuspendedReadingStore: ReadingStore {
    var catalog: Data?
    var packets: [UUID: ReadingPacket] = [:]
    var removed: Set<UUID> = []
    private let firstEvent: XCTestExpectation
    private var signalled = false
    private var release: CheckedContinuation<Void, Never>?
    private var released = false
    init(_ shelf: ReadingShelf, firstEvent: XCTestExpectation) throws {
        self.firstEvent = firstEvent; catalog = try JSONEncoder().encode(shelf)
    }
    func signalFirstEvent() {
        guard !signalled else { return }
        signalled = true; firstEvent.fulfill()
    }
    func list() -> (data: Data?, damaged: Bool) { (catalog, false) }
    func saveList(_ data: Data) { catalog = data }
    func setListAside() { catalog = nil }
    func publish(_ packet: ReadingPacket) async throws {
        packets[packet.entry.id] = packet
        signalFirstEvent()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if released { continuation.resume() } else { release = continuation }
        }
    }
    func allowCompletion() { released = true; release?.resume(); release = nil }
    func file(_ id: UUID, _ name: String) throws -> Data {
        guard let bytes = packets[id]?.files[name] else { throw FMError.invalidData }
        return bytes
    }
    func remove(_ ids: Set<UUID>) { removed.formUnion(ids); for id in ids { packets[id] = nil } }
    func pages() -> Set<UUID> { Set(packets.keys) }
}

@MainActor final class BrowserStateTests: XCTestCase {
    func testNativeStartPageDrawDoesNotStartWebKitOrShield() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        defer { model.tearDown() }
        for _ in 0..<4 {
            XCTAssertNil(model.displayedWebView(model.selectedTab))
            model.newTab()
        }
        XCTAssertTrue(model.views.isEmpty); XCTAssertFalse(model.shieldStarted)
        let id = model.selectedTab
        model.loadPage(URL(string: "about:blank")!, in: id) // explicit navigation owns renderer creation
        XCTAssertNotNil(model.views[id]); XCTAssertTrue(model.shieldStarted)
    }

    func testSavedWebsiteDataCountsRealEscapingAndFreesAPurgedProfilesBudget() throws {
        let profile = UUID()
        let values = ["key": String(repeating: "\u{1}", count: 15_500)]
        var data = VaultBrowserWebsiteData()
        let addresses = (0..<7).map { "https://s\($0).example" }
        for address in addresses.prefix(4) {
            XCTAssertTrue(data.update(values, origin: address, profile: profile))
            XCTAssertFalse(data.update(values, origin: address, profile: profile), "a lock checkpoint writes nothing for an unchanged origin")
        }
        XCTAssertFalse(data.update(values, origin: addresses[4], profile: profile))
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(data.storage[profile]).count, VaultBrowserWebsiteData.profileBytes)
        data.storage[profile] = nil; data.storageRemoved(in: profile)
        XCTAssertTrue(data.update(values, origin: addresses[4], profile: profile))
        XCTAssertTrue(data.update([:], origin: addresses[4], profile: profile))
        XCTAssertNil(data.storage[profile])
    }

    func testSnapshotBudgetAcrossWindowsCountsSharpPixelsAndKeepsLookupsPrivate() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 48,height:48), format: format).image { _ in UIColor.blue.setFill(); UIBezierPath(rect: CGRect(x: 0,y: 0,width:48,height:48)).fill() }
        let cg = try XCTUnwrap(sample.cgImage), cost = cg.bytesPerRow * cg.height
        let budget = BrowserSnapshotBudget(bytes: cost * 4, sharpLimit: 2)
        let a = BrowserSnapshotCache(budget: budget), b = BrowserSnapshotCache(budget: budget)
        let old = UUID(), second = UUID(), third = UUID()
        a.keep(sample, for: old); a.store(sample, for: old)
        b.keep(sample, for: second); b.store(sample, for: second)
        XCTAssertNil(b.full(old))
        b.keep(sample, for: third)
        XCTAssertNil(a.sharp(old)); XCTAssertNotNil(a.images[old])
        b.store(sample, for: third)
        XCTAssertNil(a.images[old]); XCTAssertNotNil(b.images[second])
        b.removeAll(); XCTAssertNil(b.sharp(third))
    }

    func testProcessPageBudgetProtectsVisibleTabsAcrossUnrelatedBrowserFamilies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let one = BrowserModel(snapshotURL: root.appendingPathComponent("One.json"), shield: try BrowserShield.fixture(in: root))
        let two = BrowserModel(snapshotURL: root.appendingPathComponent("Two.json"), shield: try BrowserShield.fixture(in: root))
        defer { one.tearDown(); two.tearDown() }
        let budget = BrowserPageBudget(limit: 3)
        var hidden: [UUID] = []
        for model in [one, two] {
            let old = model.selectedTab
            _ = model.currentView
            hidden.append(old)
            budget.touch(model, tab: old)
            model.newTab()
            _ = model.currentView
            budget.touch(model, tab: model.selectedTab)
        }
        await budget.waitUntilIdle()
        XCTAssertEqual(one.views.count + two.views.count, 3)
        XCTAssertNil(one.views[hidden[0]])
        XCTAssertNotNil(two.views[hidden[1]])
        budget.trim(); await budget.waitUntilIdle()
        XCTAssertEqual(Set(one.views.keys), [one.selectedTab])
        XCTAssertEqual(Set(two.views.keys), [two.selectedTab])
    }

    func testRestoredPinsAreFirstAndNeverRemainInAGroup() {
        var regular = BrowserTab(), pin = BrowserTab(), other = BrowserTab()
        regular.title = "First"; pin.title = "Pinned"; other.title = "Second"
        let group = BrowserTabGroup(name: "Read", tint: .blue); pin.pinned = true; pin.group = group.id
        let saved = BrowserSession(name: "Tabs", tabs: [regular, pin, other], selected: UUID(), groups: [group])
        let repaired = BrowserModel.sanitized(saved)
        XCTAssertEqual(repaired.tabs.map(\.id), [pin.id, regular.id, other.id])
        XCTAssertNil(repaired.tabs.first?.group)
        XCTAssertEqual(repaired.selected, pin.id)
    }

    func testCommittedPageDismissesOldPromptsAndAStaleButtonCannotChangeNewPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        defer { model.tearDown() }
        let tab = model.selectedTab, view = model.currentView
        var replies = [Bool]()
        let old = BrowserPrompt(tab: tab, kind: .permission([.camera]), origin: "old.example") { replies.append($0.accepted) }
        model.enqueue(old)
        model.committed(view, tab: tab)
        model.answer(old, BrowserPromptAnswer(accepted: true, blockDialogs: true))
        XCTAssertEqual(replies, [false]); XCTAssertNil(model.prompts[tab]); XCTAssertNil(model.dialogGates[tab])
    }

    func testOpeningBookmarksDoesNotStopAtTwentyOrCountFoldersAsLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        defer { model.tearDown() }
        let target = try XCTUnwrap(model.newBookmarkFolder("Saved", in: nil))
        for i in 0..<24 {
            _ = model.newBookmarkFolder("Folder \(i)", in: target)
            _ = model.addBookmark(title: "Link \(i)", address: "https://example.test/\(i)", in: target)
        }
        let tab = model.selectedTab
        model.openBookmarks(in: target)
        XCTAssertEqual(model.tabs.count, 25)
        XCTAssertEqual(model.selectedTab, tab)
        XCTAssertEqual(Set(model.tabs.map(\.address)).count, 25)
    }

    func testForcedCloseDuringPublishDoesNotDeleteSavedPage() async throws { try await checkClosing(gracefully: false) }
    func testGracefulCloseCommitsPublishedPageAndItsCatalogTogether() async throws { try await checkClosing(gracefully: true) }

    private func checkClosing(gracefully: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        var shelf = ReadingShelf()
        var entry = try shelf.add(address: "https://example.test/post", title: "Post")
        entry.kind = .article
        let firstEvent = XCTestExpectation(description: "Reached the store or ended before publishing")
        let store = try SuspendedReadingStore(shelf, firstEvent: firstEvent), list = ReadingList(model: model, store: store)
        await list.prepare()
        let packet = try ReadingPacket(entry: entry, body: Data("One page.".utf8), text: "One page.", pictures: [], thumbnail: nil)
        let published = XCTestExpectation(description: "Publication finishes after the store releases it")
        let publication = Task {
            defer { published.fulfill() }
            do { try await list.publish(packet) }
            catch { await store.signalFirstEvent(); throw error }
            await store.signalFirstEvent()
        }
        guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 8) == .completed else {
            await store.allowCompletion(); publication.cancel()
            XCTFail("Publishing did not reach the synthetic store or return within 8 seconds."); return
        }
        guard await store.pages().contains(entry.id) else {
            // Completed early (often with the production error): report that result, not
            // a mysterious six-hour timeout waiting on a continuation nobody will resume.
            await store.allowCompletion()
            try await publication.value; XCTFail("Publishing returned without writing the packet."); return
        }
        let finished = gracefully ? XCTestExpectation(description: "Graceful close flushes the catalog") : nil
        let finishing: Task<Void, Never>?
        if gracefully {
            list.beginClosing()
            finishing = Task { await list.finishClosing(); finished?.fulfill() }
        } else {
            list.close(); finishing = nil
        }
        await store.allowCompletion()
        guard await XCTWaiter.fulfillment(of: [published] + [finished].compactMap { $0 }, timeout: 8) == .completed else {
            publication.cancel(); finishing?.cancel()
            XCTFail("Publication or graceful close did not finish after the store was released."); return
        }
        try await publication.value
        await finishing?.value
        let deleted = await store.removed, pages = await store.pages()
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(pages, [entry.id])
        if gracefully {
            let bytes = await store.catalog
            let onDisk = try JSONDecoder().decode(ReadingShelf.self, from: XCTUnwrap(bytes))
            XCTAssertEqual(onDisk[entry.id]?.kind, .article)
        }
        let reopened = ReadingList(model: model, store: store)
        await reopened.prepare()
        XCTAssertEqual(reopened.shelf[entry.id]?.kind, .article)
        await reopened.finishClosing()
    }
}
