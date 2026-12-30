import Foundation
import XCTest
@testable import FileManager

@MainActor final class PageImageAdmissionTests: XCTestCase {
    private var root: URL!
    private var browser: BrowserModel!
    private var center: DownloadCenter!
    private var page: URL { URL(string: "https://gallery.example/album/")! }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        browser = BrowserModel(snapshotURL: root.appendingPathComponent("Tabs.json"), shield: BrowserShield(volatile: true))
        center = DownloadCenter.testing(root)
        center.admissionsSuspended = true // Exercise the real queue without starting any network transfers.
        browser.downloads = center
        browser.sessions[0].tabs[0].address = page.absoluteString
    }

    override func tearDown() async throws {
        _ = await center.writer.flush()
        browser.tearDown()
        try? FileManager.default.removeItem(at: root)
    }

    private func picture(_ name: String) -> PageImage {
        let url = page.appendingPathComponent(name)
        return PageImage(url: url, preview: url, width: 640, height: 480)
    }

    func testImagePickerAcceptsFullOrPartialSelectionButKeepsAFullQueueRefusal() throws {
        let owner = try XCTUnwrap(browser.documentStamp(for: browser.selectedTab))
        let first = picture("first.jpg"), second = picture("second.jpg"), third = picture("third.jpg")
        XCTAssertNil(browser.downloadImages([first], folder: false, owner: owner))
        XCTAssertEqual(center.items.compactMap(\.source), [first.url])
        XCTAssertNil(center.notice)

        // Leave one slot; fill the rest with in-memory paused rows, not 4,998 disk checkpoints.
        center.insert((0..<(DownloadCenter.capacity - 2)).map { i in
            DownloadItem(id: UUID(), name: "Existing \(i)", state: .paused)
        })
        XCTAssertNil(browser.downloadImages([second, third], folder: false, owner: owner), "One accepted image still opens Downloads.")
        XCTAssertEqual(center.notice, "Downloads is full: 1 of 2 left out. Remove unfinished downloads first.")
        XCTAssertTrue(center.items.contains { $0.source == second.url })
        XCTAssertFalse(center.items.contains { $0.source == third.url })

        let refusal = browser.downloadImages([third], folder: false, owner: owner)
        XCTAssertEqual(refusal, "Downloads is full: 1 of 1 left out. Remove unfinished downloads first.")
        XCTAssertEqual(center.entries.count, DownloadCenter.capacity)
        XCTAssertFalse(center.items.contains { $0.source == third.url })
    }

    func testReloadAtSameAddressCannotSaveImagesFromPreviousDocument() throws {
        let owner = try XCTUnwrap(browser.documentStamp(for: browser.selectedTab))
        browser.page(owner.tab).generation += 1
        let reason = browser.downloadImages([picture("old.jpg")], folder: false, owner: owner)
        XCTAssertEqual(reason, "The page changed. Open Images on Page again.")
        XCTAssertTrue(center.entries.isEmpty)
        XCTAssertNil(center.notice, "The stale tap must not reach the download queue.")
    }
}
