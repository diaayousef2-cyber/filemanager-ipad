import Foundation
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Production BrowserModel and WebKit. No external site, no user's browser data.
@MainActor final class ComprehensiveBrowserJourneyTests: XCTestCase {
    private var root: URL!
    private let base = "http://127.0.0.1:8765/"
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-journey-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDown() async throws { if let root { try FileManager.default.removeItem(at: root) } }
    private func make() throws -> BrowserModel {
        BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
    }
    private func link(_ path: String) throws -> URL { try XCTUnwrap(URL(string: base + path)) }
    private func wait(_ message: String, line: UInt = #line, until body: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(28)
        repeat {
            if body() { return }
            try await Task.sleep(for: .milliseconds(60))
        } while ContinuousClock.now < end
        XCTFail(message, line: line)
        throw CancellationError()
    }
    private func page(_ model: BrowserModel, _ id: UUID, _ path: String, title: String, line: UInt = #line) async throws {
        let expected = try link(path)
        try await wait("Tab \(id) never displayed \(path); actual address \(model.tab(id)?.address ?? "missing")", line: line) {
            guard let view = model.views[id] else { return false }
            return !view.isLoading && view.url == expected && view.title == title && model.tab(id)?.address == expected.absoluteString
        }
    }
    private func openChild(_ model: BrowserModel, _ path: String) throws -> UUID {
        let prior = Set(model.tabs.map(\.id))
        XCTAssertTrue(model.openInNewTab(try link(path), background: true))
        return try XCTUnwrap(model.tabs.first { !prior.contains($0.id) }?.id)
    }

    func testManualNavigationBackForwardAndRestartPlaceNewChildBesideItsCurrentParent() async throws {
        let model = try make(), parent = model.selectedTab
        defer { model.tearDown() }
        model.navigate(base + "browser-controls/first")
        try await page(model, parent, "browser-controls/first", title: "First browser fixture")
        let old = try openChild(model, "browser-platform/image?n=1")
        model.navigate(base + "browser-controls/second")
        try await page(model, parent, "browser-controls/second", title: "Second browser fixture")
        let current = try openChild(model, "browser-platform/image?n=2")
        XCTAssertEqual(model.tabs.map(\.id), [parent, current, old])
        model.goBack()
        try await page(model, parent, "browser-controls/first", title: "First browser fixture")
        let firstAgain = try openChild(model, "browser-platform/image?n=3")
        XCTAssertEqual(model.tabs.map(\.id), [parent, current, old, firstAgain])
        model.goForward()
        try await page(model, parent, "browser-controls/second", title: "Second browser fixture")
        let secondAgain = try openChild(model, "browser-platform/image?n=4")
        XCTAssertEqual(model.tabs.map(\.id), [parent, current, secondAgain, old, firstAgain])
        model.selectTab(old); XCTAssertEqual(model.selectedTab, old)
        model.selectTab(parent)
        model.rememberTabs(); model.save(); model.persistNow(); model.tearDown()
        let again = try make(); defer { again.tearDown() }
        XCTAssertEqual(again.selectedTab, parent)
        XCTAssertEqual(again.tabs.map(\.id), [parent, current, secondAgain, old, firstAgain])
        let fresh = try openChild(again, "browser-platform/image?n=5")
        XCTAssertEqual(again.tabs.map(\.id), [parent, fresh, current, secondAgain, old, firstAgain])
        XCTAssertEqual(again.origins(of: old).map(\.id), [parent], "fresh ordering does not forget an old tab's way back")
    }

    func testMovedNestedBookmarkFolderOpensOnlyItsDirectLinksInReorderedSequenceAfterRestart() throws {
        let model = try make()
        defer { model.tearDown() }
        let shelf = try XCTUnwrap(model.newBookmarkFolder("Trips", in: nil))
        let archive = try XCTUnwrap(model.newBookmarkFolder("Saved", in: nil))
        let list = try XCTUnwrap(model.newBookmarkFolder("Walks", in: shelf))
        let nested = try XCTUnwrap(model.newBookmarkFolder("Side trip", in: list))
        let one = try XCTUnwrap(model.addBookmark(title: "First", address: base + "browser-controls/first", in: list))
        let two = try XCTUnwrap(model.addBookmark(title: "Second", address: base + "browser-controls/second", in: list))
        _ = try XCTUnwrap(model.addBookmark(title: "Nested only", address: base + "browser-platform/article", in: nested))
        func drag(_ id: UUID) -> BookmarkDrag { BookmarkDrag(owner: model.common.token, id: id) }
        XCTAssertTrue(model.dropBookmarks([drag(list)], in: archive, atListed: nil))
        XCTAssertTrue(model.dropBookmarks([drag(two)], in: list, atListed: 0))
        model.editBookmark(one, title: "First stop", address: base + "browser-controls/first", folder: list)
        model.persistNow(); model.tearDown()
        let again = try make(); defer { again.tearDown() }
        XCTAssertEqual(again.bookmarks.path(to: nested).map(\.id), [archive, list, nested])
        XCTAssertTrue(again.bookmarks.listed(in: shelf).isEmpty)
        XCTAssertEqual(again.bookmarks.search("stop").map(\.id), [one])
        let selected = again.selectedTab
        again.openBookmarks(in: list)
        XCTAssertEqual(again.selectedTab, selected)
        XCTAssertEqual(again.tabs.filter { $0.id != selected }.map(\.address), [base + "browser-controls/second", base + "browser-controls/first"])
        XCTAssertEqual(again.tabs.filter { $0.opener == selected }.count, 2)
    }

    func testGroupRemovalWithAndWithoutClosingPreservesPinsAndRestoresSelectedTabOnUndo() throws {
        let model = try make(); defer { model.tearDown() }
        let pin = model.selectedTab; model.setPinned(true, for: pin)
        model.newTab(url: try link("browser-controls/first"))
        let first = model.selectedTab
        model.newTab(url: try link("browser-controls/second"))
        let second = model.selectedTab
        model.newTab(url: try link("browser-platform/article"))
        let keep = model.selectedTab
        var draft = TabGroupDraft(model, members: [first, second]); draft.name = "Morning"
        let group = try model.applyGroup(draft)
        model.deleteGroup(group, closingTabs: false)
        XCTAssertEqual(model.tabs.map(\.id), [pin, first, second, keep])
        XCTAssertNil(model.tab(first)?.group); XCTAssertNil(model.tab(second)?.group)
        XCTAssertTrue(model.recentlyClosedTabs.isEmpty)
        draft = TabGroupDraft(model, members: [first, second]); draft.name = "Evening"
        let next = try model.applyGroup(draft)
        model.selectTab(second); model.deleteGroup(next, closingTabs: true)
        XCTAssertEqual(model.tabs.map(\.id), [pin, keep])
        XCTAssertEqual(Set(model.recentlyClosedTabs.map(\.id)), [first, second])
        model.undoClose()
        XCTAssertEqual(model.tabs.map(\.id), [pin, first, second, keep])
        XCTAssertEqual(model.selectedTab, second)
        XCTAssertEqual(model.tab(pin)?.isPinned, true)
        XCTAssertTrue(model.groups.isEmpty)
        XCTAssertTrue(model.tabs.allSatisfy { $0.group == nil })
    }

    func testReplacingOneSplitPaneAndCollapsingKeepsOtherPageAndSelectedIdentityAfterRestart() throws {
        let model = try make(); defer { model.tearDown() }
        model.newTab(url: try link("browser-controls/first")); let first = model.selectedTab
        model.newTab(url: try link("browser-controls/second")); let second = model.selectedTab
        model.newTab(url: try link("browser-platform/article")); let third = model.selectedTab
        model.selectTab(first); model.openSplit(with: second); model.setSplitShare(0.35, final: true)
        model.focus(second); model.selectTab(third)
        XCTAssertEqual(model.visibleTabs, [first, third]); XCTAssertEqual(model.tab(second)?.address, base + "browser-controls/second")
        model.swapSplit(); XCTAssertEqual(model.visibleTabs, [third, first]); XCTAssertEqual(model.selectedTab, third)
        XCTAssertEqual(try XCTUnwrap(model.split?.share), 0.65, accuracy: 0.0001)
        model.closeSplit(keeping: first)
        XCTAssertEqual(model.visibleTabs, [first])
        let order = model.tabs.map(\.id); model.persistNow(); model.tearDown()
        let again = try make(); defer { again.tearDown() }
        XCTAssertNil(again.split); XCTAssertEqual(again.visibleTabs, [first])
        XCTAssertEqual(again.tabs.map(\.id), order)
        XCTAssertEqual(again.tab(third)?.address, base + "browser-platform/article")
    }

    func testSearchSwitchesToExactTabAcrossSessionsAndStaleMatchLeavesVisiblePageAlone() throws {
        let model = try make(); defer { model.tearDown() }
        let home = model.selectedSession
        model.newTab(url: try link("browser-platform/image?n=111")); let homeImage = model.selectedTab
        model.newSession("Work"); let work = model.selectedSession
        model.newTab(url: try link("browser-platform/image?n=222")); let workImage = model.selectedTab
        let workMatch = try XCTUnwrap(model.findTabs("image 222").first)
        model.switchSession(home)
        let homeMatch = try XCTUnwrap(model.findTabs("image 111").first)
        XCTAssertEqual(homeMatch.tab.id, homeImage); XCTAssertEqual(workMatch.tab.id, workImage)
        XCTAssertTrue(model.open(workMatch)); XCTAssertEqual(model.selectedSession, work); XCTAssertEqual(model.selectedTab, workImage)
        model.closeTab(workImage)
        XCTAssertTrue(model.open(homeMatch)); XCTAssertEqual(model.selectedSession, home)
        XCTAssertFalse(model.open(workMatch)); XCTAssertEqual(model.selectedTab, homeImage); XCTAssertEqual(model.selectedSession, home)
        XCTAssertFalse(model.findTabs("image").contains { $0.tab.id == workImage })
    }

    func testVisitingClearingOneHistoryAndOpeningItsBookmarkRestoresTheActualDocument() async throws {
        let model = try make(); defer { model.tearDown() }
        let tab = model.selectedTab, first = try link("browser-controls/first"), second = try link("browser-controls/second")
        model.navigate(first.absoluteString)
        try await page(model, tab, "browser-controls/first", title: "First browser fixture")
        // The web view can stop loading before didFinish publishes the visit.
        try await wait("First rendered document never appeared in history") {
            model.history.search("first fixture", session: model.selectedSession).map(\.address) == [first.absoluteString]
        }
        let book = try XCTUnwrap(model.addBookmark(title: "Morning read", address: first.absoluteString, in: nil))
        model.navigate(second.absoluteString)
        try await page(model, tab, "browser-controls/second", title: "Second browser fixture")
        try await wait("Second rendered document never appeared in history") {
            model.history.search("second fixture", session: model.selectedSession).map(\.address) == [second.absoluteString]
        }
        let seen = try XCTUnwrap(model.history.search("first fixture", session: model.selectedSession).first)
        model.deleteHistory([seen.id])
        XCTAssertTrue(model.history.search("first fixture", session: model.selectedSession).isEmpty)
        XCTAssertEqual(model.history.search("second fixture", session: model.selectedSession).map(\.address), [second.absoluteString])
        XCTAssertEqual(model.bookmarks.search("morning read").map(\.id), [book])
        XCTAssertTrue(model.openBookmark(first)); let reopened = model.selectedTab
        XCTAssertNotEqual(reopened, tab)
        _ = model.liveWebView(reopened)
        try await page(model, reopened, "browser-controls/first", title: "First browser fixture")
        let view = try XCTUnwrap(model.views[reopened])
        let dom = try await view.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(try XCTUnwrap(dom).contains("Second page"))
        XCTAssertEqual(model.tab(tab)?.address, second.absoluteString)
        try await wait("Reopened bookmark never returned to history") {
            model.history.search("first fixture", session: model.selectedSession).map(\.address) == [first.absoluteString]
        }
        XCTAssertEqual(model.history.search("first fixture", session: model.selectedSession).map(\.address), [first.absoluteString])
    }

    func testPopupManagerEditingAndRemovingSavedRuleRestoresFallbackAcrossNormalRestart() throws {
        let model = try make(); defer { model.tearDown() }
        let opener = try link("browser-controls/first"), destination = try link("browser-shield/first-hop?nonce=one")
        let another = try link("browser-shield/first-hop?nonce=two"), different = try link("browser-platform/image")
        let general = try XCTUnwrap(PopupRule(decision: .allow, openerScope: nil, destination: destination, matchPath: false))
        let precise = try XCTUnwrap(PopupRule(decision: .block, openerScope: .page(host: "127.0.0.1", path: "/browser-controls/first"), destination: destination, matchPath: true))
        XCTAssertTrue(model.setPopupRule(general, temporary: false))
        XCTAssertTrue(model.setPopupRule(precise, temporary: false))
        model.persistNow(); model.tearDown()
        let again = try make(); defer { again.tearDown() }
        XCTAssertEqual(again.popupDecision(opener: opener, destination: another, tab: again.selectedTab), .block)
        XCTAssertEqual(again.popupDecision(opener: opener, destination: different, tab: again.selectedTab), .allow)
        let edit = try XCTUnwrap(PopupRule(decision: .allow, openerScope: .page(host: "127.0.0.1", path: "/browser-controls/first"), destination: destination, matchPath: true))
        XCTAssertTrue(again.setPopupRule(edit, temporary: false))
        XCTAssertEqual(again.preferences.shield.popupRules.rules.count, 2)
        XCTAssertEqual(again.popupDecision(opener: opener, destination: another, tab: again.selectedTab), .allow)
        again.removePopupRule(precise.id, temporary: false)
        XCTAssertEqual(again.preferences.shield.popupRules.rules.map(\.id), [general.id])
        again.removePopupRule(general.id, temporary: false)
        XCTAssertNil(again.popupDecision(opener: opener, destination: another, tab: again.selectedTab))
    }
}
