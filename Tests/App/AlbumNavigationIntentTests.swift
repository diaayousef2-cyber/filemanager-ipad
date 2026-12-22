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
        let live = Dictionary(uniqueKeysWithValues: media.map { (PlaylistReference(path: $0.id), $0) })
        let refs = media.map { PlaylistReference(path: $0.id) }
        var album = FileAlbum(name: "Mixed", entries: refs + [PlaylistReference(path: "missing")])
        for (ref, item) in zip(refs, media) { album.setStyle(AlbumShortcutStyle(source: ref, alias: "Album " + item.name)) }
        let rows = try AlbumRow.build(album: album, sources: live, matches: [], query: "")
        XCTAssertFalse(rows.contains { $0.ref.path == "missing" })
        let queue = try AlbumRow.mediaQueue(rows)
        XCTAssertEqual(queue.map(\.id), ["clip", "img"])
        XCTAssertEqual(queue.map(\.displayedName), ["Album clip.mov", "Album photo.jpg"])
        XCTAssertEqual(try AlbumRow.mediaQueue(media).map(\.id), ["clip", "img"])
        XCTAssertEqual(video.displayedName, "clip.mov")
    }
}
