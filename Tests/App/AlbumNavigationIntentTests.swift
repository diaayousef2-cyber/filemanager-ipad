import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class AlbumNavigationIntentTests: XCTestCase {
    func testLaterTapAndBackMakeOlderAlbumOpenUnableToPresent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        model.createAlbum("Folder", parent: nil); await model.playlistSave?.value
        let id = try XCTUnwrap(model.playlists.first?.id)
        model.showAlbums(); model.navigateToAlbum(id)
        let old = model.beginAlbumOpen(id), new = model.beginAlbumOpen(id)
        XCTAssertFalse(model.ownsAlbumOpen(old)); XCTAssertTrue(model.ownsAlbumOpen(new))
        let entered = expectation(description: "album scanner started")
        var cancelled = false
        model.runAlbumOpen(new) {
            entered.fulfill()
            do { try await Task.sleep(for: .seconds(60)); XCTFail("Scan continued after Back") }
            catch is CancellationError { cancelled = true }
        }
        let worker = try XCTUnwrap(model.albumOpenTask)
        await fulfillment(of: [entered], timeout: 3)
        model.closeAlbums()
        await worker.value
        XCTAssertTrue(cancelled); XCTAssertFalse(model.ownsAlbumOpen(new))
        XCTAssertNil(model.stage.mainItem)
    }
    func testMixedAlbumQueuesRetainIndependentMediaTitlesAndOmitMissingItems() throws {
        let video = ExplorerEntry(id: "clip", name: "clip.mov", kind: .video, size: 1, modified: .distantPast, publicPath: "clip")
        let doc = ExplorerEntry(id: "doc", name: "notes.pdf", kind: .document, size: 2, modified: .distantPast, publicPath: "doc")
        let photo = ExplorerEntry(id: "img", name: "photo.jpg", kind: .image, size: 3, modified: .distantPast, publicPath: "img")
        let media = [doc, video, photo]
        var rows = media.map { entry -> AlbumRow in
            let ref = PlaylistReference(path: entry.id)
            let style = AlbumShortcutStyle(source: ref, alias: "Album " + entry.name)
            return AlbumRow(ref: ref, original: entry, image: entry, title: entry.name, style: style, artworkResolved: false)
        }
        rows.insert(AlbumRow(ref: PlaylistReference(path: "missing"), original: nil, image: nil, title: "Missing", style: nil, artworkResolved: false), at: 1)
        let queue = try AlbumRow.mediaQueue(rows)
        XCTAssertEqual(queue.map(\.id), ["clip", "img"])
        XCTAssertEqual(queue.map(\.displayedName), ["Album clip.mov", "Album photo.jpg"])
        XCTAssertEqual(try AlbumRow.mediaQueue(media).map(\.id), ["clip", "img"])
        XCTAssertEqual(video.displayedName, "clip.mov")
    }
}
