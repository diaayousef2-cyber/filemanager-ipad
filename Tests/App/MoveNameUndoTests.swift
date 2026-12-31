import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class MoveNameUndoTests: XCTestCase {
    private func approveKeepBoth(_ model: AppModel) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(3))
        while model.conflict == nil, ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.conflict); model.answerConflict(.keepBoth)
        try await model.settled()
    }
    func testPublicAndPrivateKeepBothUndoMoveHomeWithOriginalNameThenRedoWithCollisionName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let key = "clip.mov"
        let first = try await model.publicStore.save(Data([1]), named: key, in: "Documents")
        let other = try await model.publicStore.save(Data([2]), named: key, in: "Projects")
        let source = try model.publicStore.fileURL(first)
        let id = try XCTUnwrap(PublicFileIdentity.read(source))
        var row = ExplorerEntry(id: first, name: key, kind: .video, size: 1, modified: .now, publicPath: first)
        row.publicIdentity = id
        model.transfer([row], to: .publicFolder("Projects"), copy: false)
        try await approveKeepBoth(model)
        let copiedName = try model.publicStore.fileURL("Projects/clip (1).mov")
        XCTAssertEqual(PublicFileIdentity.read(copiedName), id)
        model.undo(); try await model.settled()
        XCTAssertEqual(PublicFileIdentity.read(source), id)
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL(other)), Data([2]))
        model.redo(); try await model.settled()
        XCTAssertEqual(PublicFileIdentity.read(copiedName), id)
        try await model.openTestVault()
        let home = try await model.vault.createFolder(name: "Home", parent: nil)
        let away = try await model.vault.createFolder(name: "Away", parent: nil)
        let one = try await model.vault.createText(name: "file.txt", text: "first", parent: home.id)
        let two = try await model.vault.createText(name: "file.txt", text: "other", parent: away.id)
        model.transfer([AppModel.entry(one)], to: .vaultFolder(away.id), copy: false)
        try await approveKeepBoth(model)
        let moved = try await model.vault.item(one.id); XCTAssertEqual(moved.name, "file (1).txt")
        model.undo(); try await model.settled()
        let restored = try await model.vault.item(one.id); XCTAssertEqual(restored.name, one.name); XCTAssertEqual(restored.parent, home.id)
        model.redo(); try await model.settled()
        let again = try await model.vault.item(one.id), kept = try await model.vault.item(two.id)
        XCTAssertEqual(again.name, moved.name); XCTAssertEqual(again.parent, away.id)
        XCTAssertEqual(kept.name, two.name); XCTAssertEqual(kept.parent, away.id)
        model.lock()
    }
}
