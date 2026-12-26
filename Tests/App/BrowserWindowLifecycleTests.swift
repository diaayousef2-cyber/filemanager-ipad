import Foundation
import WebKit
import UIKit
import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class BrowserWindowLifecycleTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }
    private func browser() throws -> BrowserModel {
        BrowserModel(snapshotURL: folder.appendingPathComponent("Tabs.json"), shield: try BrowserShield.fixture(in: folder))
    }

    func testResidentWebViewRetainsItsViewportUntilTheReplacementPaneIsMeasured() {
        let size = CGSize(width: 960, height: 690)
        let first = WebPageContainer(frame: CGRect(origin: .zero, size: size))
        let web = WKWebView(frame: first.bounds, configuration: BrowserModel.inertConfiguration())
        first.show(web)
        XCTAssertEqual(web.bounds.size, size)
        let returning = WebPageContainer(frame: .zero)
        returning.show(web)
        XCTAssertTrue(web.superview === returning)
        XCTAssertEqual(web.bounds.size, size, "a transient zero-size SwiftUI mount must not reset a resident tab's viewport")
        let smaller = WebPageContainer(frame: CGRect(x: 0, y: 0, width: 430, height: 560))
        smaller.show(web)
        XCTAssertTrue(web.superview === smaller)
        XCTAssertEqual(web.frame, smaller.bounds, "the next measured size is still applied immediately")
    }

    func testLeadingWindowEndsIncognitoAndKeepsOrdinaryProfile() throws {
        let lead = try browser(); defer { lead.tearDown() }
        let peer = BrowserModel(following: lead, window: UUID()); defer { peer.tearDown() }
        let regular = lead.selectedSession, regularStore = try XCTUnwrap(lead.dataStore(for: regular))
        lead.enterIncognito()
        let secret = lead.selectedSession, tab = lead.selectedTab
        XCTAssertNotNil(lead.dataStore(for: secret))
        lead.windowClosed()
        XCTAssertEqual(lead.selectedSession, regular)
        XCTAssertNil(lead.profile(secret)); XCTAssertNil(lead.stores[secret]); XCTAssertNil(lead.tab(tab))
        XCTAssertTrue(peer.dataStore(for: regular) === regularStore)
        XCTAssertTrue(lead.allSessions.allSatisfy { $0.incognito != true })
    }

    func testLastOwnerAloneRetiresSharedIncognitoStore() throws {
        let lead = try browser(); defer { lead.tearDown() }
        let peer = BrowserModel(following: lead, window: UUID()); defer { peer.tearDown() }
        lead.enterIncognito()
        let profile = lead.selectedSession, store = try XCTUnwrap(lead.dataStore(for: profile))
        let entry = BrowserTab(title: "Ephemeral", address: "http://127.0.0.1:8765/browser-platform/article")
        lead.insertTab(entry)
        XCTAssertTrue(peer.take(entry.id))
        lead.windowClosed()
        XCTAssertFalse(lead.sessions.contains { $0.id == profile })
        XCTAssertEqual(peer.tab(entry.id)?.address, entry.address)
        XCTAssertTrue(peer.dataStore(for: profile) === store)
        XCTAssertNil(lead.allSessions.flatMap(\.tabs).first { $0.id == entry.id })
        peer.windowClosed()
        XCTAssertNil(lead.stores[profile]); XCTAssertNil(lead.profile(profile))
    }

    func testGlobalCapacityAppliesBeforeStandInCanStartAWebPage() throws {
        let lead = try browser(); defer { lead.tearDown() }
        lead.sessions[0].tabs = (0..<BrowserModel.tabLimit).map { BrowserTab(title: String($0), address: "http://127.0.0.1:8765/\($0)") }
        let peer = BrowserModel(following: lead, window: UUID()); defer { peer.tearDown() }
        let placeholder = peer.selectedTab, url = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/browser-platform/article"))
        XCTAssertFalse(peer.loadPage(url))
        XCTAssertEqual(peer.tab(placeholder)?.address, "about:blank")
        XCTAssertNil(peer.views[placeholder]); XCTAssertNotNil(peer.error)
        XCTAssertEqual(lead.allSessions[0].tabs.count, BrowserModel.tabLimit)
        lead.closeTab(try XCTUnwrap(lead.tabs.last).id)
        XCTAssertTrue(peer.loadPage(url))
        XCTAssertEqual(peer.tab(placeholder)?.address, url.absoluteString)
        XCTAssertFalse(peer.hasRoom); XCTAssertFalse(lead.hasRoom)
        XCTAssertEqual(lead.allSessions[0].tabs.count, BrowserModel.tabLimit)
        XCTAssertTrue(peer.loadPage(url.appendingPathComponent("next")), "a full session can still navigate existing tabs")
    }

    func testPeerBlanksUseSlotsAndBlankPinSurvivesWindowClose() throws {
        let lead = try browser(); defer { lead.tearDown() }
        let peer = BrowserModel(following: lead, window: UUID()); defer { peer.tearDown() }
        let pin = peer.selectedTab
        peer.setPinned(true, for: pin)
        for _ in 1..<BrowserModel.tabLimit { peer.newTab() }
        XCTAssertEqual(peer.tabs.count, BrowserModel.tabLimit)
        XCTAssertFalse(lead.hasRoom, "a second window cannot allocate another 40 blank tabs")
        XCTAssertEqual(lead.allSessions[0].tabs.first?.id, pin)
        peer.windowClosed()
        XCTAssertEqual(lead.tabs.first?.id, pin); XCTAssertEqual(lead.tabs.first?.isPinned, true)
    }

    func testAnEndedDraftWaitsForExplicitReloadInForegroundOrBackgroundTab() async throws {
        for hidden in [false, true] {
            let model = try browser(); defer { model.tearDown() }
            let id = model.selectedTab, view = model.webView(id)
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/browser-platform/article"))
            model.sessions[0].tabs[0].address = url.absoluteString
            model.delegates[id]?.noteDraft(frame: "fixture-frame", present: true)
            if hidden { model.newTab() }
            model.contentProcessEnded(view, tab: id)
            XCTAssertEqual(model.pageErrors[id]?.interruptedDraft, true)
            for _ in 0..<100 where model.views[id] != nil { await Task.yield() }
            model.recoverEndedPages(); model.selectTab(id)
            XCTAssertNil(model.views[id])
            XCTAssertNil(model.displayedWebView(id), "showing a sleeping draft must not issue a request")
            XCTAssertEqual(model.pageErrors[id]?.interruptedDraft, true)
            model.reload(id)
            XCTAssertNotNil(model.views[id]); XCTAssertNil(model.pageErrors[id])
        }
    }
}
