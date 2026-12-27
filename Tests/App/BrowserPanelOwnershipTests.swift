import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class BrowserPanelOwnershipTests: XCTestCase {
    private func browser() throws -> (BrowserModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root)), root)
    }

    func testPanelsBelongToTheCorrectDocumentButLibraryCanRemainAcrossReloads() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        let tab = model.selectedTab
        let blank = try XCTUnwrap(model.documentStamp(for: tab))
        XCTAssertNil(model.controlPageURL); XCTAssertTrue(model.currentShieldScopes.isEmpty)
        XCTAssertNil(model.views[tab], "Opening start-page settings must not create WebKit and invalidate its own panel")
        XCTAssertTrue(BrowserPanelRequest(panel: .site, owner: blank).available(in: model))
        let web = model.webView(tab)
        let owner = try XCTUnwrap(model.documentStamp(for: tab))
        XCTAssertNotEqual(blank, owner)
        let page = BrowserPanelRequest(panel: .site, owner: owner), library = BrowserPanelRequest(panel: .downloads, owner: owner)
        XCTAssertNotEqual(page.id, BrowserPanelRequest(panel: .site, owner: owner).id)
        XCTAssertTrue(page.available(in: model)); XCTAssertTrue(library.available(in: model))
        model.started(web, tab: tab)
        XCTAssertFalse(page.available(in: model)); XCTAssertTrue(library.available(in: model))
        for panel in [BrowserPanel.images, .addBookmark, .popups] {
            XCTAssertFalse(BrowserPanelRequest(panel: panel, owner: owner).available(in: model))
        }
        XCTAssertTrue(BrowserPanelRequest(panel: .media, owner: owner).available(in: model), "Detected Media fills in as the page loads")
        model.newTab()
        XCTAssertFalse(library.available(in: model))
        model.selectTab(tab)
        XCTAssertTrue(library.available(in: model))
        model.enterIncognito()
        XCTAssertFalse(library.available(in: model))
    }

    func testPiecesOfAStreamAreNoVideosOfTheirOwn() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        func link(_ address: String, _ kind: BrowserMediaKind, priority: Int) -> MediaLink {
            MediaLink(url: URL(string: "https://media.test/" + address)!, kind: kind, title: address, priority: priority)
        }
        let pieces = [link("s000.ts", .video, priority: 1), link("s001.ts", .video, priority: 1)], film = link("film.mp4", .video, priority: 1), whole = link("whole.ts", .video, priority: 9)
        model.discovered[model.selectedTab] = pieces + [film, whole]
        XCTAssertEqual(model.media.count, 4, "without a stream every file is shown")
        model.discovered[model.selectedTab] = pieces + [film, whole, link("master.m3u8", .hls, priority: 19)]
        XCTAssertEqual(model.media.map(\.title), ["film.mp4", "whole.ts", "master.m3u8"])
    }

    func testSwipeCompletionCannotSelectAnUnrelatedPaneOrReorderedTab() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        let original = model.selectedTab
        model.newTab(background: true); model.newTab(background: true)
        let swipe = TabSwipe(profile: model.selectedSession, tab: original)
        let next = try XCTUnwrap(model.adjacentTab(original, forward: true))
        XCTAssertTrue(swipe.canCommit(in: model, neighbour: next, forward: true))
        model.openSplit(with: next)
        XCTAssertFalse(swipe.canCommit(in: model, neighbour: next, forward: true))
        model.closeSplit(keeping: original)
        let index = try XCTUnwrap(model.tabs.firstIndex { $0.id == next })
        model.moveTabs(from: IndexSet(integer: index), to: model.tabs.count)
        XCTAssertFalse(swipe.canCommit(in: model, neighbour: next, forward: true))
        model.selectTab(next)
        XCTAssertFalse(swipe.canCommit(in: model, neighbour: next, forward: true))
    }

    func testIncognitoViewOfSavedRulesCannotMutateThePersistentProfile() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        let savedProfile = model.selectedSession, scope = ShieldScope.site("example.org")
        model.changeScope(scope, privately: false, reload: false) { $0.allow = ["||assets.example.org^"]; $0.block = ["||noise.example.org^"] }
        let saved = model.scopeSettings(scope, privately: false)
        XCTAssertNotNil(saved.allow); XCTAssertNotNil(saved.block)
        model.enterIncognito()
        XCTAssertEqual(model.scopeSettings(scope, privately: true), saved)
        for key in [\ShieldScopeSettings.allow, \ShieldScopeSettings.block] {
            XCTAssertFalse(BrowserModel.editableRule(key, privately: true))
            XCTAssertFalse(model.editRuleValues(key, scope: scope, privately: true, owner: model.selectedSession) {
                _ in XCTFail("Inherited saved-only rows cannot even run the edit closure")
            })
            XCTAssertFalse(model.editRuleValues(key, scope: scope, privately: false, owner: savedProfile) { $0.removeAll() })
        }
        XCTAssertEqual(model.scopeSettings(scope, privately: false), saved)
        XCTAssertNil(model.incognitoScopes[scope.key])
        XCTAssertTrue(model.editRuleValues(\.hide, scope: scope, privately: true, owner: model.selectedSession) { $0.append(".private-note") })
        XCTAssertEqual(model.scopeSettings(scope, privately: true).hide, [".private-note"])
        XCTAssertEqual(model.scopeSettings(scope, privately: false), saved)
    }

    func testTabStripDividerNeighboursMatchTheReorderedRow() {
        for count in [0, 1, 2, 7, BrowserModel.tabLimit] {
            let indices = 0..<count
            let candidates: [Int?] = [nil, -1] + Array(indices).map { Optional($0) } + [count]
            for carried in candidates {
                for slot in candidates {
                    var order = Array(indices)
                    if let carried, let slot, indices.contains(carried), indices.contains(slot) {
                        order.insert(order.remove(at: carried), at: slot)
                    }
                    for (place, index) in order.enumerated() {
                        for step in [-1, 1] {
                            let wanted = order.indices.contains(place + step) ? order[place + step] : nil
                            XCTAssertEqual(BrowserTabStrip.neighbour(index, step, carried: carried, slot: slot, count: count), wanted)
                        }
                    }
                }
            }
            XCTAssertNil(BrowserTabStrip.neighbour(count, -1, carried: nil, slot: nil, count: count))
        }
    }

    func testTabDriftStopsAtBoundsAndReleasesWhenTheStripDisappears() async throws {
        let lift = TabLift(), ruler = lift.ruler
        ruler.layout = BrowserTabStripLayout(count: 10, selected: 0, viewport: 320)
        ruler.offset = ruler.layout.furthest
        var positions: [Double] = [], oldTick = 0, latestTick = 0
        ruler.scroll = { positions.append($0) }
        ruler.drift(9) { oldTick += 1 }
        XCTAssertFalse(ruler.isDrifting)
        ruler.offset -= 20
        ruler.drift(9) { oldTick += 1 }
        ruler.drift(9) { latestTick += 1 }
        let deadline = ContinuousClock.now + .seconds(4)
        while ruler.isDrifting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertFalse(ruler.isDrifting); XCTAssertEqual(ruler.offset, ruler.layout.furthest)
        XCTAssertEqual(oldTick, 0); XCTAssertEqual(latestTick, 3); XCTAssertEqual(positions.count, 3)
        ruler.drift(-9) { latestTick += 1 }
        XCTAssertTrue(ruler.isDrifting)
        lift.cancel()
        XCTAssertFalse(ruler.isDrifting)
    }
}
