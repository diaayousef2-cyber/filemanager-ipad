import FileManagerCore
import WebKit
import XCTest
@testable import FileManager

@MainActor final class ShieldBoundaryTests: XCTestCase {
    func testBackgroundVisitCannotWanderBetweenUnrelatedPublicSuffixTenants() throws {
        let list = PublicSuffixList(text: "com\nco.uk\nhosting.example")
        let a = URL(string: "https://video.first.co.uk/")
        XCTAssertFalse(PageVisitor.sameVisitSite(URL(string: "https://second.co.uk"), as: a, suffixes: list))
        XCTAssertTrue(PageVisitor.sameVisitSite(URL(string: "https://cdn.first.co.uk"), as: a, suffixes: list))
        XCTAssertFalse(PageVisitor.sameVisitSite(URL(string: "https://cdn.first.co.uk"), as: a, suffixes: nil))
        XCTAssertTrue(PageVisitor.sameVisitSite(a, as: a, suffixes: nil))
        XCTAssertFalse(PageVisitor.sameVisitSite(URL(string: "http://video.first.co.uk"), as: a, suffixes: list))
        XCTAssertTrue(PageVisitor.sameVisitSite(a, as: URL(string: "http://video.first.co.uk"), suffixes: list))
        XCTAssertFalse(PageVisitor.sameVisitSite(URL(string: "https://two.hosting.example"), as: URL(string: "https://one.hosting.example"), suffixes: list))
        XCTAssertFalse(PageVisitor.sameVisitSite(URL(string: "about:blank"), as: URL(string: "blob:invalid"), suffixes: list))
    }

    func testOldBlockedWarningCannotExemptAnotherPanelOrDomainAndFilterSaveNeverSilentlyTruncates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = BrowserModel(snapshotURL: root.appendingPathComponent("browser.json"), shield: try BrowserShield.fixture(in: root))
        defer { model.tearDown() }
        let first = model.selectedTab; model.newTab(); let other = model.selectedTab
        let shown = URL(string: "https://left.example/old")!, replacement = URL(string: "https://left.example/changed")!
        let untouched = URL(string: "https://right.example/current")!
        model.blockedPages[first] = replacement; model.blockedPages[other] = untouched
        model.openBlockedPage(first, expecting: shown)
        XCTAssertEqual(model.blockedPages[first], replacement); XCTAssertEqual(model.blockedPages[other], untouched)
        XCTAssertNil(model.scopeSettings(.host("left.example"), privately: false).malware)
        XCTAssertNil(model.scopeSettings(.host("right.example"), privately: false).malware)
        XCTAssertTrue(model.setMyFilters("! valid"))
        XCTAssertFalse(model.setMyFilters(String(repeating: "€", count: (ShieldSettings.maximumMyFilters / 3) + 1)))
        XCTAssertEqual(model.preferences.shield.myFilters, "! valid")
    }

    func testOrphanSweepRemovesOnlyAnExactlyOwnedScratchDirectory() throws {
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let stale = root.appendingPathComponent("VaultBrowserRules-" + UUID().uuidString)
        let other = root.appendingPathComponent("VaultBrowserRules-my-folder"), ordinary = root.appendingPathComponent("documents")
        let regularFile = root.appendingPathComponent("VaultBrowserRules-" + UUID().uuidString)
        let link = root.appendingPathComponent("VaultBrowserRules-" + UUID().uuidString)
        for directory in [stale, other, ordinary] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
        try Data("kept".utf8).write(to: regularFile)
        try files.createSymbolicLink(at: link, withDestinationURL: ordinary)
        BrowserShield.removeAbandonedScratch(in: root)
        XCTAssertFalse(files.fileExists(atPath: stale.path))
        for retained in [other, ordinary, regularFile, link] { XCTAssertTrue(files.fileExists(atPath: retained.path)) }
    }

    /// Explicit live-network audit only. Ordinary CI remains offline and deterministic.
    func testTwoRemoteRuleListsActuallyDownloadAndCompileSeparately() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FM_AUDIT_LIVE_SHIELD"] == "1", "Opt-in live rule-list audit")
        let files = FileManager.default, root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let shield = BrowserShield(directory: root.appendingPathComponent("sources"),
                                   store: WKContentRuleListStore(url: root.appendingPathComponent("compiled")))
        let ids: Set<String> = ["antiadblock", "adguard-antiadblock"]
        XCTAssertEqual(Set(shield.catalog.map(\.id)).intersection(ids), ids)
        var settings = ShieldSettings()
        for item in shield.catalog { settings.lists[item.id] = ShieldListState(enabled: ids.contains(item.id)) }
        let result = await shield.update(settings, only: ids)
        XCTAssertTrue(result.failures.isEmpty, result.failures.joined(separator: ", "))
        XCTAssertEqual(Set(result.states.keys), ids)
        for (id, state) in result.states { settings.lists[id] = state }
        for id in ids.sorted() {
            for wanted in ids { settings.lists[wanted]?.enabled = wanted == id }
            _ = shield.prepare(settings)
            await shield.wait(within: 120) { $0.phase == .ready || $0.isFailed }
            XCTAssertEqual(shield.phase, .ready, id)
            let stats = try XCTUnwrap(shield.statistics)
            XCTAssertGreaterThan(stats.lines, 20, id)
            XCTAssertGreaterThan(stats.networkRules + stats.cosmeticSelectors + stats.procedural + stats.scriptlets, 0, id)
            XCTAssertFalse(shield.lists.isEmpty, id)
            print("Verified \(id): \(settings.lists[id]?.bytes ?? 0) bytes, \(stats.lines) filter lines, \(shield.lists.count) WebKit lists")
        }
    }
}
