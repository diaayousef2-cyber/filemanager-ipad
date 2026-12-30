import UIKit
import WebKit
import FileManagerCore
import XCTest
@testable import FileManager

@MainActor final class BrowserControlsTests: XCTestCase {
    override func tearDown() { DownloadSettings().save(); super.tearDown() }
    private let controls = "http://127.0.0.1:8765/browser-controls/"
    private let media = "http://127.0.0.1:8765/browser-media/"

    func testStatusBarClearanceAddsOnlyTheMissingInset() {
        XCTAssertEqual(StatusBarClearance.missingTop(requiredTop: 24, viewTop: 0, nativeInset: 0), 24)
        XCTAssertEqual(StatusBarClearance.missingTop(requiredTop: 24, viewTop: 0, nativeInset: 24), 0)
        XCTAssertEqual(StatusBarClearance.missingTop(requiredTop: 24, viewTop: 24, nativeInset: 0), 0)
        XCTAssertEqual(StatusBarClearance.missingTop(requiredTop: 31, viewTop: 4, nativeInset: 12), 15)
    }

    func testDarkAppearanceIsPresentBeforeThePageHeadRuns() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = view
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        browser.setTabOption(\.appearance, to: .dark)
        browser.navigate("http://127.0.0.1:8765/browser-platform/appearance")
        try await waitForPage("Appearance timing", in: browser)
        let firstCanvas = try await view.evaluateJavaScript("window.firstCanvas") as? String
        let firstTheme = try await view.evaluateJavaScript("window.firstTheme") as? Bool
        XCTAssertEqual(firstTheme, true, "The site's first script must see the requested native appearance.")
        XCTAssertEqual(firstCanvas, "rgb(22, 22, 22)", "A light-only page must start on a dark canvas, before the body exists.")
        try await wait {
            (try? await view.evaluateJavaScript("getComputedStyle(document.documentElement).filter")) as? String == "invert(1) hue-rotate(180deg)"
        }
    }

    func testPinnedTabsStayFirstAndSurviveClosingTheOthers() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        for number in 1...4 { browser.newTab(url: URL(string: "https://site\(number).example/"), background: true) }
        let ids = browser.tabs.map(\.id), group = BrowserTabGroup(name: "Group", tint: BrowserTabGroup.Tint.allCases[0])
        browser.sessions[browser.sessionIndex].groups = [group]
        browser.setGroup(group.id, for: ids[2])
        browser.setPinned(true, for: ids[2]); browser.setPinned(true, for: ids[4])
        XCTAssertEqual(browser.pinnedTabs.map(\.id), [ids[2], ids[4]])
        XCTAssertNil(browser.tab(ids[2])?.group, "a pinned tab leaves its group")
        browser.setGroup(group.id, for: ids[2]); XCTAssertNil(browser.tab(ids[2])?.group)
        browser.arrange(ids[4], to: 0)
        XCTAssertEqual(browser.pinnedTabs.map(\.id), [ids[4], ids[2]])
        XCTAssertTrue(browser.moveTab(ids[0], beside: ids[4], after: false))
        XCTAssertEqual(browser.tabs.prefix(2).map(\.id), [ids[4], ids[2]], "nothing moves in before them")
        browser.closeTabs(named: ids[0], scope: .others)
        XCTAssertEqual(Set(browser.tabs.map(\.id)), [ids[0], ids[2], ids[4]])
        browser.closeTab(ids[4]); browser.reopenTab()
        XCTAssertEqual(browser.pinnedTabs.map(\.id), [ids[4], ids[2]], "it comes back pinned")
        browser.setPinned(false, for: ids[4])
        XCTAssertEqual(browser.stripTabs.first?.id, ids[4], "back at the start of the strip")
        // Sessions saved before, and with the new word.
        let old = try JSONDecoder().decode(BrowserTab.self, from: Data(#"{"id":"00000000-0000-0000-0000-000000000001","title":"A","address":"https://a.example/"}"#.utf8))
        XCTAssertFalse(old.isPinned)
        let kept = try JSONDecoder().decode(BrowserTab.self, from: JSONEncoder().encode(try XCTUnwrap(browser.tab(ids[2]))))
        XCTAssertTrue(kept.isPinned)
    }

    func testBackLeavesAPinnedTabAloneAndItsLinksKeepTheirOrder() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedTab
        browser.openInNewTab(try XCTUnwrap(URL(string: "https://a.example/")), background: false)
        let child = browser.selectedTab
        XCTAssertEqual(browser.origin(of: child), first)
        browser.setPinned(true, for: child); browser.setPinned(true, for: first)
        XCTAssertNil(browser.origin(of: child))
        browser.goBack()
        XCTAssertEqual(browser.tabs.map(\.id), [child, first], "Back does not close it")
        for name in ["one", "two", "three"] { browser.openInNewTab(try XCTUnwrap(URL(string: "https://\(name).example/")), background: true) }
        XCTAssertEqual(browser.stripTabs.map(\.title), ["one.example", "two.example", "three.example"])
    }

    func testABookmarkTakesAnEmptyTabElseOneBesideTheOpenPage() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        func url(_ name: String) throws -> URL { try XCTUnwrap(URL(string: "http://127.0.0.1:9/" + name)) }
        browser.newTab(); browser.selectTab(try XCTUnwrap(browser.tabs.first).id)
        let page = browser.selectedTab, last = try XCTUnwrap(browser.tabs.last).id
        XCTAssertTrue(browser.openBookmark(try url("a")))
        XCTAssertEqual(browser.selectedTab, page, "the empty tab is used"); XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertTrue(browser.openBookmark(try url("b")))
        let child = browser.selectedTab
        XCTAssertEqual(browser.tabs.map(\.id), [page, child, last]); XCTAssertEqual(browser.tab(page)?.address, try url("a").absoluteString)
        // What the child opens stays with it; the page's next one comes behind both.
        browser.openInNewTab(try url("c"), background: true)
        browser.selectTab(page); browser.openInNewTab(try url("d"), background: true)
        XCTAssertEqual(browser.tabs.dropLast().map(\.address), try ["a", "b", "c", "d"].map { try url($0).absoluteString })
    }

    /// The private browser's saved website data: one website never costs the sign-ins of the others.
    /// A sign-in is saved soon; what only counts waits.
    func testASignInDiffersFromACounter() throws {
        func cookie(_ name: String, _ value: String, server: Bool = false) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.domain: "example.com", .path: "/", .name: name, .value: value, .expires: Date().addingTimeInterval(9_000)]
            if server { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        let profile = UUID()
        var data = VaultBrowserWebsiteData()
        func set(_ cookies: [HTTPCookie]) { data.cookies[profile] = VaultBrowserWebsiteData.snapshot(cookies) }
        set([try cookie("count", "1")])
        let before = data.marks
        set([try cookie("count", "2")]); XCTAssertEqual(data.marks, before)
        set([try cookie("count", "2"), try cookie("session", "a", server: true)])
        let signedIn = data.marks
        XCTAssertNotEqual(signedIn, before)
        set([try cookie("count", "3"), try cookie("session", "b", server: true)]); XCTAssertNotEqual(data.marks, signedIn, "renewed by the website")
        let stored = data.marks
        XCTAssertTrue(data.update(["token": "1"], origin: "https://example.com", profile: profile)); XCTAssertNotEqual(data.marks, stored)
        let kept = data.marks
        XCTAssertTrue(data.update(["token": "2"], origin: "https://example.com", profile: profile)); XCTAssertEqual(data.marks, kept)
    }
    func testSavedWebsiteDataMakesRoomForNewWebsites() throws {
        func cookie(_ domain: String, _ size: Int) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.domain: domain, .path: "/", .name: "id", .value: String(repeating: "x", count: size), .expires: Date().addingTimeInterval(9_000)]))
        }
        let jar = try (0..<100).map { try cookie(String(format: "site%03d.example", $0), 2_000) } + [try cookie("tall.example", 4_000), try cookie("zebra.example", 10)]
        let kept = VaultBrowserWebsiteData.snapshot(jar, budget: VaultBrowserWebsiteData.cookieBudget(profiles: 1))
        XCTAssertEqual(kept.count, 102)
        let tight = VaultBrowserWebsiteData.snapshot(jar, budget: 128 * 1024).map(\.domain)
        XCTAssertTrue(tight.contains("site000.example")); XCTAssertFalse(tight.contains("tall.example"))
        XCTAssertTrue(tight.contains("zebra.example"), "one that does not fit costs only itself")
        XCTAssertLessThanOrEqual(30 * (VaultBrowserWebsiteData.cookieBudget(profiles: 30) + VaultBrowserWebsiteData.profileBytes), 16 * 1_048_576)

        let profile = UUID()
        var old = VaultBrowserWebsiteData()
        for number in 0..<VaultBrowserWebsiteData.originLimit { XCTAssertTrue(old.update(["k": "v"], origin: "https://s\(number).example", profile: profile)) }
        // The library is opened again.
        var data = try JSONDecoder().decode(VaultBrowserWebsiteData.self, from: JSONEncoder().encode(old))
        XCTAssertTrue(data.update(["token": "1"], origin: "https://new.example", profile: profile, visited: { Set((1..<128).map { "s\($0).example" }) }))
        XCTAssertEqual(data.storage[profile]?.count, VaultBrowserWebsiteData.originLimit)
        XCTAssertNil(data.storage[profile]?["https://s0.example"], "a frame nobody visited goes first")
        XCTAssertFalse(data.update(["big": String(repeating: "x", count: 97 * 1024)], origin: "https://huge.example", profile: profile))
        for number in 0..<4 { XCTAssertTrue(data.update(["k": String(repeating: "\"", count: 40_000)], origin: "https://large\(number).example", profile: profile), "\(number)") }
        XCTAssertNotNil(data.storage[profile]?["https://new.example"], "what was used now stays")
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(XCTUnwrap(data.storage[profile])).count, VaultBrowserWebsiteData.profileBytes + 2_048)
    }

    func testAddressRoutingAndScopedTabOrder() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = browser.preferences
        XCTAssertEqual(defaults.searchEngine, .google)
        XCTAssertEqual(defaults.websiteMode, .desktop)
        let query = "C++ café & videos"
        let search = try XCTUnwrap(defaults.destination(query))
        XCTAssertEqual(search.host, "www.google.com")
        XCTAssertEqual(URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems, [URLQueryItem(name: "q", value: query)])
        XCTAssertEqual(defaults.destination("example.com/watch?x=1")?.absoluteString, "https://example.com/watch?x=1")
        XCTAssertNil(defaults.destination("http://invalid host"))
        XCTAssertNil(defaults.destination("https://"))
        XCTAssertNil(defaults.destination("https://example.com:65536"))
        XCTAssertNil(defaults.destination("javascript: alert(1)"))
        XCTAssertNil(defaults.destination("ftp://example.com/video"))
        XCTAssertNil(defaults.destination("https://name:pass@example.com"))

        var seed: UInt64 = 0xA47B_F0E2
        func draw(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int((seed >> 32) % UInt64(count))
        }
        let alphabet = Array("ab!zxy%+?#:./@ \\日本🔒\n\t")
        for _ in 0..<3000 {
            let input = String((0..<draw(60)).map { _ in alphabet[draw(alphabet.count)] })
            if let url = defaults.destination(input) {
                XCTAssertTrue(["http", "https"].contains(url.scheme ?? ""))
                XCTAssertNotNil(url.host)
                XCTAssertNil(url.user)
                XCTAssertNil(url.password)
            }
        }

        for index in 1...10 { browser.newTab(url: URL(string: "https://example.test/\(index)")) }
        var order = browser.tabs.map(\.id)
        let selected = browser.selectedTab
        for _ in 0..<512 {
            let source = draw(order.count), target = draw(order.count), after = draw(2) == 1
            guard source != target else { continue }
            let id = order[source], sibling = order[target]
            XCTAssertTrue(browser.moveTab(id, beside: sibling, after: after))
            order.remove(at: source)
            order.insert(id, at: try XCTUnwrap(order.firstIndex(of: sibling)) + (after ? 1 : 0))
            XCTAssertEqual(browser.tabs.map(\.id), order)
            XCTAssertEqual(browser.selectedTab, selected)
        }
        let anchor = order[4]
        browser.closeTabs(named: anchor, scope: .left)
        XCTAssertEqual(browser.tabs.map(\.id), Array(order.dropFirst(4)))
        browser.closeTabs(named: anchor, scope: .others)
        XCTAssertEqual(browser.tabs.map(\.id), [anchor])
        browser.closeTabs(named: anchor, scope: .all)
        XCTAssertTrue(browser.usesStartPage)
        XCTAssertEqual(browser.closedBatch?.tabs.count, 5, "one tab needs no offer to undo; the last offer (the five with pages) stays")
        browser.reopenTab()
        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertFalse(browser.usesStartPage)
        browser.changePreference(\.homepage, to: URL(string: "https://example.test/home"))
        browser.newTab()
        XCTAssertEqual(browser.currentPageURL?.path, "/home")
        browser.persistNow()
        let restored = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: browser.shield)
        XCTAssertEqual(restored.tabs, browser.tabs)
        XCTAssertEqual(restored.preferences, browser.preferences)
    }

    func testHistoryOpenReportsAdmissionAndKeepsClosedEntryUntilItCanReopen() throws {
        let (browser, root) = try makeBrowser()
        defer { browser.tearDown(); try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/browser-controls/first"))
        browser.newTab(url: url)
        browser.closeTab(browser.selectedTab)
        let closed = try XCTUnwrap(browser.recentlyClosedTabs.first)
        for _ in 1..<BrowserModel.tabLimit { browser.newTab(background: true) }
        let selected = browser.selectedTab
        XCTAssertFalse(browser.openInNewTab(url, background: false))
        XCTAssertFalse(browser.reopen(closed))
        XCTAssertEqual(browser.selectedTab, selected)
        XCTAssertTrue(browser.recentlyClosedTabs.contains { $0.event == closed.event })
        browser.closeTab(try XCTUnwrap(browser.tabs.last).id)
        XCTAssertTrue(browser.reopen(closed))
        XCTAssertEqual(browser.selectedTab, closed.id)
        XCTAssertFalse(browser.reopen(closed), "A consumed history row must not signal a new navigation.")
        browser.closeTab(closed.id)
        XCTAssertTrue(browser.openInNewTab(url, background: false))
        XCTAssertEqual(browser.activeTab.address, url.absoluteString)
    }

    func testOpeningStaleSearchMatchDoesNotLeaveTheCurrentSession() throws {
        let (browser, root) = try makeBrowser()
        defer { browser.tearDown(); try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedSession, firstTab = browser.selectedTab
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/ordinary-tab-search"))
        browser.newSession("Other")
        let other = browser.selectedSession
        browser.newTab(url: url)
        let stale = try XCTUnwrap(browser.findTabs("ordinary-tab-search").first)
        browser.closeTab(stale.id)
        browser.newTab(url: url)
        let fresh = try XCTUnwrap(browser.findTabs("ordinary-tab-search").first)
        browser.switchSession(first)
        XCTAssertFalse(browser.open(stale))
        XCTAssertEqual(browser.selectedSession, first)
        XCTAssertEqual(browser.selectedTab, firstTab)
        XCTAssertTrue(browser.open(fresh))
        XCTAssertEqual(browser.selectedSession, other)
        XCTAssertEqual(browser.selectedTab, fresh.id)
    }

    func testRecentlyClosedCannotCrossProfilesOrResurrectAfterAHistoryClear() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedSession
        browser.newTab(url: URL(string: "https://example.test/private-path"))
        browser.closeTab(browser.selectedTab)
        let stale = try XCTUnwrap(browser.recentlyClosedTabs.first)
        browser.newSession("Other")
        browser.reopen(stale)
        XCTAssertFalse(browser.tabs.contains { $0.id == stale.id })
        browser.switchSession(first)
        browser.reopen(stale)
        XCTAssertTrue(browser.tabs.contains { $0.id == stale.id })
        browser.closeTab(stale.id)
        browser.reopen(stale) // A second close is a new event, not the old row.
        XCTAssertFalse(browser.tabs.contains { $0.id == stale.id })
        let latest = try XCTUnwrap(browser.recentlyClosedTabs.first)
        browser.clearHistory(since: .distantFuture)
        XCTAssertEqual(browser.recentlyClosedTabs.count, 1)
        browser.clearHistory(since: latest.date)
        XCTAssertFalse(browser.canReopenTab)
        browser.reopen(latest)
        XCTAssertFalse(browser.tabs.contains { $0.id == stale.id })
    }

    func testCloseAllUndoRestoresAllFortyTabsAndNeverConsumesDifferentEmptyTab() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = browser.selectedTab
        browser.newTab(url: URL(string: "https://example.test/0"))
        browser.closeTab(initial)
        for n in 1..<BrowserModel.tabLimit { browser.newTab(url: URL(string: "https://example.test/\(n)")) }
        let original = browser.tabs
        browser.closeTabs(named: browser.selectedTab, scope: .all)
        let firstPlaceholder = browser.selectedTab
        browser.undoClose()
        XCTAssertEqual(browser.tabs, original)
        XCTAssertFalse(browser.tabs.contains { $0.id == firstPlaceholder })
        browser.closeTabs(named: browser.selectedTab, scope: .all)
        browser.closeTab(browser.selectedTab) // User replaced the automatic placeholder.
        let newBlank = browser.selectedTab
        browser.undoClose()
        XCTAssertTrue(browser.tabs.contains { $0.id == newBlank })
        XCTAssertEqual(browser.tabs.count, BrowserModel.tabLimit)
        XCTAssertEqual(browser.recentlyClosedTabs.count, 1)
    }

    func testPartialSiteSettingsAreUsedAndTheSavedOriginalIsKeptBesideTheNewOne() throws {
        let (baseline, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = root.appendingPathComponent("Browser Library.json")
        let source = Data(#"{"sites":{"healthy.org":{"zoom":125},"future.org":{"zoom":"unknown"}}}"#.utf8)
        try source.write(to: saved)
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: baseline.shield)
        XCTAssertEqual(browser.siteSettings["healthy.org"]?.zoom, 125)
        XCTAssertTrue(browser.keptOriginals.contains(.library))
        XCTAssertEqual(try Data(contentsOf: saved), source, "opening it writes nothing")
        browser.changePreference(\.suggestions, to: !browser.preferences.suggestions)
        browser.persistNow()
        let originals = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("Browser Library.original-") }
        XCTAssertEqual(try originals.map { try Data(contentsOf: $0) }, [source], "what could not be read is never lost")
        let again = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: baseline.shield)
        XCTAssertEqual(again.siteSettings["healthy.org"]?.zoom, 125)
        XCTAssertEqual(again.preferences.suggestions, browser.preferences.suggestions, "and saving goes on")
        XCTAssertTrue(again.keptOriginals.isEmpty)
    }

    func testUndoRestoresOriginalOpenerAfterDraggingAChildBeforeItsParent() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = BrowserTab(title: "Parent", address: "https://example.test/parent")
        var child = BrowserTab(title: "Child", address: "https://example.test/child")
        child.opener = parent.id
        var grandchild = BrowserTab(title: "Grandchild", address: "https://example.test/grandchild")
        grandchild.opener = child.id
        browser.insertTab(parent, select: false)
        browser.insertTab(child, select: false)
        browser.insertTab(grandchild, select: false)
        XCTAssertTrue(browser.moveTab(child.id, beside: parent.id, after: false))
        XCTAssertTrue(browser.moveTab(grandchild.id, beside: child.id, after: false))
        let before = browser.tabs
        browser.closeTabs([parent.id, child.id, grandchild.id]); browser.undoClose()
        XCTAssertEqual(browser.tabs, before)
        XCTAssertEqual(browser.origins(of: grandchild.id).map(\.id), [child.id, parent.id])
    }

    func testTranslationFailureRestoresTheVisibleDOMButNotALaterPageEdit() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        browser.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: browser)
        let tab = browser.selectedTab, translator = browser.translator
        let ticket = translator.prepare(tab)
        translator.begin(tab, pair: .init(source: .init(identifier: "es"), target: .init(identifier: "en")))
        browser.connectTranslator()
        let script = "document.body.innerHTML = '<p id=p>primero</p><b id=b>segundo</b><i>tercero</i>';" +
            PageTranslationScript.source + "\nreturn fmTranslate.start(fmTranslate.sample().documentID, owner)"
        let raw = try await view.callAsyncJavaScript(script, arguments: ["owner": ticket.uuidString], in: nil, contentWorld: PageTranslationScript.world)
        let rows = try XCTUnwrap(raw as? [[Any]])
        let items = rows.compactMap { row -> (Int, String)? in
            guard row.count == 2, let id = row[0] as? NSNumber, let text = row[1] as? String else { return nil }
            return (id.intValue, text)
        }
        XCTAssertEqual(items.map { $0.1 }, ["primero", "segundo", "tercero"])
        translator.enqueue(tab, items: Array(items.prefix(2)))
        translator.enqueue(tab, items: Array(items.suffix(1)))
        var batches = 0
        await translator.process { texts in
            batches += 1
            if batches == 1 { return Dictionary(uniqueKeysWithValues: texts.map { ($0.0, "Translated") }) }
            let interim = try await view.evaluateJavaScript("document.getElementById('p').textContent") as? String
            XCTAssertEqual(interim, "Translated")
            _ = try await view.evaluateJavaScript("document.getElementById('b').firstChild.nodeValue='Site update'")
            throw CocoaError(.fileReadUnknown)
        }
        XCTAssertEqual(batches, 2)
        XCTAssertFalse(translator.translating(tab))
        let result = try await view.evaluateJavaScript("Array.from(document.body.children,x=>x.textContent)") as? [String]
        XCTAssertEqual(result, ["primero", "Site update", "tercero"])
    }

    func testWebKitAppendsAnExplicitNextPageWithoutReplacingTheDocument() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = view
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let url = "http://127.0.0.1:8765/browser-platform/paging"
        browser.navigate(url)
        try await waitForPage("Paged results", in: browser)
        let result = try await view.callAsyncJavaScript("return await globalThis.fmNextPage()",
                                                        arguments: [:], in: nil, contentWorld: BrowserPagination.world) as? Bool
        XCTAssertEqual(result, true)
        let titles = try await view.evaluateJavaScript("Array.from(document.querySelectorAll('main h1'), x => x.textContent)") as? [String]
        XCTAssertEqual(titles, ["First page result", "Next page result"])
        XCTAssertEqual(view.url?.absoluteString, url)
        let repeated = try await view.callAsyncJavaScript("return await globalThis.fmNextPage()",
                                                          arguments: [:], in: nil, contentWorld: BrowserPagination.world) as? Bool
        XCTAssertEqual(repeated, false)
    }

    func testVaultProfilesCheckpointAndRestoreCookieAndWebsiteStorage() async throws {
        let (_, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let opening = try await vault.setupSession(passcode: "2468")
        let browser = BrowserModel(vault: vault, state: [:], session: opening, shield: try BrowserShield.fixture(in: root, volatile: true))
        let primary = browser.selectedSession
        let page = browser.currentView
        XCTAssertNil(page.configuration.websiteDataStore.identifier)
        XCTAssertFalse(page.configuration.websiteDataStore.isPersistent)
        browser.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: browser)
        _ = try await page.evaluateJavaScript("localStorage.setItem('library','vault-checkpoint'); true")
        try await setCookie("profile_test", value: "vault-cookie", in: page)
        browser.newSession("Isolated")
        let isolated = browser.selectedSession
        let isolatedPage = browser.currentView
        XCTAssertFalse(isolatedPage.configuration.websiteDataStore === page.configuration.websiteDataStore)
        browser.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: browser)
        let isolatedValue = try await isolatedPage.evaluateJavaScript("localStorage.getItem('library')") as? String
        let isolatedCookie = await cookie("profile_test", in: isolatedPage)
        XCTAssertNil(isolatedValue)
        XCTAssertNil(isolatedCookie)
        browser.enterIncognito()
        let privateProfile = browser.selectedSession
        browser.beginVaultLock()
        await browser.finishVaultLock()
        await vault.lock()

        do {
            _ = try await vault.browserState()
            XCTFail("Locked vault returned browser state")
        } catch FMError.locked {}
        let reopening = try await vault.unlockSession(passcode: "2468")
        let state = try await vault.browserState()
        let backupFolder = root.appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)
        let backup = try await vault.backup(into: backupFolder)
        let copy = VaultStore(root: root.appendingPathComponent("Restore/Index"), keys: MemoryDeviceKeyStore())
        _ = try await copy.restore(from: backup.folder, passcode: "2468")
        let copiedState = try await copy.browserState()
        XCTAssertEqual(copiedState, state)
        await copy.lock()
        XCTAssertTrue(state.values.contains { String(decoding: $0, as: UTF8.self).contains("vault-checkpoint") })
        let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Vault"), includingPropertiesForKeys: nil)
        for file in files where file.lastPathComponent.hasPrefix("browser-") {
            let raw = try Data(contentsOf: file)
            XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("vault-checkpoint"))
        }

        let restored = BrowserModel(vault: vault, state: state, session: reopening, shield: try BrowserShield.fixture(in: root, volatile: true))
        XCTAssertEqual(Set(restored.sessions.map(\.id)), [primary, isolated])
        XCTAssertFalse(restored.sessions.contains { $0.id == privateProfile })
        restored.switchSession(primary)
        let restoredPage = restored.currentView
        try await waitForPage("First browser fixture", in: restored)
        let restoredValue = try await restoredPage.evaluateJavaScript("localStorage.getItem('library')") as? String
        let restoredCookie = await cookie("profile_test", in: restoredPage)
        XCTAssertEqual(restoredValue, "vault-checkpoint")
        XCTAssertEqual(restoredCookie, "vault-cookie")
        // Clearing from *the website* must not be undone by the old restore
        // script, even if another document/tab on the same origin loads next.
        _ = try await restoredPage.evaluateJavaScript("localStorage.clear(); true")
        restored.navigate(controls + "second")
        try await waitForPage("Second browser fixture", in: restored)
        let afterSiteClear = try await restoredPage.evaluateJavaScript("localStorage.getItem('library')") as? String
        XCTAssertNil(afterSiteClear)
        let firstTab = restored.selectedTab
        restored.newTab(); restored.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: restored)
        let inNewTab = try await restored.currentView.evaluateJavaScript("localStorage.getItem('library')") as? String
        XCTAssertNil(inNewTab)
        restored.closeTab(restored.selectedTab); restored.selectTab(firstTab)
        restored.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: restored)
        await restored.clearBrowsingData(profiles: [primary], since: nil, history: false, siteData: true, cache: true)
        try await waitForPage("First browser fixture", in: restored)
        let clearedValue = try await restoredPage.evaluateJavaScript("localStorage.getItem('library')") as? String
        let clearedCookie = await cookie("profile_test", in: restoredPage)
        XCTAssertNil(clearedValue)
        XCTAssertNil(clearedCookie)
        restored.beginVaultLock()
        await restored.finishVaultLock()
    }

    func testErasingOnePrivateOriginPreservesAnotherOpenOriginsNewestEdit() async throws {
        let (_, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let opening = try await vault.setupSession(passcode: "2468")
        let browser = BrowserModel(vault: vault, state: [:], session: opening, shield: try BrowserShield.fixture(in: root, volatile: true))
        let profile = browser.selectedSession
        let keepPage = browser.currentView
        let keep = "http://localhost:8765", erase = "http://127.0.0.1:8765"
        browser.navigate(keep + "/browser-controls/first")
        try await waitForPage("First browser fixture", in: browser)
        _ = try await keepPage.evaluateJavaScript("localStorage.setItem('name','old'); true")
        browser.newTab()
        browser.navigate(erase + "/browser-controls/second")
        try await waitForPage("Second browser fixture", in: browser)
        _ = try await browser.currentView.evaluateJavaScript("localStorage.setItem('delete','yes'); true")
        let records = await browser.websiteRecords(profile)
        let target = try XCTUnwrap(records.first { $0.displayName == "127.0.0.1" })
        await browser.removeWebsiteRecords([target], profile: profile)
        _ = try await keepPage.evaluateJavaScript("localStorage.setItem('name','latest'); true")
        browser.beginVaultLock()
        await browser.finishVaultLock()
        struct Snapshot: Decodable { let storage: [UUID: [String: [String: String]]] }
        let state = try await vault.browserState()
        let data = try XCTUnwrap(state[.websiteData])
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        XCTAssertEqual(snapshot.storage[profile]?[keep]?["name"], "latest")
        XCTAssertNil(snapshot.storage[profile]?[erase]?["delete"])
    }

    func testPaneReplacementAndClosingRemainConsistentDuringRepeatedDrags() throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedTab
        browser.newTab()
        let second = browser.selectedTab
        browser.newTab()
        let third = browser.selectedTab
        browser.selectTab(first)
        XCTAssertTrue(browser.placeTab(second, leading: true))
        XCTAssertEqual(browser.visibleTabs, [second, first])
        browser.focus(first)
        browser.selectTab(third)
        XCTAssertEqual(browser.visibleTabs, [second, third])
        XCTAssertEqual(browser.selectedTab, third)
        XCTAssertTrue(browser.placeTab(third, leading: true))
        XCTAssertEqual(browser.visibleTabs, [third, second])
        let _ = browser.liveWebView(third)
        browser.closeTab(third)
        XCTAssertEqual(browser.visibleTabs, [second])
        XCTAssertNil(browser.liveWebView(third))

        for index in 0..<70 {
            browser.newTab()
            let tab = browser.selectedTab
            XCTAssertTrue(browser.placeTab(second, leading: index.isMultiple(of: 2)))
            let payload = BrowserTabDrag(owner: browser.tabDragToken, session: browser.selectedSession, tab: second, fromAddress: true)
            XCTAssertTrue(browser.returnPane(payload))
            XCTAssertEqual(browser.visibleTabs, [tab])
            browser.closeTab(tab)
            XCTAssertNil(browser.liveWebView(tab))
            XCTAssertFalse(browser.tabs.isEmpty)
        }
    }

    func testPersistentProfilesAndIncognitoSiteDataIsolation() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = browser.selectedSession
        let view = browser.currentView
        XCTAssertEqual(view.configuration.websiteDataStore.identifier, first)
        browser.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: browser)
        _ = try await view.evaluateJavaScript("localStorage.setItem('testProfile','first'); true")
        try await setCookie("profile_test", value: "first", in: view)

        browser.newSession("Second profile")
        let other = browser.selectedSession
        let otherView = browser.currentView
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(otherView.configuration.websiteDataStore.identifier, other)
        let otherCookie = await cookie("profile_test", in: otherView)
        XCTAssertNil(otherCookie)
        browser.navigate(controls + "first")
        try await waitForPage("First browser fixture", in: browser)
        let otherStorage = try await otherView.evaluateJavaScript("localStorage.getItem('testProfile')") as? String
        XCTAssertNil(otherStorage)
        _ = try await otherView.evaluateJavaScript("localStorage.setItem('testProfile','second'); true")

        browser.enterIncognito()
        let privateID = browser.selectedSession
        let privateView = browser.currentView
        XCTAssertFalse(privateView.configuration.websiteDataStore.isPersistent)
        let privateCookie = await cookie("profile_test", in: privateView)
        XCTAssertNil(privateCookie)
        browser.navigate(controls + "second?private-test-marker=123")
        try await waitForPage("Second browser fixture", in: browser)
        let privateStorage = try await privateView.evaluateJavaScript("localStorage.getItem('testProfile')") as? String
        XCTAssertNil(privateStorage)
        try await setCookie("profile_test", value: "temporary", in: privateView)
        XCTAssertTrue(browser.sessionEntries.isEmpty)
        browser.persistNow()
        let snapshot = root.appendingPathComponent("Browser.json")
        for name in ["Browser.json", "Browser History.json", "Browser Library.json"] {
            let file = root.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("private-test-marker"), name)
        }
        let restored = BrowserModel(snapshotURL: snapshot, shield: browser.shield)
        XCTAssertEqual(restored.selectedSession, other)
        XCTAssertFalse(restored.sessions.contains { $0.id == privateID })
        restored.switchSession(first)
        let restoredView = restored.currentView
        let restoredCookie = await cookie("profile_test", in: restoredView)
        XCTAssertEqual(restoredCookie, "first")
        try await waitForPage("First browser fixture", in: restored)
        let restoredStorage = try await restoredView.evaluateJavaScript("localStorage.getItem('testProfile')") as? String
        XCTAssertEqual(restoredStorage, "first")

        browser.deleteSession(privateID)
        browser.enterIncognito()
        XCTAssertNotEqual(browser.selectedSession, privateID)
        let nextPrivateCookie = await cookie("profile_test", in: browser.currentView)
        XCTAssertNil(nextPrivateCookie)
    }

    func testWebKitControlsThemeAdRuleHistoryAndPopupOpener() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = browser.currentView
        print("STEP 1")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = view
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        browser.setTabOption(\.appearance, to: .dark)
        print("STEP 2")
        browser.navigate(controls + "first")
        print("STEP 3")
        try await waitForPage("First browser fixture", in: browser)
        print("STEP 4")
        let dark = try await view.evaluateJavaScript("matchMedia('(prefers-color-scheme: dark)').matches") as? Bool
        XCTAssertEqual(dark, true)
        // This page declares native light/dark support. Inverting that transparent canvas
        // would undo the site's own theme. A genuinely white painted body still needs adaptation.
        print("STEP 5")
        try await wait {
            (try? await view.evaluateJavaScript("document.documentElement.hasAttribute('data-fm-appearance-ready') && getComputedStyle(document.documentElement).filter === 'none'")) as? Bool == true
        }
        _ = try await view.evaluateJavaScript("document.body.style.backgroundColor = '#fff'; true")
        print("STEP 6")
        try await wait {
            (try? await view.evaluateJavaScript("getComputedStyle(document.documentElement).filter.includes('invert(1)')")) as? Bool == true
        }
        print("STEP 7")
        let nativeDark = try await view.callAsyncJavaScript("""
            document.body.style.backgroundColor = '#171717';
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return getComputedStyle(document.documentElement).filter;
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        XCTAssertEqual(nativeDark, "none")
        print("STEP 8")
        let blocked = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('#ad')).display") as? String
        XCTAssertEqual(blocked, "none")
        XCTAssertFalse(browser.shield.installableLists.isEmpty, "rules were installed before the first page loaded")

        browser.setShieldsUp(false, scope: .site("127.0.0.1"))
        browser.setTabOption(\.appearance, to: .light)
        browser.setTabOption(\.websiteMode, to: .mobile)
        browser.setTabOption(\.zoom, to: 150)
        print("STEP 9")
        browser.navigate(controls + "second")
        print("STEP 10")
        try await waitForPage("Second browser fixture", in: browser)
        print("STEP 11")
        let light = try await view.evaluateJavaScript("matchMedia('(prefers-color-scheme: light)').matches") as? Bool
        XCTAssertEqual(light, true)
        print("STEP 12")
        let lightFilter = try await view.evaluateJavaScript("getComputedStyle(document.documentElement).filter") as? String
        XCTAssertEqual(lightFilter, "none")
        print("STEP 13")
        let visible = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('#ad')).display") as? String
        XCTAssertNotEqual(visible, "none")
        XCTAssertEqual(view.pageZoom, 1.5)
        XCTAssertEqual(browser.resolvedOptions.websiteMode, .mobile)

        print("STEP 14")
        browser.navigate(controls + "third")
        print("STEP 15")
        try await waitForPage("Third browser fixture", in: browser)
        print("STEP 16")
        let back = try XCTUnwrap(view.backForwardList.backList.first { $0.url.lastPathComponent == "first" })
        view.go(to: back)
        print("STEP 17")
        try await waitForPage("First browser fixture", in: browser)
        print("STEP 18")
        let forward = try XCTUnwrap(view.backForwardList.forwardList.last { $0.url.lastPathComponent == "third" })
        view.go(to: forward)
        print("STEP 19")
        try await waitForPage("Third browser fixture", in: browser)

        browser.setShieldsUp(true, scope: .site("127.0.0.1"))
        print("STEP 20")
        browser.navigate(controls + "popup-test")
        print("STEP 21")
        try await waitForPage("Popup test", in: browser)
        print("STEP 22")
        try await wait {
            (try? await view.evaluateJavaScript("document.body.dataset.result || ''") as? String) == "blocked"
        }
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertEqual(browser.currentShieldTab?.blocked.first?.reason, .notTapped)
        browser.setPopups(.allow, scope: .site("127.0.0.1"))
        print("STEP 23")
        browser.navigate(controls + "popup-test?allow=1")
        print("STEP 24")
        try await waitForPage("Popup child", in: browser)
        XCTAssertEqual(browser.tabs.count, 2)
        print("STEP 25")
        let hasOpener = try await browser.currentView.evaluateJavaScript("document.body.dataset.opener") as? String
        XCTAssertEqual(hasOpener, "yes")
    }

    /// Each download uses its own profile's cookies; the queue keeps the limit; a finished download
    /// is remembered after a relaunch, and removing it from the list keeps the file.
    func testQueuedDownloadUsesItsOwnProfileAndRestoresReceipt() async throws {
        let (browser, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        browser.downloads = center
        center.cookies = { [weak browser] session in await browser?.cookies(for: session) ?? [] }
        center.change { $0.activeDownloads = 1 }
        let signed = try XCTUnwrap(URL(string: media + "authorize"))
        let referer = try XCTUnwrap(URL(string: media + "player"))
        try await setCookie("test_session", value: "media_allowed", in: browser.currentView)
        let first = try XCTUnwrap(browser.startDownload(signed, page: referer, tab: browser.selectedTab))
        browser.newSession("No sign-in")
        let second = try XCTUnwrap(browser.startDownload(signed, page: referer, tab: browser.selectedTab))
        XCTAssertLessThanOrEqual(center.running.count, 1)
        try await center.settle()
        XCTAssertEqual(center.item(first)?.location, .publicPath("Downloads/signed-video.mp4"))
        XCTAssertEqual(center.item(second)?.state, .expired)
        let relaunched = DownloadCenter.testing(root)
        try await wait { relaunched.items.contains { $0.id == first } }
        XCTAssertEqual(relaunched.item(first)?.state, .completed)
        XCTAssertEqual(relaunched.item(second)?.state, .expired)
        relaunched.remove(first)
        XCTAssertNil(relaunched.item(first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/signed-video.mp4").path))
        center.change { $0.activeDownloads = 3 }
    }

    private func makeBrowser() throws -> (BrowserModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloads = root.appendingPathComponent("Public/Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        return (browser, root)
    }

    private func setCookie(_ name: String, value: String, in view: WKWebView) async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: value, .path: "/", .domain: "127.0.0.1", .expires: Date().addingTimeInterval(3600)]))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { continuation.resume() }
        }
    }

    private func cookie(_ name: String, in view: WKWebView) async -> String? {
        await withCheckedContinuation { continuation in
            view.configuration.websiteDataStore.httpCookieStore.getAllCookies { values in continuation.resume(returning: values.first(where: { $0.name == name })?.value) }
        }
    }

    private func waitForPage(_ title: String, in browser: BrowserModel) async throws {
        try await wait { browser.activeTab.title == title && !browser.currentView.isLoading }
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(35)
        repeat {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw NSError(domain: "BrowserControlsTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Browser did not reach the expected state."])
    }
}
