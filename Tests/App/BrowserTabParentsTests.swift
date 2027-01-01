import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Which tabs belong to the page a tab shows, with real pages and across everything that happens to tabs.
@MainActor final class BrowserTabParentsTests: XCTestCase {
    private let base = "http://127.0.0.1:8765/browser-platform/image?n="
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }
    private func makeBrowser() throws -> BrowserModel { BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root)) }
    private func url(_ name: String) throws -> URL { try XCTUnwrap(URL(string: "https://" + name + ".example/")) }
    /// A tab out of sight, opened from the open one.
    @discardableResult private func open(_ name: String, in browser: BrowserModel) throws -> UUID {
        let known = Set(browser.tabs.map(\.id))
        XCTAssertTrue(browser.openInNewTab(try url(name), background: true))
        return try XCTUnwrap(browser.tabs.first { !known.contains($0.id) }?.id)
    }
    /// The tabs by the names of their sites, `P` for the parent.
    private func names(_ browser: BrowserModel, _ parent: UUID) -> String {
        browser.tabs.map { $0.id == parent ? "P" : $0.address == "about:blank" ? "-" : String(URL(string: $0.address)?.host?.split(separator: ".").first ?? "?") }.joined(separator: " ")
    }
    private func go(_ browser: BrowserModel, _ tab: UUID, _ number: Int, line: UInt = #line, _ start: () -> Void) async throws {
        start()
        for _ in 0..<500 {
            if let view = browser.views[tab], !view.isLoading, view.backForwardList.currentItem?.url.query == "n=\(number)", browser.tab(tab)?.address.hasSuffix("n=\(number)") == true { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTFail("page \(number) did not come", line: line); throw CancellationError()
    }

    /// Needs the fixture server of `BrowserPlatformTests`.
    func testAnAddressByHandMakesANewParentAndBackTheOldOne() async throws {
        let browser = try makeBrowser(), parent = browser.selectedTab
        browser.newTab(url: try url("x")); browser.selectTab(parent)
        try await go(browser, parent, 1) { browser.navigate(base + "1") }
        try open("a", in: browser); try open("b", in: browser)
        XCTAssertEqual(names(browser, parent), "P a b x")
        // A link on the page changes nothing.
        try await go(browser, parent, 2) { browser.loadPage(URL(string: base + "2")!) }
        try open("c", in: browser); XCTAssertEqual(names(browser, parent), "P a b c x")
        // By hand, also before the page is there.
        browser.navigate(base + "3"); try open("d", in: browser)
        XCTAssertEqual(names(browser, parent), "P d a b c x")
        try await go(browser, parent, 3) {}
        try open("e", in: browser); XCTAssertEqual(names(browser, parent), "P d e a b c x")
        browser.reload(parent); try await go(browser, parent, 3) {}
        try await go(browser, parent, 4) { browser.loadPage(URL(string: base + "4")!, byHand: true) }
        try open("f", in: browser); XCTAssertEqual(names(browser, parent), "P f d e a b c x")
        // Back, each page with its own again.
        try await go(browser, parent, 3) { browser.goBack() }
        try open("g", in: browser); XCTAssertEqual(names(browser, parent), "P f d e g a b c x")
        try await go(browser, parent, 2) { browser.goBack() }
        try await go(browser, parent, 1) { browser.goBack() }
        let last = try open("h", in: browser); XCTAssertEqual(names(browser, parent), "P f d e g a b c h x")
        try await go(browser, parent, 2) { browser.goForward() }
        try await go(browser, parent, 3) { browser.goForward() }
        try open("i", in: browser); XCTAssertEqual(names(browser, parent), "P f d e g i a b c h x")

        // The app ends and starts again: the pages come back, and every tab begins a new group.
        browser.rememberTabs(); browser.save(); browser.persistNow()
        let order = browser.tabs.map(\.id); browser.tearDown()
        let again = try makeBrowser(); defer { again.tearDown() }
        XCTAssertEqual(again.tabs.map(\.id), order)
        try open("j", in: again); XCTAssertEqual(names(again, parent), "P j f d e g i a b c h x", "before its page was even woken")
        _ = again.liveWebView(parent); try await go(again, parent, 3) {}
        try await go(again, parent, 2) { again.goBack() }
        try open("k", in: again); XCTAssertEqual(names(again, parent), "P j k f d e g i a b c h x", "also on its older pages")
        try await go(again, parent, 7) { again.navigate(base + "7") }
        try open("l", in: again); XCTAssertEqual(names(again, parent), "P l j k f d e g i a b c h x")
        // Closing the last of a group leads to the tab they came from.
        again.selectTab(try XCTUnwrap(again.tabs.first { $0.address.contains("k.example") }?.id)); again.closeTab(again.selectedTab)
        XCTAssertEqual(again.selectedTab, parent); XCTAssertNotNil(again.tab(last))
    }

    func testAfterARestartNewTabsStandBesideTheirPageAndTheOldOnesStillLeadBack() throws {
        let browser = try makeBrowser(), parent = browser.selectedTab
        browser.navigate("http://127.0.0.1:9/one"); try open("a", in: browser)
        browser.navigate("http://127.0.0.1:9/two"); try open("b", in: browser)
        XCTAssertEqual(names(browser, parent), "P b a")
        browser.persistNow(); browser.tearDown()
        let again = try makeBrowser(); defer { again.tearDown() }
        XCTAssertEqual(again.origins(of: again.tabs[2].id).map(\.id), [parent], "the older ones still lead back to it")
        _ = again.liveWebView(parent)
        try open("c", in: again); XCTAssertEqual(names(again, parent), "P c b a")
    }

    func testRelationsLastThroughClosingReopeningCopyingAndPinning() throws {
        let browser = try makeBrowser(); defer { browser.tearDown() }
        let parent = browser.selectedTab
        browser.navigate("http://127.0.0.1:9/")
        let first = try open("a", in: browser); try open("b", in: browser)
        browser.newTab(url: try url("x")); browser.selectTab(first)
        let inner = try open("c", in: browser); browser.selectTab(parent)
        XCTAssertEqual(names(browser, parent), "P a c b x")
        // Its page closed: what it opened counts for the page above, and is its own again when it is reopened.
        browser.closeTab(first); XCTAssertEqual(browser.origins(of: inner).map(\.id), [parent])
        try open("d", in: browser); XCTAssertEqual(names(browser, parent), "P c b d x")
        browser.closeTab(parent); XCTAssertTrue(browser.origins(of: inner).isEmpty)
        browser.reopenTab(); XCTAssertEqual(browser.selectedTab, parent); XCTAssertEqual(names(browser, parent), "P c b d x")
        try open("e", in: browser); XCTAssertEqual(names(browser, parent), "P c b d e x")
        browser.reopen(try XCTUnwrap(browser.recentlyClosedTabs.first { $0.id == first })); XCTAssertEqual(browser.origins(of: inner).map(\.id), [first, parent])
        browser.selectTab(parent)
        // A copy is no child, and stands behind them.
        browser.duplicateTab(parent); let copy = browser.selectedTab
        XCTAssertNil(browser.tab(copy)?.opener); XCTAssertEqual(browser.tabs.dropLast().last?.id, copy)
        browser.closeTab(copy); browser.selectTab(parent)
        // Pinned, its tabs come along behind the circles, and back again.
        browser.arrange(try XCTUnwrap(browser.tabs.last?.id), to: 0); XCTAssertTrue(names(browser, parent).hasPrefix("x P"))
        let children = names(browser, parent).dropFirst(4)
        browser.setPinned(true, for: parent); XCTAssertEqual(names(browser, parent), "P " + children + " x")
        try open("f", in: browser); XCTAssertEqual(names(browser, parent), "P " + children + " f x")
        browser.setPinned(false, for: parent); try open("g", in: browser); XCTAssertEqual(names(browser, parent), "P " + children + " f g x")
    }

    func testRelationsLastBetweenWindowsAndIncognitoLeavesNoTrace() throws {
        let lead = try makeBrowser(); defer { lead.tearDown() }
        let peer = BrowserModel(following: lead, window: UUID()); defer { peer.tearDown() }
        let parent = lead.selectedTab
        lead.navigate("http://127.0.0.1:9/")
        let first = try open("a", in: lead), second = try open("b", in: lead)
        lead.newTab(url: try url("x")); lead.selectTab(parent)
        XCTAssertTrue(peer.take(first)); XCTAssertTrue(peer.origins(of: first).isEmpty, "its page is in the other window")
        XCTAssertTrue(lead.take(first)); XCTAssertEqual(lead.origins(of: first).map(\.id), [parent])
        XCTAssertEqual(names(lead, parent), "P b a x", "back among its own"); lead.selectTab(parent)
        // The page itself goes to the other window and its tabs follow.
        XCTAssertTrue(peer.take(parent)); XCTAssertTrue(peer.take(second)); XCTAssertTrue(peer.take(first))
        XCTAssertEqual(names(peer, parent), "P b a"); XCTAssertEqual(peer.origins(of: second).map(\.id), [parent])
        let saved = lead.allSessions[0].tabs
        XCTAssertEqual(saved.first { $0.id == second }?.opener, parent)

        lead.enterIncognito(); lead.navigate("http://127.0.0.1:9/secret"); let hidden = lead.selectedTab, child = try open("secret", in: lead)
        lead.save(); lead.persistNow()
        let written = String(decoding: try Data(contentsOf: root.appendingPathComponent("Browser.json")), as: UTF8.self)
        for id in [hidden, child] { XCTAssertFalse(written.contains(id.uuidString)) }; XCTAssertFalse(written.contains("secret"))
    }
}
