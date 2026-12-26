import Foundation
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class BrowserDocumentOwnershipTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testReportCanCompleteOnlyForTheSameSelectedDocument() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        let tab = browser.selectedTab, view = browser.currentView, owner = try XCTUnwrap(browser.documentStamp(for: tab))
        let first = try await browser.pageReport(owner) { _ in "{\"fixture\":7}" }
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: first) as? [String: Any])
        XCTAssertEqual((json["page"] as? [String: Any])?["fixture"] as? Int, 7)
        do {
            _ = try await browser.pageReport(owner) { _ in
                browser.started(view, tab: tab) // The same WKWebView and URL; a different document.
                return "{\"wrongPage\":true}"
            }
            XCTFail("Mixed a replacement document into an earlier report")
        } catch is CancellationError { }
        XCTAssertFalse(browser.holds(owner))
    }

    func testPrivateModelLockOrDifferentModelCannotFinishAnOldReport() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let shield = try BrowserShield.fixture(in: root)
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let first = BrowserModel(vault: vault, state: [:], session: UUID(), shield: shield)
        _ = first.currentView
        let old = try XCTUnwrap(first.documentStamp(for: first.selectedTab))
        do {
            _ = try await first.pageReport(old) { _ in first.beginVaultLock(); return "{}" }
            XCTFail("An already locked document produced a report")
        } catch is CancellationError { }
        let next = BrowserModel(vault: vault, state: [:], session: UUID(), shield: shield)
        XCTAssertFalse(next.holds(old))
        XCTAssertFalse(first.holds(old))
    }
}
