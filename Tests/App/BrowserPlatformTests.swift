import UIKit
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// A09: JavaScript dialogs, sign-in, app links, load failures, Reader, pull to refresh, image menu,
/// persistence split into three files, website settings, groups, split panes, residency and clearing data.
@MainActor final class BrowserPlatformTests: XCTestCase {
    private let base = "http://127.0.0.1:8765/browser-platform/"
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    // MARK: Dialogs (B-50)

    func testDialogsAreQueuedAnsweredOnceAndBlockable() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let tab = browser.selectedTab
        browser.navigate(base + "dialogs")
        let confirm = try await nextPrompt(browser, tab: tab)
        guard case .confirm(let text) = confirm.kind else { return XCTFail("expected confirm, got \(confirm.kind)") }
        XCTAssertEqual(text, "Proceed?")
        XCTAssertEqual(confirm.origin, "127.0.0.1")
        XCTAssertFalse(confirm.offerBlock)
        browser.answer(confirm, BrowserPromptAnswer(accepted: true))
        XCTAssertTrue(confirm.answered)
        let input = try await nextPrompt(browser, tab: tab, after: confirm.id)
        guard case .text(_, let defaultText) = input.kind else { return XCTFail("expected prompt") }
        XCTAssertEqual(defaultText, "Ada")
        XCTAssertTrue(input.offerBlock, "the second dialog on a page offers blocking")
        browser.answer(input, BrowserPromptAnswer(accepted: true, text: "Grace"))
        let alert = try await nextPrompt(browser, tab: tab, after: input.id)
        browser.answer(alert, BrowserPromptAnswer(accepted: true))
        try await wait { await self.data("done", browser) == "yes" }
        let confirmed = await data("confirm", browser), named = await data("prompt", browser)
        XCTAssertEqual(confirmed, "true")
        XCTAssertEqual(named, "Grace")

        // Blocking: the rest of the page's dialogs return at once.
        browser.navigate(base + "flood")
        let first = try await nextPrompt(browser, tab: tab)
        browser.answer(first, BrowserPromptAnswer(accepted: true))
        let second = try await nextPrompt(browser, tab: tab, after: first.id)
        XCTAssertTrue(second.offerBlock)
        browser.answer(second, BrowserPromptAnswer(blockDialogs: true))
        try await wait { await self.data("count", browser) == "5" }
        XCTAssertNil(browser.prompts[tab])

        // A dialog still open when its tab closes is answered (the page is never left waiting).
        browser.newTab()
        let other = browser.selectedTab
        browser.navigate(base + "dialogs")
        let pending = try await nextPrompt(browser, tab: other)
        browser.closeTab(other)
        XCTAssertTrue(pending.answered)
        XCTAssertNil(browser.prompts[other])
        browser.suspend()
    }

    // MARK: Sign-in (B-51)

    func testBasicAuthenticationAsksThenRemembersInMemory() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let tab = browser.selectedTab
        browser.navigate(base + "auth")
        let wrong = try await nextPrompt(browser, tab: tab)
        guard case .credentials(let realm, let failed, let secure) = wrong.kind else { return XCTFail("expected sign-in") }
        XCTAssertEqual(realm, "Fixture realm")
        XCTAssertFalse(failed)
        XCTAssertFalse(secure, "plain HTTP is pointed out")
        browser.answer(wrong, BrowserPromptAnswer(accepted: true, user: "user", password: "nope"))
        let retry = try await nextPrompt(browser, tab: tab, after: wrong.id)
        guard case .credentials(_, let failedAgain, _) = retry.kind else { return XCTFail("expected a second sign-in") }
        XCTAssertTrue(failedAgain)
        browser.answer(retry, BrowserPromptAnswer(accepted: true, user: "user", password: "secret"))
        try await waitForTitle("Signed in", browser)
        XCTAssertEqual(browser.credentials.count, 1)
        browser.reload()
        try await wait { !browser.currentView.isLoading && browser.activeTab.title == "Signed in" }
        XCTAssertNil(browser.prompts[tab], "the remembered sign-in is reused")
        browser.suspend()
        for name in ["Browser.json", "Browser History.json", "Browser Library.json"] {
            let file = root.appendingPathComponent(name)
            if let text = try? String(contentsOf: file, encoding: .utf8) { XCTAssertFalse(text.contains("secret"), name) }
        }
    }

    // MARK: Links to apps and failures (B-52, B-82)

    func testScriptRedirectsToAppsAndBadAddressesShowNothing() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let tab = browser.selectedTab
        for mode in ["app", "bad"] {
            browser.navigate(base + "links?auto=" + mode)
            try await waitForTitle("Links", browser)
            try await wait { await self.data("tried", browser) == "yes" }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertNil(browser.pageErrors[tab], mode)
            XCTAssertNil(browser.banners[tab], mode)
            XCTAssertNil(browser.prompts[tab], "a page cannot ask to open an app on its own (\(mode))")
            XCTAssertEqual(browser.activeTab.title, "Links")
        }
        XCTAssertGreaterThanOrEqual(browser.shieldTabs[tab]?.stats.redirects ?? 0, 1, "the stopped app jump is counted")

        // A typed address that cannot connect is a page error the person can retry.
        browser.navigate("http://127.0.0.1:8799/")
        try await wait { browser.pageErrors[tab] != nil }
        XCTAssertEqual(browser.pageErrors[tab]?.kind, .cannotConnect)
        XCTAssertFalse(browser.pageErrors[tab]?.canVisitAnyway ?? true)
        browser.suspend()
    }

    // MARK: Reader, overscroll, image menu, fullscreen

    func testReaderPullToRefreshImageProbeAndFullscreen() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let tab = browser.selectedTab
        show(browser.currentView)
        XCTAssertTrue(browser.currentView.configuration.preferences.isElementFullscreenEnabled, "B-53")
        browser.navigate(base + "article")
        try await waitForTitle("Reader fixture", browser)
        try await wait { browser.readerAvailable.contains(tab) }
        XCTAssertNotNil(browser.currentView.scrollView.refreshControl, "pull to refresh on ordinary pages")
        browser.showReader()
        try await wait { browser.readerArticles[tab] != nil }
        let article = try XCTUnwrap(browser.readerArticles[tab])
        XCTAssertEqual(article.title, "The quiet harbour")
        XCTAssertEqual(article.site, "Fixture Daily")
        XCTAssertTrue(article.html.contains("Paragraph 39"))
        for unwanted in ["Advertisement", "Related:", "We use cookies", "<script", "onclick", "javascript:", "Footer links"] {
            XCTAssertFalse(article.html.contains(unwanted), unwanted)
        }
        XCTAssertTrue(article.html.contains("http://127.0.0.1:8765/browser-platform/pixel.png"), "pictures are absolute")
        let page = article.page(style: ReaderStyle())
        XCTAssertTrue(page.contains("Content-Security-Policy"))
        browser.goBack()
        XCTAssertNil(browser.readerArticles[tab], "Back leaves Reader first")

        browser.navigate(base + "overscroll")
        try await waitForTitle("Overscroll", browser)
        try await wait { browser.currentView.scrollView.refreshControl == nil }

        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        _ = try await browser.currentView.evaluateJavaScript("document.getElementById('pic').dispatchEvent(new PointerEvent('pointerdown', {bubbles: true})); true")
        let image = await PageTouch.image(in: browser.currentView)
        XCTAssertEqual(image?.absoluteString, base + "pixel.png")
        let data = try await browser.imageData(try XCTUnwrap(image), tab: tab, page: browser.currentPageURL)
        XCTAssertNotNil(UIImage(data: data))
        browser.suspend()
    }

    // MARK: Persistence (B-56)

    func testThreeFilesWrittenOnlyWhenTheirPartChanges() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("Browser.json")
        let history = root.appendingPathComponent("Browser History.json")
        let library = root.appendingPathComponent("Browser Library.json")
        browser.suspend()
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        XCTAssertTrue(browser.hasUnsavedChanges)
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path), "history waits (throttled), it is not written per page")
        browser.suspend()
        let historyDate = try modified(history)
        let libraryDate = try? modified(library)
        XCTAssertNotNil(try? modified(sessions))
        browser.newTab(url: URL(string: base + "article"))
        browser.suspend()
        XCTAssertEqual(try modified(history), historyDate, "a tab change does not rewrite history")
        XCTAssertEqual(try? modified(library), libraryDate, "nor the library")
        browser.addBookmark(title: "Pic", address: base + "image", in: BookmarkTree.favoritesID)
        let folder = try XCTUnwrap(browser.newBookmarkFolder("Reading", in: nil))
        browser.addBookmark(title: "Article", address: base + "article", in: folder)
        browser.changeSite("127.0.0.1", privately: false) { $0.zoom = 150 }
        let group = try XCTUnwrap(browser.newGroup("Work", tint: .teal, tabs: [browser.selectedTab]))
        browser.openSplit()
        browser.changePreference(\.infinitePaging, to: false)
        browser.suspend()
        XCTAssertFalse(browser.hasUnsavedChanges)

        let restored = BrowserModel(snapshotURL: sessions, shield: browser.shield)
        XCTAssertEqual(restored.bookmarks, browser.bookmarks)
        XCTAssertEqual(restored.bookmarks.favorites.map(\.title), ["Pic"])
        XCTAssertEqual(restored.bookmarks.children(of: folder).map(\.title), ["Article"])
        XCTAssertEqual(restored.siteSettings["127.0.0.1"]?.zoom, 150)
        XCTAssertEqual(restored.groups.map(\.id), [group])
        XCTAssertEqual(restored.tabs.first { $0.id == browser.selectedTab }?.group, group)
        XCTAssertEqual(restored.split, browser.split)
        XCTAssertFalse(restored.preferences.infinitePaging)
        XCTAssertEqual(restored.history.entries.map(\.address), browser.history.entries.map(\.address))

        // Damaged files never stop the browser from opening.
        try Data("{not json".utf8).write(to: library)
        try Data([0xFF, 0x00]).write(to: history)
        let damaged = BrowserModel(snapshotURL: sessions, shield: browser.shield)
        XCTAssertEqual(damaged.tabs.map(\.id), restored.tabs.map(\.id))
        XCTAssertTrue(damaged.history.entries.isEmpty)
        XCTAssertEqual(damaged.bookmarks, BookmarkTree())
    }

    func testOldSingleFileCarriesOverOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID(), tab = UUID()
        let old = """
        {"sessions":[{"id":"\(session)","name":"Everyday","tabs":[{"id":"\(tab)","title":"Example","address":"https://example.com/"}]}],
         "selected":"\(session)",
         "bookmarks":[{"id":"\(UUID())","title":"Newest","address":"https://b.example/","date":0},{"id":"\(UUID())","title":"Oldest","address":"https://a.example/","date":0}],
         "history":[{"id":"\(UUID())","title":"Visited","address":"https://c.example/","date":100,"session":"\(session)"}],
         "preferences":{"searchEngine":"Bing","websiteMode":"Mobile"}}
        """
        try Data(old.utf8).write(to: root.appendingPathComponent("Browser.json"))
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        XCTAssertEqual(browser.tabs.map(\.id), [tab])
        XCTAssertEqual(browser.preferences.searchEngine, .bing)
        XCTAssertEqual(browser.preferences.websiteMode, .mobile)
        XCTAssertEqual(Set(browser.bookmarks.favorites.map(\.title)), ["Newest", "Oldest"])
        XCTAssertEqual(browser.history.entries.map(\.address), ["https://c.example/"])
        browser.suspend()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Browser Library.json").path))
        let again = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: browser.shield)
        XCTAssertEqual(again.bookmarks, browser.bookmarks, "imported once, then read from the library file")
    }

    // MARK: Website settings (F-76)

    func testWebsiteSettingsPrecedenceAndIncognitoMemory() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        let key = try XCTUnwrap(browser.siteKey(for: browser.currentPageURL))
        browser.changeSite(key) { $0.zoom = 150 }
        XCTAssertEqual(view.pageZoom, 1.5, "website zoom applies to its open tabs")
        browser.setTabOption(\.zoom, to: 75)
        XCTAssertEqual(view.pageZoom, 0.75, "a tab choice beats its website")
        XCTAssertEqual(browser.resolvedOptions.origin("zoom"), .tab)
        browser.setTabOptions(nil)
        XCTAssertEqual(view.pageZoom, 1.5)
        browser.zoom(larger: true)
        XCTAssertEqual(browser.siteSettings[key]?.zoom, 175, "⌘+ changes the website’s zoom")
        browser.zoom(reset: true)
        XCTAssertNil(browser.siteSettings[key], "a website back at its defaults leaves the list")

        browser.enterIncognito()
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        browser.changeSite(key) { $0.camera = .deny }
        XCTAssertEqual(browser.incognitoSites[key]?.camera, .deny)
        XCTAssertNil(browser.siteSettings[key], "Incognito choices stay in memory")
        browser.deleteSession(browser.selectedSession)
        XCTAssertTrue(browser.incognitoSites.isEmpty)
        browser.suspend()
    }

    /// The next page and pull to refresh: a browser setting, and a website's own choice over it.
    func testScrollingChoicesPerWebsiteAreRemembered() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        let key = try XCTUnwrap(browser.siteKey(for: browser.currentPageURL))
        XCTAssertNotNil(view.scrollView.refreshControl)
        browser.changeSite(key) { $0.pullToRefresh = false; $0.infinitePaging = false }
        XCTAssertNil(view.scrollView.refreshControl, "applies to the open page at once")
        XCTAssertEqual(browser.options(for: browser.selectedTab)?.infinitePaging, false)
        browser.persistNow()
        let again = BrowserModel(snapshotURL: browser.sessionsURL, shield: try BrowserShield.fixture(in: root))
        XCTAssertEqual(again.siteSettings[key]?.pullToRefresh, false)
        XCTAssertEqual(again.siteSettings[key]?.infinitePaging, false)
        browser.changePreference(\.pullToRefresh, to: false)
        browser.changeSite(key) { $0.pullToRefresh = true; $0.infinitePaging = nil }
        XCTAssertNotNil(view.scrollView.refreshControl, "the website's choice beats the browser's")
        XCTAssertEqual(browser.options(for: browser.selectedTab)?.infinitePaging, true)
        browser.suspend()
    }

    func testGroupingByWebsiteAndClosingDuplicates() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        for address in ["https://a.test/1", "https://b.test/1", "https://a.test/2", "https://c.test/1", "https://b.test/1"] {
            browser.newTab(url: URL(string: address), background: true)
        }
        let selected = browser.selectedTab
        XCTAssertEqual(browser.duplicateTabs.count, 1)
        browser.closeDuplicateTabs()
        XCTAssertEqual(browser.tabs.count, 5)
        browser.newTab(url: URL(string: "https://b.test/2"), background: true)
        browser.groupTabsByWebsite()
        XCTAssertEqual(browser.groups.count, 2)
        XCTAssertEqual(browser.selectedTab, selected)
        for group in browser.groups {
            let places = browser.tabs.indices.filter { browser.tabs[$0].group == group.id }
            XCTAssertEqual(places.count, 2)
            XCTAssertEqual(places[1], places[0] + 1, "tabs of a group stand together")
        }
        browser.groupTabsByWebsite()
        XCTAssertEqual(browser.groups.count, 2, "grouping again changes nothing")
        browser.suspend()
    }

    // MARK: Groups, split panes, residency (F-71, F-74, B-55)

    func testGroupsSplitPanesAndResidency() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedTab
        for index in 0..<14 { browser.newTab(url: URL(string: base + "image?n=\(index)")) }
        for tab in browser.tabs { browser.selectTab(tab.id); _ = browser.currentView }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertLessThanOrEqual(browser.views.count, browser.residentLimit)
        XCTAssertNotNil(browser.views[browser.selectedTab])

        let group = try XCTUnwrap(browser.newGroup("  Research  ", tint: .orange, tabs: [first]))
        XCTAssertEqual(browser.group(group)?.name, "Research")
        browser.setGroup(group, for: browser.tabs[2].id)
        XCTAssertEqual(browser.tabs.count { $0.group == group }, 2)
        browser.deleteGroup(group, closingTabs: false)
        XCTAssertTrue(browser.tabs.allSatisfy { $0.group == nil })

        browser.selectTab(first)
        let other = browser.tabs[3].id
        browser.openSplit(with: other)
        XCTAssertEqual(browser.visibleTabs, [first, other])
        _ = browser.webView(other)
        let replacement = browser.tabs[5].id
        browser.selectTab(replacement)
        XCTAssertEqual(browser.visibleTabs, [replacement, other], "the focused pane shows the chosen tab")
        browser.focus(other)
        XCTAssertEqual(browser.selectedTab, other)
        browser.swapSplit()
        XCTAssertEqual(browser.visibleTabs, [other, replacement])
        browser.closeTab(replacement)
        XCTAssertNil(browser.split, "closing a pane's tab ends the split")
        XCTAssertEqual(browser.selectedTab, other)
        _ = browser.currentView

        browser.trimMemory()
        XCTAssertEqual(Set(browser.views.keys), [other], "memory pressure keeps only what is on screen")
        XCTAssertTrue(browser.snapshots.images.isEmpty)
        browser.suspend()
    }

    // MARK: Back and Forward across tabs

    func testBackClosesTabsOpenedFromLinksAndForwardBringsThemBack() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let controls = "http://127.0.0.1:8765/browser-controls/"
        let first = browser.selectedTab
        browser.navigate(controls + "first")
        try await waitForTitle("First browser fixture", browser)
        XCTAssertFalse(browser.canGoBack(first))
        XCTAssertFalse(browser.canGoForward(first))

        // First → (new tab) Second → Third in the same tab → (new tab) First again.
        browser.openInNewTab(try XCTUnwrap(URL(string: controls + "second")), background: false)
        let second = browser.selectedTab
        try await waitForTitle("Second browser fixture", browser)
        XCTAssertTrue(browser.canGoBack(second), "Back leads to the tab the link was on")
        browser.navigate(controls + "third")
        try await waitForTitle("Third browser fixture", browser)
        browser.openInNewTab(try XCTUnwrap(URL(string: controls + "first")), background: false)
        let third = browser.selectedTab
        try await waitForTitle("First browser fixture", browser)
        XCTAssertEqual(browser.tabs.map(\.id), [first, second, third])
        XCTAssertEqual(browser.origins(of: third).map(\.id), [second, first])

        browser.goBack()
        XCTAssertEqual(browser.tabs.map(\.id), [first, second])
        XCTAssertEqual(browser.selectedTab, second)
        XCTAssertTrue(browser.canGoForward(second))
        browser.goBack()
        try await waitForTitle("Second browser fixture", browser)
        XCTAssertEqual(browser.tabs.count, 2, "a tab's own pages come first")
        browser.goBack()
        XCTAssertEqual(browser.tabs.map(\.id), [first])
        XCTAssertFalse(browser.canGoBack(first))

        // And all the way forward again, each tab with its own pages.
        browser.goForward()
        XCTAssertEqual(browser.selectedTab, second)
        try await waitForTitle("Second browser fixture", browser)
        browser.goForward()
        try await waitForTitle("Third browser fixture", browser)
        XCTAssertEqual(browser.selectedTab, second)
        browser.goForward()
        XCTAssertEqual(browser.selectedTab, third)
        XCTAssertEqual(browser.tabs.map(\.id), [first, second, third])
        XCTAssertFalse(browser.canGoForward(third))
        XCTAssertFalse(browser.canReopenTab, "a tab that is open again is no longer a closed one")

        // Another page opened from here replaces what lay ahead.
        browser.goBack()
        browser.navigate(controls + "second")
        try await waitForTitle("Second browser fixture", browser)
        XCTAssertFalse(browser.canGoForward(second))
        XCTAssertEqual(browser.recentlyClosedTabs.map(\.id), [third])

        // Closing the tab in between joins its neighbours.
        browser.openInNewTab(try XCTUnwrap(URL(string: controls + "third")), background: false)
        let last = browser.selectedTab
        browser.closeTab(second)
        XCTAssertEqual(browser.selectedTab, last)
        XCTAssertEqual(browser.origins(of: last).map(\.id), [first])
        browser.suspend()
        let restored = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: browser.shield)
        XCTAssertEqual(restored.origins(of: last).map(\.id), [first], "the chain survives a relaunch")
        browser.closeTab(last)
        XCTAssertEqual(browser.selectedTab, first, "closing a tab shows the page it came from")
    }

    func testClosedTabsReturnInTheirPlacesWithTheirHistory() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let controls = "http://127.0.0.1:8765/browser-controls/"
        browser.navigate(controls + "first")
        try await waitForTitle("First browser fixture", browser)
        browser.navigate(controls + "second")
        try await waitForTitle("Second browser fixture", browser)
        for index in 0..<4 { browser.newTab(url: URL(string: base + "image?n=\(index)")) }
        let order = browser.tabs.map(\.id), selected = browser.selectedTab
        browser.closeTabs(named: order[2], scope: .others)
        XCTAssertEqual(browser.closedBatch?.tabs.count, 4)
        XCTAssertEqual(browser.recentlyClosedTabs.count, 4)
        browser.undoClose()
        XCTAssertEqual(browser.tabs.map(\.id), order)
        XCTAssertEqual(browser.selectedTab, selected)
        browser.closeTabs(named: order[2], scope: .all)
        XCTAssertTrue(browser.usesStartPage)
        browser.undoClose()
        XCTAssertEqual(browser.tabs.map(\.id), order, "the empty tab that stood in is gone")
        browser.closeTab(order[0])
        browser.reopenTab()
        XCTAssertEqual(browser.selectedTab, order[0])
        XCTAssertEqual(browser.tabs.map(\.id), order)
        _ = browser.currentView
        try await waitForTitle("Second browser fixture", browser)
        XCTAssertTrue(browser.canGoBack(order[0]), "a reopened tab keeps its pages")
        browser.suspend()
    }

    // MARK: Clearing data (B-86, F-108)

    func testClearBrowsingDataKeepsBookmarks() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        browser.addBookmark(title: "Image page", address: base + "image", in: BookmarkTree.favoritesID)
        XCTAssertNotNil(browser.bookmark(for: browser.selectedTab))
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "clear_me", .value: "1", .path: "/", .domain: "127.0.0.1", .expires: Date().addingTimeInterval(3600)]))
        await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        XCTAssertFalse(browser.sessionEntries.isEmpty)
        await browser.clearBrowsingData(profiles: [browser.selectedSession], since: nil, history: true, siteData: true, cache: true)
        let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertFalse(cookies.contains { $0.name == "clear_me" })
        XCTAssertTrue(browser.sessionEntries.isEmpty)
        let saved = try XCTUnwrap(browser.bookmark(for: browser.selectedTab), "bookmarks are never cleared")
        browser.deleteBookmark(saved.id)
        XCTAssertNil(browser.bookmark(for: browser.selectedTab))
        browser.suspend()
    }

    // MARK: Helpers

    private func makeBrowser() throws -> (BrowserModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Library/Downloads"), withIntermediateDirectories: true)
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        return (browser, root)
    }

    private func show(_ view: WKWebView) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = view
        window.rootViewController = controller
        window.isHidden = false
        self.window = window
    }

    private func modified(_ url: URL) throws -> Date {
        guard let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { throw CocoaError(.fileReadUnknown) }
        return date
    }

    private func nextPrompt(_ browser: BrowserModel, tab: UUID, after previous: UUID? = nil) async throws -> BrowserPrompt {
        var found: BrowserPrompt?
        try await wait {
            found = browser.prompts[tab]?.first { $0.id != previous }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func data(_ key: String, _ browser: BrowserModel) async -> String? {
        try? await browser.currentView.evaluateJavaScript("document.body && document.body.dataset['\(key)'] || ''") as? String
    }

    private func waitForTitle(_ title: String, _ browser: BrowserModel, line: UInt = #line) async throws {
        try await wait(line: line) { browser.activeTab.title == title && !browser.currentView.isLoading }
    }

    private func wait(line: UInt = #line, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        repeat {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        XCTFail("Browser did not reach the expected state (wait at line \(line)).", line: line)
        throw CancellationError()
    }
}
