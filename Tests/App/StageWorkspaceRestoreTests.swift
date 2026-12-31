import XCTest
import UIKit
@testable import FileManager
import FileManagerCore

@MainActor final class StageWorkspaceRestoreTests: XCTestCase {
    func testDuplicateOrDetachedSnapshotsDoNotClaimExtraReadersAndShelvedAlbumResolvesOnReveal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.stage.closeAll(); model.lock(); try? FileManager.default.removeItem(at: root) }
        let pixels = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { c in
            UIColor.blue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let a = try await model.vault.importData(pixels, name: "First.png", parent: nil)
        let b = try await model.vault.importData(pixels, name: "Second.png", parent: nil)
        model.createAlbum("Workspace", parent: nil, adding: [AppModel.entry(a), AppModel.entry(b)])
        let album = try XCTUnwrap(model.playlists.first)
        model.renameAlbumItem(.init(item: a.id), in: album.id, to: "Only in this album")
        await model.playlistSave?.value
        let id = UUID(), detached = UUID()
        let item = MediaItemSnapshot(id: id, source: a.id, playback: .fresh, viewport: .init(), fill: true, imagePaused: true, queue: [], playlistID: album.id)
        var duplicate = item; duplicate.source = b.id
        var unrelated = item; unrelated.id = detached
        let window = StageWindow(id: id, mode: .minimized(.floating), frame: StageState.defaultFrame)
        await model.stage.restore(MediaStageSnapshot(items: [item, duplicate, unrelated], windows: [window, window])) { true }
        XCTAssertEqual(Set(model.stage.items.keys), [id])
        let shelf = try XCTUnwrap(model.stage.item(id))
        XCTAssertNil(shelf.file.reader); XCTAssertEqual(shelf.file.entry.vaultID, a.id)
        XCTAssertEqual(shelf.name, "Only in this album"); XCTAssertTrue(shelf.fill)
        XCTAssertTrue(shelf.needsAlbumQueue); XCTAssertEqual(shelf.queue.count, 1)
        model.stage.restore(id)
        let finish = Date().addingTimeInterval(8)
        while let visible = model.stage.item(id), (visible.image == nil || visible.needsAlbumQueue), Date() < finish {
            try await Task.sleep(for: .milliseconds(10))
        }
        let visible = try XCTUnwrap(model.stage.item(id))
        XCTAssertNotNil(visible.file.reader); XCTAssertNotNil(visible.image)
        XCTAssertEqual(visible.queue.compactMap(\.vaultID), [a.id, b.id]); XCTAssertEqual(visible.name, "Only in this album")
        XCTAssertTrue(visible.imagePaused); XCTAssertTrue(visible.fill)
    }
}
