import UIKit
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// The shield against the loopback fixture (Tests/Fixtures/server.py, /browser-shield/): network, cosmetic,
/// scriptlet and procedural rules from a test list; pop-up, redirect, reload and frame guards without taps;
/// autoplay ads; whole-page blocks; per-site settings; and the bundled lists compiled by WebKit.
@MainActor final class BrowserShieldTests: XCTestCase {
    private let fixture = "http://127.0.0.1:8765/browser-shield/"

    func testListsScriptletsProceduralFiltersAndCounts() async throws {
        let (browser, root, window) = try makeBrowser()
        defer { cleanUp(browser, root, window) }
        try await waitForShield(browser)
        browser.navigate(fixture + "page")
        try await waitForPage("Shield fixture", in: browser)
        let view = browser.currentView
        try await wait { (try? await view.evaluateJavaScript("getComputedStyle(document.querySelector('#sponsored')).display") as? String) == "none" }
        let state = try await view.evaluateJavaScript("""
            JSON.stringify({
              cosmetic: getComputedStyle(document.querySelector('#cosmetic')).display,
              script: window.adScriptLoaded === true,
              wall: document.getElementById('wall').hidden,
              detected: window.adblockDetected,
              normal: getComputedStyle(document.querySelector('#normal')).display
            })
            """) as? String
        let values = try XCTUnwrap(state.flatMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
        XCTAssertEqual(values["cosmetic"] as? String, "none", "element hiding from the list")
        XCTAssertEqual(values["script"] as? Bool, false, "network rule blocked the ad script")
        XCTAssertEqual(values["wall"] as? Bool, true, "set-constant scriptlet kept the anti-adblock wall away")
        XCTAssertEqual(values["detected"] as? Bool, false)
        XCTAssertNotEqual(values["normal"] as? String, "none", "procedural filter hides only matching stories")
        try await wait { browser.currentShieldStats.hidden >= 1 }
        // Generic class selectors are applied from the names the page reports, including later content.
        try await wait { (try? await view.evaluateJavaScript("getComputedStyle(document.querySelector('#lazy')).display") as? String) == "none" }
        try await wait { (try? await view.evaluateJavaScript("document.querySelector('#late') ? getComputedStyle(document.querySelector('#late')).display : ''") as? String) == "none" }
        // WebKit reports blocked loads through its rule-list callback.
        try await wait { browser.currentShieldStats.requests >= 1 }

        // Shields down for the site: everything loads again.
        browser.setShieldsUp(false, scope: .site("127.0.0.1"))
        try await wait { (try? await view.evaluateJavaScript("window.adScriptLoaded === true") as? Bool) == true }
        let visible = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('#cosmetic')).display") as? String
        XCTAssertNotEqual(visible, "none")
        // Page scripts follow the site setting too: no scriptlets, procedural or on-demand hiding.
        let detected = try await view.evaluateJavaScript("window.adblockDetected") as? Bool
        XCTAssertEqual(detected, true)
        let sponsored = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('#sponsored')).display") as? String
        XCTAssertNotEqual(sponsored, "none")
        try await Task.sleep(for: .milliseconds(500))
        let lazy = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('#lazy')).display") as? String
        XCTAssertNotEqual(lazy, "none")
        browser.setShieldsUp(true, scope: .site("127.0.0.1"))
        try await wait { (try? await view.evaluateJavaScript("getComputedStyle(document.querySelector('#cosmetic')).display") as? String) == "none" }

        // A page a list blocks as a whole shows the shield page; Open Anyway loads it with the
        // host's request lists off, leaving the rest of the site and the other shields alone.
        browser.navigate(fixture + "malware")
        try await wait { browser.blockedPages[browser.selectedTab]?.lastPathComponent == "malware" }
        browser.openBlockedPage()
        try await waitForPage("Malware page", in: browser)
        let opened = browser.scopeSettings(.host("127.0.0.1"), privately: false)
        XCTAssertEqual(opened.malware, false); XCTAssertEqual(opened.ads, false); XCTAssertEqual(opened.trackers, false)
        XCTAssertNil(opened.shields)
        XCTAssertNil(browser.scopeSettings(.site("127.0.0.1"), privately: false).shields)
    }

    func testPopupsRedirectsReloadsAndFramesNeedATap() async throws {
        let (browser, root, window) = try makeBrowser()
        defer { cleanUp(browser, root, window) }
        try await waitForShield(browser)

        browser.navigate(fixture + "page?mode=auto")
        try await waitForPage("Shield fixture", in: browser)
        let view = browser.currentView
        try await wait { (try? await view.evaluateJavaScript("document.body.dataset.popup || ''") as? String) == "blocked" }
        XCTAssertEqual(browser.tabs.count, 1)
        try await wait { browser.currentShieldStats.popups == 1 }
        guard case .popups(1, "127.0.0.1", let last)? = browser.shieldNotices[browser.selectedTab]?.kind else { return XCTFail("pop-up banner") }
        XCTAssertEqual(last?.host, "localhost")
        XCTAssertEqual(browser.currentShieldTab?.blocked.first?.reason, .notTapped)

        // Pop-up then reload (a pop-under trick): the reload is stopped and the page keeps its state.
        browser.navigate(fixture + "page?mode=reload")
        try await waitForPage("Shield fixture", in: browser)
        let loads = try await view.evaluateJavaScript("document.body.dataset.loads") as? String
        try await wait { browser.currentShieldStats.redirects >= 1 }
        try await Task.sleep(for: .milliseconds(700))
        let after = try await view.evaluateJavaScript("document.body.dataset.loads") as? String
        XCTAssertEqual(after, loads, "the page was not reloaded")
        XCTAssertEqual(browser.tabs.count, 1)

        // A cross-site frame may not move the page without a tap.
        browser.navigate(fixture + "page?mode=iframe")
        try await waitForPage("Shield fixture", in: browser)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(browser.activeTab.title, "Shield fixture")
        XCTAssertEqual(browser.currentView.url?.host, "127.0.0.1")

        // Allowing pop-ups for the site lets the same page open its window, in front.
        browser.setPopups(.allow, scope: .site("127.0.0.1"))
        browser.navigate(fixture + "page?mode=auto&again=1")
        try await waitForPage("Ad page", in: browser)
        XCTAssertEqual(browser.tabs.count, 2)
    }

    func testInspectBlockedPopupKeepsFirstAddressThroughRedirectsAndBlankWindow() async throws {
        let (browser, root, window) = try makeBrowser()
        defer { cleanUp(browser, root, window) }
        try await waitForShield(browser)
        let opener = browser.selectedTab
        let page = try XCTUnwrap(URL(string: fixture + "page"))
        browser.setPopups(.block, scope: .site("127.0.0.1"))
        browser.navigate(page.absoluteString)
        try await waitForPage("Shield fixture", in: browser)
        let openingView = browser.currentView

        _ = try await openingView.evaluateJavaScript("!!window.open('/browser-shield/first-hop?nonce=1')")
        let blocked = try XCTUnwrap(browser.currentShieldTab?.blocked.first)
        XCTAssertEqual(blocked.source, page)
        XCTAssertEqual(blocked.url?.lastPathComponent, "first-hop")
        browser.openBlockedPopup(blocked)
        _ = browser.currentView // mount the tab that was opened by hand
        try await waitForPage("Ad landing", in: browser)
        XCTAssertEqual(browser.currentPageURL?.lastPathComponent, "landing")
        let origin = try XCTUnwrap(browser.popupOrigin(browser.selectedTab))
        XCTAssertEqual(origin.source, page)
        XCTAssertEqual(origin.initial, blocked.url)
        XCTAssertFalse(browser.auxiliaryTabs.contains(browser.selectedTab), "opening once does not grant the site a window handle")

        let child = browser.selectedTab
        browser.goBack(toTab: opener)
        XCTAssertEqual(browser.selectedTab, opener)
        browser.goForward(opener)
        XCTAssertEqual(browser.selectedTab, child)
        XCTAssertEqual(browser.popupOrigin(child)?.initial.path, origin.initial.path)
        browser.closeTab(child); browser.reopenTab()
        XCTAssertEqual(browser.selectedTab, child)
        let reopened = try XCTUnwrap(browser.popupOrigin(child))
        XCTAssertEqual(reopened.source, page); XCTAssertEqual(reopened.initial.path, origin.initial.path)
        XCTAssertNil(reopened.initial.query, "do not retain transient redirect tokens in saved attribution")
        XCTAssertFalse(browser.auxiliaryTabs.contains(child))
        browser.persistNow()
        let restored = BrowserModel(snapshotURL: browser.sessionsURL, shield: browser.shield)
        XCTAssertEqual(restored.popupOrigin(child)?.initial.path, origin.initial.path)
        XCTAssertFalse(restored.auxiliaryTabs.contains(child))
        restored.tearDown()

        let rule = try XCTUnwrap(PopupRule(decision: .block, openerScope: .host("127.0.0.1"), destination: origin.initial, matchPath: true))
        XCTAssertTrue(browser.setPopupRule(rule, temporary: false))
        browser.selectTab(opener)
        browser.setPopups(.allow, scope: .site("127.0.0.1"))
        try await waitForPage("Shield fixture", in: browser)
        // Even though the website may open windows, a blank shell must still
        // honor the explicit rule on its first HTTP address, before the redirect.
        let opened = try await openingView.evaluateJavaScript("""
            (() => { const w = window.open('about:blank'); if (!w) return false;
                     w.location.href = '/browser-shield/first-hop?nonce=2'; return true; })()
            """) as? Bool
        XCTAssertEqual(opened, true)
        try await wait {
            browser.selectedTab == opener &&
            browser.currentShieldTab?.blocked.first?.url?.query == "nonce=2" && browser.auxiliaryTabs.isEmpty
        }
        XCTAssertEqual(browser.tabs.count, 2)
    }

    /// A website that saw the shield: its wall goes, its next pages use the strongest method that blocks ads, and
    /// what worked is saved, in Incognito only in memory. A method the person chose is never replaced.
    func testWallsAreHandledQuietlyAndWhatWorksIsRemembered() throws {
        let (browser, root, window) = try makeBrowser()
        defer { cleanUp(browser, root, window) }
        let tab = browser.selectedTab, page = try XCTUnwrap(URL(string: "https://news.test/story"))
        func arrive() { browser.prepareShield(browser.currentView, tab: tab, destination: page); browser.shieldTabs[tab]?.wall = false }
        arrive()
        browser.handleWall(tab, ["removed": true])
        XCTAssertEqual(browser.antiAdblockTrial["news.test"], .stealthCloak, "one step to the strongest method, without asking")
        XCTAssertNil(browser.shieldNotices[tab])
        arrive()
        XCTAssertTrue(browser.shieldEffective(tab: tab).cloak)
        XCTAssertTrue(browser.shieldEffective(tab: tab).ads, "ads are never let through on their own")
        browser.changeShieldSettings { $0.remember(ShieldLearned(method: .stealthCloak, removeWall: true, date: .now), for: "news.test") }
        browser.antiAdblockTrial = [:]
        browser.persistNow()
        let restored = BrowserModel(snapshotURL: browser.sessionsURL, shield: browser.shield)
        let effective = restored.effectiveShield(for: page, privately: false)
        XCTAssertTrue(effective.cloak && effective.removeWall && effective.stealth)
        restored.changeScope(.site("news.test"), reload: false) { $0.cloak = false; $0.stealth = false; $0.antiAdblock = true }
        XCTAssertFalse(restored.effectiveShield(for: page, privately: false).cloak, "a choice of the person's own beats what was learned")
        restored.forgetLearnedShield("news.test")
        XCTAssertTrue(restored.preferences.shield.learned.isEmpty)
    }

    func testAutoplayAdsStopWithoutTouchingTheMainVideo() async throws {
        let (browser, root, window) = try makeBrowser()
        defer { cleanUp(browser, root, window) }
        try await waitForShield(browser)
        browser.navigate(fixture + "page?mode=autoplay")
        try await waitForPage("Shield fixture", in: browser)
        try await wait { browser.currentShieldStats.autoplay >= 1 }
        let paused = try await browser.currentView.evaluateJavaScript("document.getElementById('tiny').paused") as? Bool
        XCTAssertEqual(paused, true)
        let muted = try await browser.currentView.evaluateJavaScript("document.getElementById('tiny').muted") as? Bool
        XCTAssertEqual(muted, true)
    }

    func testSiteSettingsPersistIncognitoStaysInMemoryAndHiddenElementsApply() async throws {
        let (browser, root, window) = try makeBrowser()
        defer { cleanUp(browser, root, window) }
        try await waitForShield(browser)
        browser.navigate(fixture + "page")
        try await waitForPage("Shield fixture", in: browser)
        browser.changeScope(.site("127.0.0.1"), reload: false) { $0.hide = ["#zap", "bad selector{", "div:has-text(x)"] }
        XCTAssertEqual(browser.preferences.shield.scopes["127.0.0.1"]?.hide, ["#zap"], "only plain CSS selectors are kept")
        try await wait { browser.shield.personalList != nil }
        browser.reload()
        try await wait { (try? await browser.currentView.evaluateJavaScript("getComputedStyle(document.querySelector('#zap')).display") as? String) == "none" }
        browser.setPopups(.block, scope: .site("example.org"))

        browser.enterIncognito()
        let savedList = browser.shield.personalList
        browser.navigate(fixture + "page")
        try await waitForPage("Shield fixture", in: browser)
        browser.changeScope(.site("127.0.0.1"), reload: true) { $0.hide = ($0.hide ?? []) + ["#normal"] }
        try await wait { (try? await browser.currentView.evaluateJavaScript("getComputedStyle(document.querySelector('#normal')).display") as? String) == "none" }
        XCTAssertEqual(browser.preferences.shield.scopes["127.0.0.1"]?.hide, ["#zap"], "Incognito picks stay out of saved settings")
        XCTAssertTrue(browser.shield.personalList === savedList, "and out of WebKit's compiled (on-disk) lists")
        browser.setShieldsUp(false, scope: .site("private.example"))
        XCTAssertEqual(browser.scopeSettings(.site("private.example"), privately: true).shields, false)
        XCTAssertNil(browser.preferences.shield.scopes["private.example"], "Incognito site changes are never saved")
        browser.persistNow()

        let restored = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: browser.shield)
        XCTAssertEqual(restored.preferences.shield.scopes["127.0.0.1"]?.hide, ["#zap"])
        XCTAssertEqual(restored.preferences.shield.scopes["example.org"]?.popups, .block)
        XCTAssertNil(restored.preferences.shield.scopes["private.example"])
        let snapshot = try String(contentsOf: root.appendingPathComponent("Browser.json"), encoding: .utf8)
        XCTAssertFalse(snapshot.contains("private.example"))
        restored.resetScope(.site("127.0.0.1"))
        XCTAssertNil(restored.preferences.shield.scopes["127.0.0.1"])
    }

    /// The personal list (saved blocks and hidden elements, per website, domain and page) compiles even when
    /// WebKit refuses one selector: only that rule is dropped.
    func testPersonalListSurvivesARefusedSelector() async throws {
        let shield = BrowserShield(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let marker = "#fm-" + UUID().uuidString.prefix(8).lowercased()
        shield.setPersonalRules(ShieldUserRules.personalRules(
            block: [(.page(host: "example.com", path: "/watch"), "||ads.example.net^")],
            hide: [(.site("example.com"), [marker]), (.host("www.other.example"), ["div:nth-child(2n+)"])]))
        try await wait { shield.personalList != nil }
    }

    /// The real bundled lists go through the whole on-device pipeline: compile, selector check, WebKit.
    func testBundledListsCompileInWebKit() async throws {
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        let shield = BrowserShield(directory: support, store: store)
        XCTAssertGreaterThanOrEqual(shield.catalog.count, 10)
        let start = ContinuousClock.now
        shield.prepare(ShieldSettings())
        try await wait(seconds: 600) { shield.phase == .ready || { if case .failed = shield.phase { return true }; return false }() }
        XCTAssertEqual(shield.phase, .ready)
        let statistics = try XCTUnwrap(shield.statistics)
        XCTAssertGreaterThan(statistics.networkRules, 100_000)
        XCTAssertGreaterThan(statistics.scriptlets, 1_000)
        XCTAssertGreaterThanOrEqual(shield.lists.count, 2)
        XCTAssertTrue(shield.isListed("doubleclick.net"))
        XCTAssertEqual(shield.site("www.bbc.co.uk"), "bbc.co.uk", "bundled public suffixes")
        let elapsed = ContinuousClock.now - start
        print("SHIELD bundled lists ready in \(elapsed) (\(statistics.contentRules) WebKit rules, \(shield.lists.count) lists)")
        // Second preparation of the same lists reuses WebKit's compiled copies.
        let again = BrowserShield(directory: support, store: store)
        let cached = ContinuousClock.now
        again.prepare(ShieldSettings())
        try await wait(seconds: 120) { again.phase == .ready }
        print("SHIELD cached lists ready in \(ContinuousClock.now - cached)")
        XCTAssertEqual(again.lists.map(\.identifier), shield.lists.map(\.identifier))
        XCTAssertEqual(again.statistics?.networkRules, statistics.networkRules, "cached and compiled paths report the same filters")
    }

    /// Page-load time with the bundled lists (cached by WebKit) against shields down for the site.
    /// Simulator numbers are indicative; the iPad measurement is in docs/DEVICE-CHECKLIST.md.
    func testPageLoadOverheadWithBundledLists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"),
                                   shield: BrowserShield(directory: root.appendingPathComponent("Shield")))
        _ = browser.currentView
        try await wait(seconds: 600) { browser.shield.phase == .ready }
        let page = "http://127.0.0.1:8765/browser-controls/first"
        func load(_ round: Int) async throws -> Duration {
            let start = ContinuousClock.now
            browser.navigate(page + "?round=\(round)")
            try await wait { browser.currentView.url?.query == "round=\(round)" && !browser.currentView.isLoading }
            return ContinuousClock.now - start
        }
        // Steady state: lists attached once per phase, several loads each, both orders.
        var up: [Duration] = [], down: [Duration] = []
        var round = 0
        for phase in [false, true, true, false] {
            browser.changeScope(.site("127.0.0.1"), reload: false) { $0.shields = phase ? nil : false }
            for warm in 0..<2 { _ = try await load(1_000 + round * 10 + warm) }
            for _ in 0..<6 {
                round += 1
                let time = try await load(round)
                if phase { up.append(time) } else { down.append(time) }
            }
        }
        func median(_ values: [Duration]) -> Double {
            let sorted = values.map { Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1000 }.sorted()
            return sorted[sorted.count / 2]
        }
        let on = median(up), off = median(down)
        print(String(format: "SHIELD page load median: shields up %.1f ms, down %.1f ms (%+.1f%%)", on, off, (on - off) / off * 100))
        browser.persistNow()
    }

    // MARK: Helpers

    private func makeBrowser() throws -> (BrowserModel, URL, UIWindow) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let shield = try BrowserShield.fixture(in: root)
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: shield)
        // Pop-ups open only from the tab on screen, so the tests host the web view in a window.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = browser.currentView
        window.rootViewController = controller
        window.isHidden = false
        return (browser, root, window)
    }

    private func cleanUp(_ browser: BrowserModel, _ root: URL, _ window: UIWindow) {
        window.isHidden = true
        browser.persistNow()
        try? FileManager.default.removeItem(at: root)
    }

    private func waitForShield(_ browser: BrowserModel) async throws {
        _ = browser.currentView
        try await wait { browser.shield.phase == .ready && !browser.shield.lists.isEmpty }
    }

    private func waitForPage(_ title: String, in browser: BrowserModel) async throws {
        try await wait { browser.activeTab.title == title && !browser.currentView.isLoading }
    }

    private func wait(seconds: Int = 35, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw NSError(domain: "BrowserShieldTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "The shield did not reach the expected state."])
    }
}
