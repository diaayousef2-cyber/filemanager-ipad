import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class PrivateTrashCustodyTests: XCTestCase {
    func testStalePrivateSelectionNeverTrashesRenamedOrEditedFileButUnchangedPeerSucceeds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let a = try await model.vault.importData(Data("a".utf8), name: "A.txt", parent: nil)
        let b = try await model.vault.importData(Data("b".utf8), name: "B.txt", parent: nil)
        let c = try await model.vault.importData(Data("c".utf8), name: "C.txt", parent: nil)
        let rows = [a, b, c].map { AppModel.entry($0) }
        try await model.vault.rename(a.id, name: "Renamed.txt")
        try await model.vault.saveText(b.id, text: "Edited by another window")
        let job = model.moveToTrash(rows); await job.finished()
        let visible = try await model.vault.list(parent: nil), trash = try await model.vault.trashedItems()
        XCTAssertEqual(Set(visible.map(\.id)), [a.id, b.id]); XCTAssertEqual(trash.map(\.id), [c.id])
        XCTAssertEqual(visible.first { $0.id == a.id }?.name, "Renamed.txt")
        let session = try await model.vault.metadataSession(), reader = try await model.vault.reader(for: b.id, session: session)
        defer { reader.revoke() }
        XCTAssertEqual(try reader.all(limit: 128), Data("Edited by another window".utf8))
        XCTAssertEqual(Set(job.failures.map(\.name)), ["A.txt", "B.txt"])
        let selectedAgain = model.moveToTrash(visible.map { AppModel.entry($0) }); await selectedAgain.finished()
        XCTAssertTrue(selectedAgain.failures.isEmpty)
        let nowGone = try await model.vault.trashedItems(); XCTAssertEqual(Set(nowGone.map(\.id)), [a.id, b.id, c.id])
    }

    func testRestoreOnlyAppliesToTheDeletionThatWasShown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let file = try await model.vault.importData(Data([3]), name: "One.txt", parent: nil)
        try await model.vault.moveToTrash([file.id])
        let firstRows = try await TrashSource(model: model).load().entries
        let old = try XCTUnwrap(firstRows.first)
        _ = try await model.vault.restoreFromTrash([file.id])
        try await model.vault.moveToTrash([file.id])
        let secondRows = try await TrashSource(model: model).load().entries
        let fresh = try XCTUnwrap(secondRows.first); XCTAssertNotEqual(old.deleted, fresh.deleted)
        model.restore([old]); try await model.settled()
        let stillDeleted = try await model.vault.trashedItems(); XCTAssertEqual(stillDeleted.first?.trashed, fresh.deleted)
        model.restore([fresh]); try await model.settled()
        let visible = try await model.vault.list(parent: nil); XCTAssertEqual(visible.map(\.id), [file.id])
    }
}
