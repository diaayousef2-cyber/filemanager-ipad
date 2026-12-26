import Foundation
import XCTest
@testable import FileManagerCore

final class VaultUndoCustodyTests: XCTestCase {
    private func fixture() async throws -> (URL, VaultStore, UUID) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let store = VaultStore(root: base.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        return (base, store, try await store.setupSession(passcode: "2468"))
    }

    func testAddedRequiresOriginalParentNameAndContentAndPreservesIndependentSibling() async throws {
        let (root, store, session) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try await store.createFolder(name: "Elsewhere", parent: nil)
        var made: [VaultUndoReceipt] = []
        for name in ["moved.txt", "new-bytes.txt", "renamed.txt", "unchanged.txt"] {
            let row = try await store.createText(name: name, text: "first", parent: nil)
            made.append(.init(published: row, session: session))
        }
        _ = try await store.transfer([made[0].id], to: folder.id, copy: false)
        try await store.saveText(made[1].id, text: "replacement")
        try await store.rename(made[2].id, name: "else.txt")
        do { _ = try await store.undoAdded(made, session: session); XCTFail("Partial batch without permission") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        for stale in made.prefix(3) {
            do { _ = try await store.undoAdded([stale], session: session); XCTFail("Removed a newer record") }
            catch { XCTAssertEqual(error as? FMError, .conflict) }
        }
        let empty = try await store.trashedItems(); XCTAssertTrue(empty.isEmpty)
        let deleted = try await store.undoAdded([made[3]], session: session)
        let restored = try await store.undoTrashed(deleted, session: session)
        XCTAssertEqual(restored, [made[3]])
        let fresh = try await store.undoAdded(restored, session: session)
        XCTAssertNotEqual(fresh[0].item.trashed, deleted[0].item.trashed)
        do { _ = try await store.undoTrashed(deleted, session: session); XCTFail("Revived a later deletion") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        let final = try await store.trashedItems()
        XCTAssertEqual(final, fresh.map(\.item))
    }

    func testNestedDescendantReceiptAndIndependentlyTrashedMembers() async throws {
        let (root, store, session) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let outer = try await store.createFolder(name: "Outer", parent: nil)
        let inner = try await store.createFolder(name: "Inner", parent: outer.id)
        let child = try await store.createText(name: "Note.txt", text: "One", parent: inner.id)
        let copies = try await store.copyPublications([outer.id], to: nil, session: session)
        let copy = try XCTUnwrap(copies.first)
        let innerRows = try await store.list(parent: copy.id)
        let copiedInner = try XCTUnwrap(innerRows.first)
        let childRows = try await store.list(parent: copiedInner.id)
        let copiedChild = try XCTUnwrap(childRows.first)
        let first = try await store.undoAdded(copies, session: session)
        let restored = try await store.undoTrashed(first, session: session)
        XCTAssertEqual(restored, copies)
        try await store.saveText(copiedChild.id, text: "Replacement bytes from the other window")
        do { _ = try await store.undoAdded(copies, session: session); XCTFail("Changed a grandchild") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        let stillVisible = await store.isVisible(copiedChild.id)
        XCTAssertTrue(stillVisible)

        let childGone = try await store.trashPublications([child.id], session: session)
        let outerGone = try await store.trashPublications([outer.id], session: session)
        let bothBack = try await store.undoTrashed(outerGone + childGone, session: session)
        let outsider = try await store.createText(name: "Keep.txt", text: "old", parent: nil)
        let stale = VaultUndoReceipt(published: outsider, session: session)
        try await store.saveText(outsider.id, text: "new")
        let bothGone = try await store.undoUnchanged(bothBack + [stale], deleted: false, session: session)
        XCTAssertEqual(Set(bothGone.map(\.id)), [outer.id, child.id])
        let direct = try await store.trashedItems()
        XCTAssertEqual(Set(direct.map(\.id)), [outer.id, child.id])
        let restoredAgain = try await store.undoTrashed(bothGone, session: session)
        XCTAssertEqual(Set(restoredAgain.map(\.id)), [outer.id, child.id])
        let childAgain = try await store.item(child.id); XCTAssertEqual(childAgain.parent, inner.id)
    }

    func testFolderAssemblyNeverAdoptsForeignInsertionAndCanUndoAnEmptyFolderAgain() async throws {
        let (root, store, session) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let outer = try await store.createFolder(name: "Working", parent: nil)
        let empty = VaultUndoReceipt(published: outer, session: session)
        let ourFile = try await store.createText(name: "Owned.txt", text: "", parent: outer.id)
        var ownChildren = VaultUndoChildren()
        ownChildren.append(.init(published: ourFile, session: session))
        let ownRoot = ownChildren.finish(root: outer, session: session)
        let peer = try await store.createFolder(name: "Added elsewhere", parent: outer.id)
        do { _ = try await store.publishExtractedFolder(ownRoot, named: "Finished", session: session); XCTFail("Adopted a peer's file") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        do { _ = try await store.undoAdded([ownRoot], session: session); XCTFail("Retired a peer's file") }
        catch { XCTAssertEqual(error as? FMError, .conflict) }
        _ = try await store.transfer([peer.id, ourFile.id], to: nil, copy: false)
        let nowEmpty = try await store.undoAdded([empty], session: session)
        XCTAssertEqual(nowEmpty.map(\.id), [outer.id])
        let stillThere = try await store.list(parent: nil)
        XCTAssertEqual(Set(stillThere.map(\.id)), [peer.id, ourFile.id])
    }

    func testExactDeleteAndRestoreSessionsCannotBeReusedAfterReunlock() async throws {
        let (root, store, session) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let row = try await store.createText(name: "A.txt", text: "yes", parent: nil)
        let retired = try await store.trashPublications([row.id], session: session)
        await store.lock()
        let reopened = try await store.unlockSession(passcode: "2468")
        do { _ = try await store.undoTrashed(retired, session: reopened); XCTFail("Replayed an old session") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        let deleted = try await store.trashedItems(); XCTAssertEqual(deleted.map(\.id), [row.id])
    }
}
