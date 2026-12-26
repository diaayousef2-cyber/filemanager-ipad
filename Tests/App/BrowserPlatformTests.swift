import AVFoundation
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
        browser.persistNow()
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
        browser.persistNow()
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
        browser.persistNow()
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
        browser.persistNow()
    }

    private final class VoiceRecorder: ReaderSpeechOutput {
        var utterances: [AVSpeechUtterance] = []
        var stops = 0
        func speak(_ utterance: AVSpeechUtterance) { utterances.append(utterance) }
        func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool { true }
        func continueSpeaking() -> Bool { true }
        func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { stops += 1; return true }
    }

    func testReaderTextIsBoundedOnceAndLateSpeechCannotStopANewerArticle() async throws {
        let input = String(repeating: "日本語  word\n🙂\u{2003}", count: 35_000)
        let url = try XCTUnwrap(URL(string: "https://fixture.example/article"))
        func article(_ title: String) throws -> ReaderArticle {
            try XCTUnwrap(ReaderArticle(["html":"<p>article</p>", "title":title, "text":input], url:url))
        }
        let a = try article("A"), b = try article("新🙂")
        let text = String(input.prefix(300_000))
        XCTAssertEqual(b.text, text)
        XCTAssertEqual(b.minutes, max(1, text.split(whereSeparator: \.isWhitespace).count / 230))
        XCTAssertEqual(b.translationText, String((b.title + "\n\n" + text).prefix(20_000)))

        let output = VoiceRecorder(), callbackSource = AVSpeechSynthesizer()
        var pending: [CheckedContinuation<Void, Never>] = [], prepared = 0
        let voice = ReaderSpeech(output: output) {
            await withCheckedContinuation { pending.append($0) }
            prepared += 1
        }
        defer { voice.stop(); for gate in pending { gate.resume() } }
        voice.toggle(a)
        try await wait { pending.count == 1 }
        pending.removeFirst().resume()
        try await wait { output.utterances.count == 1 }
        let old = output.utterances[0]
        voice.toggle(b)
        try await wait { pending.count == 1 }
        XCTAssertEqual(output.stops, 1)
        voice.toggle(b) // pause while the audio route is preparing
        voice.speechSynthesizer(callbackSource, didCancel: old)
        voice.speechSynthesizer(callbackSource, didFinish: old)
        voice.stop(article: a.id) // outgoing SwiftUI pane disappears
        pending.removeFirst().resume()
        try await wait { prepared == 2 }
        XCTAssertEqual(voice.speaking, b.id)
        XCTAssertTrue(voice.paused)
        XCTAssertEqual(output.utterances.count, 1)
        voice.toggle(b)
        try await wait { output.utterances.count == 2 }
        XCTAssertFalse(voice.paused)
        voice.speechSynthesizer(callbackSource, didFinish: output.utterances[1])
        try await wait { voice.speaking == nil }
        voice.toggle(a)
        try await wait { pending.count == 1 }
        voice.stop(article: a.id)
        pending.removeFirst().resume()
        try await wait { prepared == 3 }
        XCTAssertEqual(output.utterances.count, 2, "a dismissed Reader cannot start speaking later")
        XCTAssertNil(voice.speaking)
    }

    // MARK: Persistence (B-56)

    func testUrgentBookmarkSavePreemptsHistoryAndColdNoOpDoesNotWrite() async throws {
        let (browser, root) = try makeBrowser()
        defer { browser.tearDown(); try? FileManager.default.removeItem(at: root) }
        browser.save(.history, BrowserModel.aside) // a slow part, scheduled first
        let id = try XCTUnwrap(browser.addBookmark(title: "Keep", address: "https://example.com/", in: nil))
        try await wait { FileManager.default.fileExists(atPath: browser.libraryURL.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: browser.historyURL.path), "a slow timer cannot postpone an unrelated urgent part")

        browser.save(.sessions)
        browser.persistNow()
        let marker = Date(timeIntervalSince1970: 1_300_000_000)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: browser.sessionsURL.path)
        let restored = BrowserModel(snapshotURL: browser.sessionsURL, shield: browser.shield)
        defer { restored.tearDown() }
        XCTAssertEqual(restored.bookmarks.item(id)?.title, "Keep")
        restored.save(.sessions)
        restored.persistNow()
        XCTAssertEqual(try modified(restored.sessionsURL), marker, "loading and re-saving an identical snapshot did not replace the file")
    }

    func testFailedBookmarkWriteRetriesWithoutAnotherInteraction() async throws {
        let (browser, root) = try makeBrowser()
        defer { browser.tearDown(); try? FileManager.default.removeItem(at: root) }
        let library = browser.libraryURL
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try Data([1]).write(to: library.appendingPathComponent("barrier"))
        let id = try XCTUnwrap(browser.addBookmark(title: "Survives", address: "https://example.com/", in: nil))
        browser.persistNow()
        XCTAssertTrue(browser.hasUnsavedChanges)
        XCTAssertNotNil(browser.error)
        try FileManager.default.removeItem(at: library)
        // No second edit, suspend or persistNow: expiry of the bounded retry must recover it.
        try await wait { !browser.hasUnsavedChanges && FileManager.default.fileExists(atPath: library.path) }
        let reopened = BrowserModel(snapshotURL: browser.sessionsURL, shield: browser.shield)
        defer { reopened.tearDown() }
        XCTAssertEqual(reopened.bookmarks.item(id)?.title, "Survives")
    }

    /// Tabs reach the disk by themselves right after what was done, all of one action at once.
    func testTabsAreSavedWhenTheActionEnds() async throws {
        let (browser, root) = try makeBrowser()
        defer { browser.tearDown(); try? FileManager.default.removeItem(at: root) }
        func saved() -> [BrowserTab] { (try? JSONDecoder().decode(SessionsFile.self, from: Data(contentsOf: browser.sessionsURL)))?.sessions.first?.tabs ?? [] }
        for number in 0..<20 { browser.insertTab(BrowserTab(title: "\(number)", address: "https://example.com/\(number)"), select: false) }
        XCTAssertEqual(browser.writing[.sessions] ?? 0, 0, "not once for each tab")
        try await wait { saved().count == browser.tabs.count }
        browser.setPinned(true, for: browser.tabs[5].id)
        try await wait { saved().first?.isPinned == true }
        browser.closeTabs(named: browser.selectedTab, scope: .all)
        try await wait { saved().count == 1 && !browser.hasUnsavedChanges }
        XCTAssertEqual(saved().map(\.id), browser.tabs.map(\.id), "the pinned tab stays")
        // Nothing changed: nothing is written.
        let date = try modified(browser.sessionsURL)
        browser.selectTab(browser.selectedTab)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(try modified(browser.sessionsURL), date)
    }
    /// The size of the file with very many tabs: it is written whole.
    func testFiveHundredTabsAreASmallFile() throws {
        let tabs = (0..<500).map { number in
            BrowserTab(title: "A long enough title of an article in a newspaper - Example News \(number)",
                       address: "https://www.example.com/articles/2026/12/a-long-enough-title-of-an-article-in-a-newspaper?ref=home&id=\(number)", group: UUID(), opener: UUID())
        }
        let session = BrowserSession(name: "Everyday", tabs: tabs)
        XCTAssertLessThan(try BrowserDocument.sessions([session], selected: session.id, removed: []).encoded().count, 400_000)
    }

    func testThreeFilesWrittenOnlyWhenTheirPartChanges() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("Browser.json")
        let history = root.appendingPathComponent("Browser History.json")
        let library = root.appendingPathComponent("Browser Library.json")
        browser.persistNow()
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        XCTAssertTrue(browser.hasUnsavedChanges)
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.path), "history waits (throttled), it is not written per page")
        browser.persistNow()
        let historyDate = try modified(history)
        let libraryDate = try? modified(library)
        XCTAssertNotNil(try? modified(sessions))
        browser.newTab(url: URL(string: base + "article"))
        browser.persistNow()
        XCTAssertEqual(try modified(history), historyDate, "a tab change does not rewrite history")
        XCTAssertEqual(try? modified(library), libraryDate, "nor the library")
        browser.addBookmark(title: "Pic", address: base + "image", in: nil)
        let folder = try XCTUnwrap(browser.newBookmarkFolder("Reading", in: nil))
        browser.addBookmark(title: "Article", address: base + "article", in: folder)
        browser.changeSite("127.0.0.1", privately: false) { $0.zoom = 150 }
        var draft = TabGroupDraft(browser, members: [browser.selectedTab])
        draft.name = "Work"; draft.tint = .teal
        let group = try browser.applyGroup(draft)
        browser.openSplit()
        browser.changePreference(\.paging, to: .off)
        browser.persistNow()
        XCTAssertFalse(browser.hasUnsavedChanges)

        let restored = BrowserModel(snapshotURL: sessions, shield: browser.shield)
        XCTAssertEqual(restored.bookmarks, browser.bookmarks)
        XCTAssertEqual(restored.bookmarks.listed(in: nil).filter { !$0.isFolder }.map(\.title), ["Pic"])
        XCTAssertEqual(restored.bookmarks.children(of: folder).map(\.title), ["Article"])
        XCTAssertEqual(restored.siteSettings["127.0.0.1"]?.zoom, 150)
        XCTAssertEqual(restored.groups.map(\.id), [group])
        XCTAssertEqual(restored.tabs.first { $0.id == browser.selectedTab }?.group, group)
        XCTAssertEqual(restored.split, browser.split)
        XCTAssertEqual(restored.preferences.paging, .off)
        XCTAssertEqual(restored.history.entries.map(\.address), browser.history.entries.map(\.address))

        // Damaged files never stop the browser from opening.
        try Data("{not json".utf8).write(to: library)
        try Data([0xFF, 0x00]).write(to: history)
        let damaged = BrowserModel(snapshotURL: sessions, shield: browser.shield)
        XCTAssertEqual(damaged.tabs.map(\.id), restored.tabs.map(\.id))
        XCTAssertTrue(damaged.history.entries.isEmpty)
        XCTAssertEqual(damaged.bookmarks, BookmarkTree())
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
        browser.persistNow()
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
        browser.changeSite(key) { $0.pullToRefresh = false; $0.paging = .off }
        XCTAssertNil(view.scrollView.refreshControl, "applies to the open page at once")
        XCTAssertEqual(browser.options(for: browser.selectedTab)?.paging, .off)
        browser.persistNow()
        let again = BrowserModel(snapshotURL: browser.sessionsURL, shield: try BrowserShield.fixture(in: root))
        XCTAssertEqual(again.siteSettings[key]?.pullToRefresh, false)
        XCTAssertEqual(again.siteSettings[key]?.paging, .off)
        browser.changePreference(\.pullToRefresh, to: false)
        browser.changeSite(key) { $0.pullToRefresh = true; $0.paging = nil }
        XCTAssertNotNil(view.scrollView.refreshControl, "the website's choice beats the browser's")
        XCTAssertEqual(browser.options(for: browser.selectedTab)?.paging, .overlay)
        browser.persistNow()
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
        browser.persistNow()
    }

    // MARK: Groups, split panes, residency (F-71, F-74, B-55)

    func testGroupsSplitPanesAndResidency() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedTab
        for index in 0..<14 { browser.newTab(url: URL(string: base + "image?n=\(index)")) }
        for tab in browser.tabs { browser.selectTab(tab.id); _ = browser.currentView }
        try await wait { browser.views.count <= browser.residentLimit }
        XCTAssertNotNil(browser.views[browser.selectedTab])

        var draft = TabGroupDraft(browser, members: [first])
        draft.name = "  Research  "; draft.tint = .orange
        let group = try browser.applyGroup(draft)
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
        try await wait { Set(browser.views.keys) == [other] } // Memory pressure keeps only what is on screen.
        XCTAssertTrue(browser.snapshots.images.isEmpty)
        browser.persistNow()
    }

    // MARK: Back and Forward across tabs

    func testBackClosesTabsOpenedFromLinksAndForwardBringsThemBack() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let controls = "http://127.0.0.1:8765/browser-controls/"
        let first = browser.selectedTab
        browser.navigate(controls + "first")
        guard await shown("First browser fixture", browser) else { return }
        XCTAssertFalse(browser.canGoBack(first))
        XCTAssertFalse(browser.canGoForward(first))

        // First → (new tab) Second → Third in the same tab → (new tab) First again.
        browser.openInNewTab(try XCTUnwrap(URL(string: controls + "second")), background: false)
        let second = browser.selectedTab
        guard await shown("Second browser fixture", browser) else { return }
        XCTAssertTrue(browser.canGoBack(second), "Back leads to the tab the link was on")
        browser.navigate(controls + "third")
        guard await shown("Third browser fixture", browser) else { return }
        browser.openInNewTab(try XCTUnwrap(URL(string: controls + "first")), background: false)
        let third = browser.selectedTab
        guard await shown("First browser fixture", browser) else { return }
        XCTAssertEqual(browser.tabs.map(\.id), [first, second, third])
        XCTAssertEqual(browser.origins(of: third).map(\.id), [second, first])

        browser.goBack()
        XCTAssertEqual(browser.tabs.map(\.id), [first, second])
        XCTAssertEqual(browser.selectedTab, second)
        XCTAssertTrue(browser.canGoForward(second))
        browser.goBack()
        guard await shown("Second browser fixture", browser) else { return }
        XCTAssertEqual(browser.tabs.count, 2, "a tab's own pages come first")
        browser.goBack()
        XCTAssertEqual(browser.tabs.map(\.id), [first])
        XCTAssertFalse(browser.canGoBack(first))

        // And all the way forward again, each tab with its own pages.
        browser.goForward()
        XCTAssertEqual(browser.selectedTab, second)
        guard await shown("Second browser fixture", browser) else { return }
        browser.goForward()
        guard await shown("Third browser fixture", browser) else { return }
        XCTAssertEqual(browser.selectedTab, second)
        browser.goForward()
        XCTAssertEqual(browser.selectedTab, third)
        XCTAssertEqual(browser.tabs.map(\.id), [first, second, third])
        XCTAssertFalse(browser.canGoForward(third))
        XCTAssertFalse(browser.canReopenTab, "a tab that is open again is no longer a closed one")

        // Another page opened from here replaces what lay ahead.
        browser.goBack()
        browser.navigate(controls + "second")
        guard await shown("Second browser fixture", browser) else { return }
        XCTAssertFalse(browser.canGoForward(second))
        XCTAssertEqual(browser.recentlyClosedTabs.map(\.id), [third])

        // Closing the tab in between joins its neighbours.
        browser.openInNewTab(try XCTUnwrap(URL(string: controls + "third")), background: false)
        let last = browser.selectedTab
        browser.closeTab(second)
        XCTAssertEqual(browser.selectedTab, last)
        XCTAssertEqual(browser.origins(of: last).map(\.id), [first])
        browser.persistNow()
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
        guard await shown("First browser fixture", browser) else { return }
        browser.navigate(controls + "second")
        guard await shown("Second browser fixture", browser) else { return }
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
        guard await shown("Second browser fixture", browser) else { return }
        XCTAssertTrue(browser.canGoBack(order[0]), "a reopened tab keeps its pages")
        browser.persistNow()
    }

    // MARK: Clearing data (B-86, F-108)

    func testClearBrowsingDataKeepsBookmarks() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        browser.navigate(base + "image")
        try await waitForTitle("Image page", browser)
        browser.addBookmark(title: "Image page", address: base + "image", in: nil)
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
        browser.persistNow()
    }

    func testFirstSiteScriptSeesDarkAndForegroundKeepsDocumentAtFullHeight() async throws {
        let (browser, root) = try makeBrowser()
        defer { browser.persistNow(); try? FileManager.default.removeItem(at: root) }
        let web = browser.currentView
        show(web)
        let controller = try XCTUnwrap(window?.rootViewController)
        let scene = try XCTUnwrap(window?.windowScene)
        let pane = WebPageContainer(frame: controller.view.bounds)
        controller.view.addSubview(pane); pane.show(web); pane.follow(browser.bars, inset: 84)
        pane.setNeedsLayout(); pane.layoutIfNeeded()
        browser.changePreference(\.appearance, to: .dark)
        browser.navigate("http://127.0.0.1:8765/browser-appearance.html")
        try await waitForTitle("Appearance probe", browser)
        let first = try await web.evaluateJavaScript("window.firstTheme")
        let canvas = try await web.evaluateJavaScript("window.firstCanvas")
        XCTAssertEqual(first as? Bool, true)
        XCTAssertEqual(canvas as? String, "rgb(22, 22, 22)", "the first HTML canvas must not be white")
        try await wait {
            (try? await web.evaluateJavaScript("document.documentElement.hasAttribute('data-fm-appearance-ready') && !document.documentElement.hasAttribute('data-fm-dark-page')")) as? Bool == true
        }
        let beforeHeight = try await web.evaluateJavaScript("visualViewport.height")
        _ = try await web.evaluateJavaScript("document.getElementById('draft').value='unsaved'; window.testAlive=1")
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        web.frame.size.height *= 0.5 // the retained surface can still have app-switcher/keyboard geometry
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        pane.setNeedsLayout(); pane.layoutIfNeeded()
        XCTAssertTrue(pane.web === web)
        XCTAssertEqual(web.frame, pane.bounds)
        let originalHeight = try XCTUnwrap(beforeHeight as? Double)
        try await wait { (try? await web.evaluateJavaScript("visualViewport.height")) as? Double ?? 0 >= originalHeight - 2 }
        let survived = try await web.evaluateJavaScript("window.testAlive === 1 && document.getElementById('draft').value === 'unsaved'")
        XCTAssertEqual(survived as? Bool, true, "reloading the page to repair geometry loses user input")

        // A confirmed WebContent exit still recovers; a slow or suspended, but live, JS
        // context must never be mistaken for a crashed one on foreground activation.
        let tab = browser.selectedTab
        let delegate = try XCTUnwrap(browser.delegates[tab])
        delegate.webViewWebContentProcessDidTerminate(web)
        XCTAssertNotNil(delegate.lastCrash)
        try await wait {
            (try? await web.evaluateJavaScript("document.title === 'Appearance probe' && window.testAlive === undefined")) as? Bool == true
        }
        delegate.webViewWebContentProcessDidTerminate(web)
        XCTAssertEqual(browser.pageErrors[tab]?.crashed, true, "a second actual termination cannot start a reload loop")

        // A page nobody looks at that iPadOS ended just sleeps: no error waits for the person's return.
        browser.newTab()
        delegate.webViewWebContentProcessDidTerminate(web)
        try await wait { browser.views[tab] == nil }
        XCTAssertNil(browser.pageErrors[tab])
        browser.selectTab(tab)
        XCTAssertNotNil(browser.liveWebView(tab))
    }

    func testBookmarkDropTargetsAndNestedMovesAreAtomic() throws {
        let (browser, root) = try makeBrowser()
        defer { browser.persistNow(); try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(browser.newBookmarkFolder("Source", in: nil))
        let dest = try XCTUnwrap(browser.newBookmarkFolder("Destination", in: nil))
        let record = try XCTUnwrap(browser.bookmarks.item(source))
        let child = try XCTUnwrap(browser.addBookmark(title: "Child", address: "https://example.org/", in: source))
        XCTAssertEqual(BookmarkShelf.target(row: record, index: 1, fraction: 0.5, searching: false), .inside(source))
        XCTAssertEqual(BookmarkShelf.target(row: record, index: 1, fraction: 0.05, searching: false), .gap(1))
        XCTAssertEqual(BookmarkShelf.target(row: record, index: 1, fraction: 0.96, searching: false), .gap(2))
        XCTAssertNil(BookmarkShelf.target(row: try XCTUnwrap(browser.bookmarks.item(child)), index: 5, fraction: 0.1, searching: true))
        // Bookmarks belong to the library, not to one window: their drags carry the library's mark.
        let drag = BookmarkDrag(owner: browser.common.token, id: source)
        XCTAssertTrue(browser.dropBookmarks([drag], in: dest, atListed: nil))
        let changed = browser.bookmarkRevision
        XCTAssertFalse(browser.dropBookmarks([BookmarkDrag(owner: browser.common.token, id: dest)], in: source, atListed: nil), "no cyclic drop")
        XCTAssertFalse(browser.dropBookmarks([BookmarkDrag(owner: UUID(), id: source)], in: nil, atListed: nil), "no cross-library drag")
        XCTAssertEqual(browser.bookmarkRevision, changed, "rejected drag cannot publish a save")
        XCTAssertEqual(browser.bookmarks.item(child)?.parent, source)
        XCTAssertEqual(browser.bookmarks.path(to: child).map(\.id), [dest, source, child])
    }

    // MARK: Helpers

    private func makeBrowser() throws -> (BrowserModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Public/Downloads"), withIntermediateDirectories: true)
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        return (browser, root)
    }

    /// One window for the whole test; the page shown is swapped inside it, as the browser swaps panes.
    private func show(_ view: WKWebView) {
        if window == nil, let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIViewController()
            window.isHidden = false
            self.window = window
        }
        guard let root = window?.rootViewController?.view, view.superview !== root else { return }
        for child in root.subviews { child.removeFromSuperview() }
        view.frame = root.bounds
        root.addSubview(view)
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

    /// WebKit lets a page of a view outside any window wait: the tab is put on screen, as in the app.
    /// Puts the tab on screen and waits for its page. A plain loop that fails the test instead of throwing.
    private func shown(_ title: String, _ browser: BrowserModel, line: UInt = #line) async -> Bool {
        show(browser.currentView)
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if browser.activeTab.title == title, !browser.currentView.isLoading { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        let view = browser.currentView
        NSLog("FMTEST waiting for %@ at line %d failed: loading %d, %@", title, Int(line), view.isLoading ? 1 : 0, view.url?.absoluteString ?? "none")
        XCTFail("Waiting for “\(title)”: tab \(browser.activeTab.title) at \(browser.activeTab.address), view \(view.url?.absoluteString ?? "none") loading \(view.isLoading), \(browser.tabs.count) tabs", line: line)
        return false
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
