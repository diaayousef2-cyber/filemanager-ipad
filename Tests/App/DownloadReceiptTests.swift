import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class DownloadReceiptTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = Foundation.FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { try? Foundation.FileManager.default.removeItem(at: root) }

    func testReceiptFollowsMovedOriginalRatherThanOldPathReplacement() async throws {
        let app = AppModel.testing(root), fm = Foundation.FileManager.default
        try await app.publicStore.prepare()
        let old = try app.publicStore.fileURL("Downloads/example.txt"), moved = try app.publicStore.fileURL("Documents/elsewhere.txt")
        try Data("original".utf8).write(to: old)
        let published = try XCTUnwrap(PublishedDownload.identity(at: old))
        var row = DownloadItem(id: UUID(), name: "example.txt", state: .completed, location: .publicPath("Downloads/example.txt"))
        row.outputIdentity = published
        app.downloads.insert([row])
        let direct = try await app.completedDownloadEntry(row)
        XCTAssertEqual(direct.publicPath, "Downloads/example.txt")
        try fm.moveItem(at: old, to: moved); try Data("external replacement".utf8).write(to: old)
        let entry = try await app.completedDownloadEntry(row)
        XCTAssertEqual(entry.publicPath, "Documents/elsewhere.txt")
        XCTAssertEqual(entry.publicIdentity, PublicFileIdentity.read(moved))
        XCTAssertEqual(try app.publicExportURL(entry).standardizedFileURL, moved.standardizedFileURL)
        try fm.removeItem(at: moved)
        do { _ = try await app.completedDownloadEntry(row); XCTFail("Wrong file opened after the original was removed") } catch {}
        XCTAssertEqual(try Data(contentsOf: old), Data("external replacement".utf8))
    }

    func testADownloadOfAnEarlierVersionOpensByItsPath() async throws {
        let app = AppModel.testing(root)
        try await app.publicStore.prepare()
        let url = try app.publicStore.fileURL("Downloads/same.txt")
        try Data("earlier".utf8).write(to: url)
        let row = DownloadItem(id: UUID(), name: "same.txt", state: .completed, location: .publicPath("Downloads/same.txt"))
        app.downloads.insert([row])
        let entry = try await app.completedDownloadEntry(row)
        XCTAssertEqual(entry.publicPath, "Downloads/same.txt")
    }

    func testRemovedRowAndWrongRealmCannotOpenFromStaleMenu() async throws {
        let app = AppModel.testing(root)
        try await app.publicStore.prepare()
        let url = try app.publicStore.fileURL("Downloads/saved.txt")
        try Data("actual saved file".utf8).write(to: url)
        var row = DownloadItem(id: UUID(), name: "saved.txt", state: .completed, location: .publicPath("Downloads/saved.txt"))
        row.outputIdentity = try XCTUnwrap(PublishedDownload.identity(at: url))
        do { _ = try await app.completedDownloadEntry(row); XCTFail("Removed row was accepted") } catch is CancellationError {}
        row.isPrivate = true
        app.downloads.insert([row])
        do { _ = try await app.completedDownloadEntry(row); XCTFail("Private row opened in public window") } catch is CancellationError {}
    }

    func testPrivateLockRetiresPrivateScratchButNotOtherWindowsPublicShares() throws {
        let fm = Foundation.FileManager.default
        let publicFirst = ShareScratch.directory(privateLibrary: false, in: root)
        let publicSecond = ShareScratch.directory(privateLibrary: false, in: root)
        let secret = ShareScratch.directory(privateLibrary: true, in: root)
        func example(_ folder: URL) throws -> URL {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("example.jpg"); try Data([4, 2]).write(to: url)
            return url
        }
        let a = try example(publicFirst), b = try example(publicSecond), c = try example(secret)
        ShareScratch.purge(privateLibrary: true, in: root)
        XCTAssertFalse(fm.fileExists(atPath: c.path))
        XCTAssertEqual(try Data(contentsOf: a), Data([4, 2]))
        XCTAssertEqual(try Data(contentsOf: b), Data([4, 2]))
        ShareScratch.dismiss([a], in: root)
        XCTAssertFalse(fm.fileExists(atPath: a.path)); XCTAssertTrue(fm.fileExists(atPath: b.path))
        ShareScratch.purge(privateLibrary: false, in: root)
        XCTAssertFalse(fm.fileExists(atPath: b.path))
    }
}
