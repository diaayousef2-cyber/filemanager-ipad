import UIKit
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// What a load that leads nowhere takes with it, tabs after a restart, links opened in the
/// background, a page whose process ended, and what the keys mean while Reader shows.
@MainActor final class BrowserTabLifeTests: XCTestCase {
    private let base = "http://127.0.0.1:8765/browser-platform/"
    private var window: UIWindow?
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        window?.isHidden = true; window = nil
        try? FileManager.default.removeItem(at: root)
    }
    private func makeBrowser() throws -> BrowserModel {
        BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
    }
    private func link(_ address: String) throws -> MediaLink { MediaLink(url: try XCTUnwrap(URL(string: address)), kind: .video, title: "Film") }

    func testALoadThatBecomesAFileTakesNothingFromThePageThatStays() throws {
        let browser = try makeBrowser(); defer { browser.tearDown() }
        let tab = browser.selectedTab, view = browser.webView(tab)
        browser.discovered[tab] = [try link("https://a.example/film.mp4")]
        let ticket = browser.translator.prepare(tab)
        browser.translator.begin(tab, pair: .init(source: .init(identifier: "es"), target: .init(identifier: "en")))
        browser.started(view, tab: tab)
        XCTAssertEqual(browser.discovered[tab]?.count, 1, "the page is still there, and so is its film")
        XCTAssertEqual(browser.translator.tickets[tab], ticket, "Show Original still finds the page it has to restore")
        browser.committed(view, tab: tab)
        XCTAssertNil(browser.discovered[tab]); XCTAssertNil(browser.translator.tickets[tab])
        XCTAssertTrue(browser.translator.translating(tab), "the tab goes on being translated")
    }

    func testAPageThatIsItselfAVideoIsKnownOnceItIsThere() throws {
        let browser = try makeBrowser(); defer { browser.tearDown() }
        let tab = browser.selectedTab, view = browser.webView(tab), film = try XCTUnwrap(URL(string: "https://a.example/film.mp4"))
        browser.discovered[tab] = [try link("https://b.example/other.mp4")]
        browser.started(view, tab: tab)
        XCTAssertEqual(browser.addNavigationMedia(URLResponse(url: film, mimeType: "video/mp4", expectedContentLength: 900, textEncodingName: nil), in: view, tab: tab), .video)
        browser.committed(view, tab: tab)
        XCTAssertEqual(browser.discovered[tab]?.map(\.url), [film])
        // The next one is a page again.
        browser.started(view, tab: tab); browser.committed(view, tab: tab)
        XCTAssertNil(browser.discovered[tab])
    }

    func testTabsTakeTheirListsBackAfterTheAppWasEnded() throws {
        let first = try makeBrowser(), kept = first.selectedTab, lists = [Data([1, 2, 3]), Data([4, 5, 6])]
        func address(_ browser: BrowserModel, _ tab: UUID, _ text: String) throws {
            let (session, index) = try XCTUnwrap(browser.tabLocation(tab)); browser.sessions[session].tabs[index].address = text
        }
        try address(first, kept, "https://a.example/two")
        first.newTab(url: URL(string: "https://b.example/")); let moved = first.selectedTab
        first.recallTabs()
        first.keepInteraction(lists[0], for: kept); first.keepInteraction(lists[1], for: moved)
        first.enterIncognito(); first.newTab(url: URL(string: "https://secret.example/")); let secret = first.selectedTab
        first.keepInteraction(Data("secret".utf8), for: secret)
        first.rememberTabs()
        // After that this tab went on to another page, and the app was ended at once.
        try address(first, moved, "https://b.example/later")
        first.save(); first.persistNow(); first.tearDown()

        let file = root.appendingPathComponent("Browser Tabs.plist"), bytes = try Data(contentsOf: file)
        XCTAssertNil(bytes.range(of: Data("secret".utf8)), "nothing of Incognito is written")
        let second = try makeBrowser(); defer { second.tearDown() }
        XCTAssertEqual(second.pageHistory(kept) as? Data, lists[0])
        XCTAssertNil(second.pageHistory(moved), "a list of another page than the one shown is not taken")

        // Clearing the history leaves none of it on the disk.
        second.clearHistory(); second.files.finish()
        XCTAssertEqual(BrowserTabMemory(file: try Data(contentsOf: file))?.entries.count, 0)
        // Nothing was opened: what is there is not written again.
        let marker = Date(timeIntervalSince1970: 1_300_000_000)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: file.path)
        let third = try makeBrowser(); defer { third.tearDown() }
        third.rememberTabs(); third.files.finish()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, marker)
    }

    func testDamagedListsOnlyCostTheLists() throws {
        try Data("no list".utf8).write(to: root.appendingPathComponent("Browser Tabs.plist"))
        let browser = try makeBrowser(); defer { browser.tearDown() }
        XCTAssertNil(browser.pageHistory(browser.selectedTab)); XCTAssertNil(browser.error)
    }

    func testLinksOpenedInTheBackgroundLoadAFewAtATimeAndSilently() throws {
        let browser = try makeBrowser(); defer { browser.tearDown() }
        try show(browser.webView(browser.selectedTab))
        let front = browser.selectedTab
        for number in 0..<9 { browser.openInNewTab(try XCTUnwrap(URL(string: "http://127.0.0.1:9/\(number)")), background: true) }
        XCTAssertEqual(browser.selectedTab, front)
        let ahead = browser.tabs.filter { browser.delegates[$0.id]?.ahead == true }
        XCTAssertFalse(ahead.isEmpty); XCTAssertLessThanOrEqual(ahead.count, 4, "the others load when they are shown")
        let view = try XCTUnwrap(browser.views[ahead[0].id])
        XCTAssertEqual(view.bounds.size, browser.views[front]?.bounds.size, "laid out for the size it will have")
        XCTAssertTrue(browser.displayedWebView(ahead[0].id) === view)
        XCTAssertEqual(browser.delegates[ahead[0].id]?.ahead, false, "from now on it may be heard")
    }

    func testPullingTheAddressUpOpensTheOverviewOrTakesItBack() {
        XCTAssertEqual(OverviewPull.progress(-20, from: 110), 0); XCTAssertEqual(OverviewPull.progress(50, from: 110), 0.5); XCTAssertEqual(OverviewPull.progress(500, from: 110), 1)
        func released(_ places: [CGFloat], velocity: CGFloat) -> OverviewPull.Outcome? {
            let pull = OverviewPull(places[0]); for place in places { pull.move(to: place) }
            pull.end(velocity: velocity); return pull.outcome
        }
        XCTAssertEqual(released([0.2, 0.8], velocity: 0)?.open, true)
        XCTAssertEqual(released([0.2], velocity: 900)?.open, true, "thrown")
        XCTAssertEqual(released([0.9], velocity: -900)?.open, false, "thrown back")
        XCTAssertEqual(released([0.9, 0.1], velocity: 0)?.open, false, "the finger came back")
        let pull = OverviewPull(0.7); pull.cancel(); pull.move(to: 1); pull.end(velocity: 900)
        XCTAssertEqual(pull.outcome?.open, false); XCTAssertEqual(pull.progress, 0.7, "over once it is let go")
    }

    /// A copy that rotted on the disk: every list goes on, this one with its bundled copy, and it is on the way to be loaded again.
    func testADamagedDownloadedListStopsNoList() async throws {
        let shield = try BrowserShield.fixture(in: root)
        let folder = root.appendingPathComponent("Shield/Lists"), copy = folder.appendingPathComponent("test.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("||half.example".utf8).write(to: copy)
        var settings = ShieldSettings()
        settings.lists["test"] = ShieldListState(enabled: true, updated: Date(), version: "2", sha256: String(repeating: "a", count: 64), bytes: 900)
        settings.custom = [ShieldCustomList(id: "custom-1", title: "Mine", url: try XCTUnwrap(URL(string: "https://lists.example/mine.txt")))]
        settings.lists["custom-1"] = settings.lists["test"]
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("custom-1.txt"), withIntermediateDirectories: true) // Cannot be read at all.
        var reports = 0
        shield.onDamage = { reports += 1 }
        shield.prepare(settings)
        await shield.wait(within: 60) { $0.phase == .ready || $0.isFailed }
        XCTAssertEqual(shield.phase, .ready); XCTAssertFalse(shield.lists.isEmpty)
        XCTAssertEqual(shield.pageRules(for: "127.0.0.1").scriptlets.isEmpty, false, "the bundled copy works")
        XCTAssertEqual(shield.damaged, ["test", "custom-1"]); XCTAssertEqual(reports, 1)
        XCTAssertEqual(shield.currentSources.map(\.id), ["test"])
        XCTAssertTrue(shield.missingLists(settings).contains("custom-1"), "what has an address is loaded again")
    }

    /// Unchanged lists are not read again at a start: what pages need comes from one file.
    func testAStartWithUnchangedListsReadsNoList() async throws {
        let first = try BrowserShield.fixture(in: root), file = root.appendingPathComponent("Shield/Page Data.bin")
        first.prepare(ShieldSettings())
        await first.wait(within: 60) { $0.phase == .ready }
        try await wait { FileManager.default.fileExists(atPath: file.path) }
        let rules = first.pageRules(for: "127.0.0.1"), written = try Data(contentsOf: file)
        // The list is gone: only the saved file can answer now.
        let second = try BrowserShield.fixture(in: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("ShieldBundle/test.txt"))
        second.prepare(ShieldSettings())
        await second.wait(within: 60) { $0.phase == .ready }
        XCTAssertEqual(second.pageRules(for: "127.0.0.1"), rules); XCTAssertTrue(second.damaged.isEmpty)
        XCTAssertEqual(second.statistics, first.statistics)
        XCTAssertEqual(try Data(contentsOf: file), written)
    }

    func testReaderHasTheKeysWhileItShows() throws {
        let browser = try makeBrowser(); defer { browser.tearDown() }
        let tab = browser.selectedTab, text = String(repeating: "Words of an article. ", count: 20)
        let article = try XCTUnwrap(ReaderArticle(["html": "<p>" + text + "</p>", "text": text, "title": "T"], url: try XCTUnwrap(URL(string: "https://a.example/"))))
        browser.readerArticles[tab] = article
        let size = browser.preferences.reader.size
        browser.zoom(larger: true); XCTAssertEqual(browser.preferences.reader.size, size + 1)
        browser.zoom(larger: false); browser.zoom(larger: false); XCTAssertEqual(browser.preferences.reader.size, size - 1)
        browser.zoom(reset: true); XCTAssertEqual(browser.preferences.reader.size, ReaderStyle().size)
        XCTAssertTrue(browser.siteSettings.isEmpty, "the website under it keeps its size")
        browser.findOnPage()
        XCTAssertNil(browser.views[tab], "searching a saved page starts no web page")
    }

    /// Needs the fixture server of `BrowserPlatformTests`.
    func testAPageWhoseProcessEndedComesBackInItsPlace() async throws {
        let browser = try makeBrowser(); defer { browser.tearDown() }
        let tab = browser.selectedTab
        for number in 1...2 {
            browser.navigate(base + "image?n=\(number)")
            let view = browser.webView(tab); try show(view)
            try await wait { view.backForwardList.currentItem?.url.query == "n=\(number)" && !view.isLoading }
        }
        let view = browser.webView(tab), kill = NSSelectorFromString("_killWebContentProcessAndResetState")
        guard view.responds(to: kill) else { throw XCTSkip("WebKit cannot end a page's process here.") }
        view.perform(kill)
        browser.contentProcessEnded(view, tab: tab)
        try await wait { browser.views[tab]?.url?.query == "n=2" && browser.views[tab]?.isLoading == false }
        XCTAssertEqual(browser.views[tab]?.backForwardList.backList.count, 1, "the page is not in the list a second time")
    }

    private func show(_ view: WKWebView) throws {
        if window == nil {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene), made = UIWindow(windowScene: scene)
            made.rootViewController = UIViewController(); made.isHidden = false; window = made
        }
        let page = try XCTUnwrap(window?.rootViewController?.view)
        view.frame = page.bounds; page.addSubview(view)
    }
    private func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 { if condition() { return }; try await Task.sleep(for: .milliseconds(40)) }
        XCTFail("The browser did not get there.", line: line); throw CancellationError()
    }
}
