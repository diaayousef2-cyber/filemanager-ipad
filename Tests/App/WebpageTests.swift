import XCTest
import WebKit
@testable import FileManager

@MainActor final class WebpageTests: XCTestCase {
    func testWebKitPDFHTMLAndArchiveExports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        let center = DownloadCenter.testing(root)
        browser.downloads = center
        browser.navigate("http://127.0.0.1:8765/webpage.html")
        let deadline = Date().addingTimeInterval(30)
        while browser.currentView.title != "Export fixture" || browser.currentView.isLoading {
            if Date() > deadline { XCTFail("Fixture did not load. Start scripts/test-apple.sh."); return }
            try await Task.sleep(for: .milliseconds(100))
        }
        for (index, format) in WebpageFormat.allCases.enumerated() {
            browser.savePage(format)
            let finish = Date().addingTimeInterval(20)
            while center.items.count(where: { $0.state == .completed }) < index + 1, Date() < finish { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(center.items.first?.state, .completed)
        }
        let saved = root.appendingPathComponent("Library/Downloads")
        let html = try String(contentsOf: saved.appendingPathComponent("Export fixture.html"), encoding: .utf8)
        XCTAssertTrue(html.contains("A captured page")); XCTAssertFalse(html.contains("secret-password")); XCTAssertFalse(html.contains("onclick=")); XCTAssertFalse(html.contains("<script"))
        let pdf = try Data(contentsOf: saved.appendingPathComponent("Export fixture.pdf")); XCTAssertTrue(pdf.starts(with: Data("%PDF".utf8)))
        let archive = try Data(contentsOf: saved.appendingPathComponent("Export fixture.webarchive")); XCTAssertGreaterThan(archive.count, 100)
        browser.suspend()
    }
}
