import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class PrivateUndoPublicationTests: XCTestCase {
    func testRealFolderImportUndoRedoAndForeignDescendantIsNeverTaken() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel.testing(base); await model.start(); try await model.openTestVault()
        let source = base.appendingPathComponent("input/Trip"), inner = source.appendingPathComponent("Scenes")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data([12, 37]).write(to: inner.appendingPathComponent("frame.jpg"))
        model.importURLs([source], into: .vaultFolder(nil))
        try await model.settled()
        let dirRows = try await model.vault.list(parent: nil)
        let root = try XCTUnwrap(dirRows.first { $0.name == "Trip" })
        let list = try await model.vault.list(parent: root.id), child = try XCTUnwrap(list.first)
        let files = try await model.vault.list(parent: child.id), file = try XCTUnwrap(files.first)
        let created = try XCTUnwrap(model.history.lastUndo(privateLibrary: true))
        XCTAssertEqual(created.action, "Import")
        model.undo(step: created.id); try await model.settled()
        let trash = try await model.vault.trashedItems(); XCTAssertEqual(trash.map(\.id), [root.id])
        model.redo(); try await model.settled()
        let restored = try await model.vault.list(parent: child.id); XCTAssertEqual(restored, [file])
        let another = try await model.vault.createText(name: "My addition.txt", text: "do not retire", parent: child.id)
        model.undo(); try await model.settled()
        let safe = try await model.vault.list(parent: child.id)
        XCTAssertEqual(Set(safe.map(\.id)), [file.id, another.id])
        XCTAssertEqual(model.history.lastUndo(privateLibrary: true)?.refused, true)
        model.undo(); try await model.settled()
        let stillVisible = await model.vault.isVisible(another.id)
        XCTAssertTrue(stillVisible); XCTAssertNil(model.redoTitle)
    }

    func testChoosingOlderDeleteCannotReviveLaterTombstoneButCurrentUndoAndRedoWork() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel.testing(base); await model.start(); try await model.openTestVault()
        let file = try await model.vault.createText(name: "Original.txt", text: "ours", parent: nil)
        await model.moveToTrash([AppModel.entry(file)]).finished()
        let old = try XCTUnwrap(model.history.lastUndo(privateLibrary: true))
        let rows = try await TrashSource(model: model).load().entries
        model.restore([try XCTUnwrap(rows.first { $0.trashedID == file.id })]); try await model.settled()
        let live = try await model.vault.item(file.id)
        await model.moveToTrash([AppModel.entry(live)]).finished()
        let fresh = try XCTUnwrap(model.history.lastUndo(privateLibrary: true))
        let latest = try await model.vault.item(file.id)
        model.undo(step: old.id); try await model.settled()
        let afterOld = try await model.vault.item(file.id)
        XCTAssertNotNil(latest.trashed); XCTAssertEqual(afterOld.trashed, latest.trashed)
        let other = try await model.vault.createText(name: file.name, text: "new owner of this name", parent: nil)
        model.undo(step: fresh.id); try await model.settled()
        let original = try await model.vault.item(file.id)
        XCTAssertNil(original.trashed); XCTAssertNotEqual(original.name, file.name)
        model.redo(); try await model.settled()
        let together = try await model.vault.list(parent: nil), gone = try await model.vault.trashedItems()
        XCTAssertEqual(together, [other]); XCTAssertEqual(gone.map(\.id), [file.id])
    }

    func testGroupUndoReturnsChildrenBeforeCheckingFolderAndRedoRemainsReversible() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel.testing(base); await model.start(); try await model.openTestVault()
        let a = try await model.vault.createText(name: "A.txt", text: "one", parent: nil)
        let b = try await model.vault.createText(name: "B.txt", text: "two", parent: nil)
        model.newFolder("Together", containing: [a, b].map { AppModel.entry($0) }); try await model.settled()
        let roots = try await model.vault.list(parent: nil)
        let group = try XCTUnwrap(roots.first { $0.name == "Together" })
        for _ in 0..<2 {
            model.undo(); try await model.settled()
            let returned = try await model.vault.list(parent: nil)
            XCTAssertEqual(Set(returned.map(\.id)), [a.id, b.id])
            let gone = try await model.vault.trashedItems(); XCTAssertEqual(gone.map(\.id), [group.id])
            model.redo(); try await model.settled()
            let grouped = try await model.vault.list(parent: group.id)
            XCTAssertEqual(Set(grouped.map(\.id)), [a.id, b.id])
        }
    }

    func testMixedRealmReceiptReversesOnlyInItsPrivateSession() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel.testing(base); await model.start(); try await model.openTestVault()
        let token = try await model.vault.metadataSession()
        let privateFile = try await model.vault.createText(name: "Private.txt", text: "p", parent: nil, session: token)
        let publicFile = try await model.publicStore.savePublication(Data([5]), named: "Shared.txt", in: "Projects")
        let privateReceipt = VaultUndoReceipt(published: privateFile, session: token)
        XCTAssertNil(model.recordUndo("Wrong shelf", privateLibrary: false, [.vaultAdded([privateReceipt])]))
        let step = try XCTUnwrap(model.recordUndo("Mixed", privateLibrary: true, [.publicAdded([publicFile.path]), .vaultAdded([privateReceipt])],
                                                  publicIdentities: [publicFile.path: publicFile.identity]))
        let path = try model.publicStore.fileURL(publicFile.path)
        model.undo(step: step); try await model.settled()
        let first = try await model.vault.trashedItems()
        XCTAssertEqual(first.map(\.id), [privateFile.id]); XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        model.redo(); try await model.settled()
        let returned = try await model.vault.item(privateFile.id)
        XCTAssertEqual(publicFile.identity, PublicFileIdentity.read(path)); XCTAssertNil(returned.trashed)
        model.lock(); await model.pendingLock?.value; try await model.openTestVault()
        XCTAssertNil(model.recordUndo("Late receipt", privateLibrary: true, [.vaultAdded([privateReceipt])]))
        let present = await model.vault.isVisible(privateFile.id); XCTAssertTrue(present)
    }

    func testForeignInsertionDuringExtractionCannotBeAdoptedByPublishOrCleanup() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel.testing(base); await model.start(); try await model.openTestVault()
        let token = try await model.vault.metadataSession()
        do {
            _ = try await model.publishPrivateExtraction(named: "Final", parent: nil, session: token) { folder, owned in
                let mine = try await model.vault.createText(name: "Extracted.txt", text: "from ZIP", parent: folder.id, session: token)
                owned.files([mine], session: token)
                _ = try await model.vault.createText(name: "Foreign.txt", text: "elsewhere", parent: folder.id, session: token)
            }
            XCTFail("Unrelated file became part of the published archive")
        } catch { XCTAssertEqual(error as? FMError, .conflict) }
        let roots = try await model.vault.list(parent: nil)
        let unfinished = try XCTUnwrap(roots.first { $0.name.hasPrefix("Unfinished") })
        let intact = try await model.vault.list(parent: unfinished.id)
        XCTAssertEqual(Set(intact.map(\.name)), ["Extracted.txt", "Foreign.txt"])
        XCTAssertFalse(roots.contains { $0.name == "Final" })
    }
}
