import XCTest
import UIKit
import FileManagerCore
@testable import FileManager

@MainActor final class AlbumNavigationIntentTests: XCTestCase {
    /// Back, or another tap, wins over an album that is still being looked through to play it.
    func testALaterTapOrBackStopsAnAlbumFromPlaying() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 20, height: 20)) }
        _ = try await model.publicStore.save(photo, named: "a.png", in: "Projects")
        let listed = try await model.publicStore.list("Projects"), entry = AppModel.entry(try XCTUnwrap(listed.first))
        model.createAlbum("Album", parent: nil, adding: [entry])
        let id = try XCTUnwrap(model.playlists.first?.id)
        model.playAlbum(id); model.show(.albums); try await model.settled()
        XCTAssertNil(model.stage.mainItem, "the place changed after Play was tapped")
        model.playAlbum(id)
        let deadline = Date().addingTimeInterval(10)
        while model.stage.mainItem == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.stage.mainItem?.name, "a.png"); XCTAssertEqual(model.stage.mainItem?.playlistID, id)
        model.stage.closeAll()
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
        let rows = try AlbumRow.build(album: album, sources: live)
        XCTAssertFalse(rows.contains { $0.ref.path == "missing" })
        let queue = try AlbumRow.mediaQueue(rows)
        XCTAssertEqual(queue.map(\.id), ["clip", "img"])
        XCTAssertEqual(queue.map(\.displayedName), ["Album clip.mov", "Album photo.jpg"])
        XCTAssertEqual(video.displayedName, "clip.mov")
    }
}
