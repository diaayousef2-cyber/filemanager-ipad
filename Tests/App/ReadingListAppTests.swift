import FileManagerCore
import UIKit
import WebKit
import XCTest
@testable import FileManager

@MainActor final class ReadingListAppTests: XCTestCase {
    private let base = "http://127.0.0.1:8765/browser-platform/"
    private var root = URL(fileURLWithPath: "/")
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }
    private func browser() throws -> BrowserModel { BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root)) }

    /// From an open tab and from a link, read again with a new browser, without a request to any website.
    func testAnArticleIsSavedFromItsTabAndReadWithoutTheWebsite() async throws {
        let browser = try browser(), tab = browser.selectedTab
        browser.navigate(base + "article")
        try await wait { browser.readerAvailable.contains(tab) && browser.views[tab]?.isLoading == false }
        browser.addToReadingList(tab: tab)
        try await wait { browser.reading.shelf.entries.first?.saved == true }
        let entry = try XCTUnwrap(browser.reading.shelf.entries.first)
        XCTAssertEqual(entry.title, "The quiet harbour"); XCTAssertEqual(entry.kind, .article); XCTAssertEqual(entry.site, "Fixture Daily"); XCTAssertGreaterThan(entry.bytes, 500)
        browser.addToReadingList(try XCTUnwrap(URL(string: base + "image")), title: "Picture page")
        try await wait { browser.reading.shelf.entries.count == 2 && browser.reading.progress.isEmpty }
        XCTAssertEqual(browser.reading.shelf.entries.first?.saved, true, browser.reading.shelf.entries.first?.failure ?? "")

        let again = try self.browser()
        await again.reading.prepare()
        try await wait { again.reading.shelf.entries.count == 2 }
        again.readSaved(entry.id)
        try await wait { again.readerArticles[again.selectedTab]?.saved == entry.id }
        let article = try XCTUnwrap(again.readerArticles[again.selectedTab]), page = article.page(style: ReaderStyle())
        XCTAssertTrue(page.contains("Paragraph 39"))
        XCTAssertTrue(page.contains("img-src fm-saved: data:;")); XCTAssertTrue(page.contains("default-src 'none'"))
        XCTAssertTrue(ReadingPictures.addresses(in: article.html).allSatisfy { $0.hasPrefix("fm-saved://" + entry.id.uuidString.lowercased()) || $0.hasPrefix("data:image/") }, article.html)
        XCTAssertEqual(again.activeTab.title, "The quiet harbour"); XCTAssertEqual(again.activeTab.address, "about:blank")
        again.goBack()
        XCTAssertNil(again.readerArticles[again.selectedTab]); XCTAssertEqual(again.activeTab.title, "New Tab")
    }

    func testDeletingCanBeUndoneAndFilesGoAfterwards() async throws {
        let store = PublicReadingStore(root: root.appendingPathComponent("List")), browser = try browser(), list = ReadingList(model: browser, store: store)
        var shelf = ReadingShelf()
        let one = try shelf.add(address: "https://one.com/", title: "One"), two = try shelf.add(address: "https://two.com/", title: "Two")
        for var entry in [one, two] { entry.kind = .article; try await store.publish(ReadingPacket(entry: entry, body: Data("<p>x</p>".utf8), text: "hidden words", pictures: [], thumbnail: nil)) }
        // No list at all: it is made again from the pages.
        await list.prepare()
        XCTAssertEqual(Set(list.shelf.entries.map(\.title)), ["One", "Two"])
        let found = await list.search("hidden two"); XCTAssertEqual(found, [two.id])
        list.delete([one.id]); XCTAssertEqual(list.shelf.entries.map(\.id), [two.id])
        list.undoDelete(); XCTAssertEqual(list.shelf.entries.count, 2)
        list.delete([one.id]); list.finishDeleting()
        try await wait { (try? await store.pages()) == [two.id] }
        await list.finishClosing()
        XCTAssertTrue(list.shelf.entries.isEmpty)
        let reopened = ReadingList(model: browser, store: store); await reopened.prepare()
        XCTAssertEqual(reopened.shelf.entries.map(\.id), [two.id]); XCTAssertTrue(reopened.shelf.discarded.isEmpty)
        reopened.opened(two.id, in: UUID()) { 1 }; reopened.notePositions()
        XCTAssertEqual(reopened.shelf[two.id]?.read, true)
        await reopened.finishClosing()
    }

    func testPicturesAreKeptSmallAndNamedByWhatTheyAre() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let noise = UIGraphicsImageRenderer(size: CGSize(width: 3_000, height: 2_000), format: format).image { context in
            for x in stride(from: 0, to: 3_000, by: 12) { for y in stride(from: 0, to: 2_000, by: 12) {
                UIColor(hue: .random(in: 0...1), saturation: 1, brightness: .random(in: 0...1), alpha: 1).setFill(); context.fill(CGRect(x: x, y: y, width: 12, height: 12))
            } }
        }
        let large = try XCTUnwrap(noise.jpegData(compressionQuality: 1)), kept = try XCTUnwrap(ReadingPicture(large, type: "application/octet-stream"))
        XCTAssertEqual(kept.type, "image/jpeg"); XCTAssertLessThan(kept.data.count, large.count)
        XCTAssertLessThanOrEqual(try XCTUnwrap(kept.thumbnail().flatMap(UIImage.init(data:))).size.width, 420)
        XCTAssertNil(ReadingPicture(Data("<html>".utf8), type: "image/png"))
        let line = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 20), format: format).image { UIColor.red.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 900, height: 20)) }
        XCTAssertNil(try XCTUnwrap(ReadingPicture(try XCTUnwrap(line.pngData()), type: "image/png")).thumbnail())
    }

    private func wait(line: UInt = #line, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(40)
        repeat {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTFail("Not reached (wait at line \(line)).", line: line)
        throw CancellationError()
    }
}
