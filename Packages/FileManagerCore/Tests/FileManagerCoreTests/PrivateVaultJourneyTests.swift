import Foundation
import XCTest
import FileManagerCore

/// A new, temporary library per case. Exercise the store as a client:
/// no catalog edits, fake callbacks, direct ciphertext reads, or live documents.
final class PrivateVaultJourneyTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let keys: MemoryDeviceKeyStore
        let store: VaultStore
        let session: UUID
    }

    private func fresh() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let keys = MemoryDeviceKeyStore()
        let store = VaultStore(root: root.appendingPathComponent("Private"), keys: keys)
        let session = try await store.setupSession(passcode: "2468")
        return Fixture(root: root, keys: keys, store: store, session: session)
    }

    /// A different actor reads the catalog from disk, not the previous actor's inventory.
    private func coldOpen(_ f: Fixture) async throws -> Fixture {
        await f.store.lock()
        let store = VaultStore(root: f.root.appendingPathComponent("Private"), keys: f.keys)
        let session = try await store.unlockSession(passcode: "2468")
        return Fixture(root: f.root, keys: f.keys, store: store, session: session)
    }

    private func body(_ item: UUID, in f: Fixture) async throws -> Data {
        let reader = try await f.store.reader(for: item, session: f.session)
        let content = Result { try reader.all() }
        await f.store.release(reader)
        return try content.get()
    }

    func testMultilingualNoteKeepsExactBytesAfterSaveRenameMoveAndColdOpen() async throws {
        let f = try await fresh()
        let inbox = try await f.store.createFolder(name: "Inbox", parent: nil)
        let trips = try await f.store.createFolder(name: "Trips", parent: nil)
        let month = try await f.store.createFolder(name: "June", parent: trips.id)
        let file = try await f.store.createText(name: "Draft.txt", text: "before", parent: inbox.id)
        let words = "English: cafe\u{301}\n\u{0645}\u{0631}\u{062D}\u{0628}\u{0627} 123\n\u{6771}\u{4EAC}\r\n\u{1F4CD}\n"
        try await f.store.saveText(file.id, text: words, session: f.session)
        try await f.store.rename(file.id, name: "Itinerary.md")
        _ = try await f.store.transfer([file.id], to: month.id, copy: false)
        let reopened = try await coldOpen(f)
        let rows = try await reopened.store.list(parent: month.id)
        XCTAssertEqual(rows.map(\.id), [file.id])
        XCTAssertEqual(rows.first?.name, "Itinerary.md")
        XCTAssertEqual(rows.first?.size, Int64(words.utf8.count))
        let ancestors = try await reopened.store.ancestors(of: file.id)
        XCTAssertEqual(ancestors.map(\.id), [trips.id, month.id])
        let data = try await body(file.id, in: reopened)
        XCTAssertEqual(data, Data(words.utf8))
        let previous = try await reopened.store.list(parent: inbox.id)
        XCTAssertTrue(previous.isEmpty)
    }

    func testSiblingNameSwapLeavesAlbumOrderAndContentAttachedToOriginalIDs() async throws {
        let f = try await fresh()
        let first = try await f.store.createText(name: "First.txt", text: "red", parent: nil)
        let second = try await f.store.createText(name: "Second.txt", text: "blue", parent: nil)
        let refs = [PlaylistReference(item: second.id), PlaylistReference(item: first.id)]
        let album = FileAlbum(name: "Reading order", entries: refs)
        try await f.store.savePlaylists([album], session: f.session)
        try await f.store.rename([first.id: second.name, second.id: first.name], session: f.session)
        let reopened = try await coldOpen(f)
        let saved = try await reopened.store.playlists()
        XCTAssertEqual(saved.first?.entries, refs)
        let ordered = try await reopened.store.albumItems(refs.compactMap(\.item))
        XCTAssertEqual(ordered.map(\.name), ["First.txt", "Second.txt"])
        XCTAssertEqual(ordered.map(\.id), [second.id, first.id])
        let blue = try await body(second.id, in: reopened), red = try await body(first.id, in: reopened)
        XCTAssertEqual(blue, Data("blue".utf8)); XCTAssertEqual(red, Data("red".utf8))
    }

    func testFolderCopyCollapsesOverlappingSelectionAndEditsAreIndependent() async throws {
        let f = try await fresh()
        let src = try await f.store.createFolder(name: "Sketches", parent: nil)
        let child = try await f.store.createText(name: "Story.md", text: "original", parent: src.id)
        let out = try await f.store.createFolder(name: "Copies", parent: nil)
        let tops = try await f.store.transfer([child.id, src.id, child.id], to: out.id, copy: true)
        XCTAssertEqual(tops.count, 1)
        let copy = try XCTUnwrap(tops.first)
        XCTAssertEqual(copy.parent, out.id); XCTAssertNotEqual(copy.id, src.id)
        let copiedRows = try await f.store.list(parent: copy.id)
        XCTAssertEqual(copiedRows.map(\.name), [child.name])
        let newChild = try XCTUnwrap(copiedRows.first)
        XCTAssertNotEqual(newChild.id, child.id)
        try await f.store.saveText(newChild.id, text: "revised")
        let reopened = try await coldOpen(f)
        let before = try await body(child.id, in: reopened), after = try await body(newChild.id, in: reopened)
        XCTAssertEqual(before, Data("original".utf8)); XCTAssertEqual(after, Data("revised".utf8))
        let dest = try await reopened.store.list(parent: out.id)
        XCTAssertEqual(dest.map(\.id), [copy.id])
    }

    func testMovingIntoOccupiedDestinationKeepsBothNotesAndTheirContents() async throws {
        let f = try await fresh()
        let from = try await f.store.createFolder(name: "Source", parent: nil)
        let to = try await f.store.createFolder(name: "Destination", parent: nil)
        let arriving = try await f.store.createText(name: "Index.txt", text: "incoming", parent: from.id)
        let resident = try await f.store.createText(name: "Index.txt", text: "keep", parent: to.id)
        _ = try await f.store.transfer([arriving.id], to: to.id, copy: false)
        let reopened = try await coldOpen(f)
        let rows = try await reopened.store.list(parent: to.id)
        XCTAssertEqual(Set(rows.map(\.id)), [arriving.id, resident.id])
        XCTAssertEqual(Set(rows.map(\.name)).count, 2)
        XCTAssertEqual(rows.first(where: { $0.id == resident.id })?.name, "Index.txt")
        let empty = try await reopened.store.list(parent: from.id)
        XCTAssertTrue(empty.isEmpty)
        let kept = try await body(resident.id, in: reopened), moved = try await body(arriving.id, in: reopened)
        XCTAssertEqual(kept, Data("keep".utf8)); XCTAssertEqual(moved, Data("incoming".utf8))
    }

    func testRestoreWithNameReusedPreservesBothVersionsAndResolvesOriginalAlbum() async throws {
        let f = try await fresh()
        let folder = try await f.store.createFolder(name: "Letters", parent: nil)
        let first = try await f.store.createText(name: "Letter.txt", text: "edition one", parent: folder.id)
        let ref = PlaylistReference(item: first.id)
        try await f.store.savePlaylists([FileAlbum(name: "Favorites", entries: [ref])], session: f.session)
        try await f.store.moveToTrash([first.id], session: f.session)
        let replacement = try await f.store.createText(name: first.name, text: "edition two", parent: folder.id)
        let absent = try await f.store.albumItems([first.id])
        XCTAssertTrue(absent.isEmpty, "An equally named replacement is not the album's original")
        let restored = try await f.store.restoreFromTrash([first.id], session: f.session)
        XCTAssertEqual(restored.map(\.id), [first.id]); XCTAssertNotEqual(restored.first?.name, first.name)
        let reopened = try await coldOpen(f)
        let saved = try await reopened.store.playlists()
        let resolved = try await reopened.store.albumItems(try XCTUnwrap(saved.first).entries.compactMap(\.item))
        XCTAssertEqual(resolved.map(\.id), [first.id]); XCTAssertEqual(resolved.first?.parent, folder.id)
        let old = try await body(first.id, in: reopened), new = try await body(replacement.id, in: reopened)
        XCTAssertEqual(old, Data("edition one".utf8)); XCTAssertEqual(new, Data("edition two".utf8))
    }

    func testChildRestoredWithoutTrashedParentRemainsAtRootWhenParentReturns() async throws {
        let f = try await fresh()
        let folder = try await f.store.createFolder(name: "Drafts", parent: nil)
        let early = try await f.store.createText(name: "Early.txt", text: "separate", parent: folder.id)
        let later = try await f.store.createText(name: "Later.txt", text: "together", parent: folder.id)
        try await f.store.moveToTrash([early.id])
        try await f.store.moveToTrash([folder.id])
        _ = try await f.store.restoreFromTrash([early.id])
        var reopened = try await coldOpen(f)
        let atRoot = try await reopened.store.list(parent: nil)
        XCTAssertEqual(atRoot.map(\.id), [early.id])
        _ = try await reopened.store.restoreFromTrash([folder.id])
        reopened = try await coldOpen(reopened)
        let inside = try await reopened.store.list(parent: folder.id)
        XCTAssertEqual(inside.map(\.id), [later.id])
        let final = try await reopened.store.list(parent: nil)
        XCTAssertEqual(Set(final.map(\.id)), [folder.id, early.id])
        let kept = try await body(early.id, in: reopened)
        XCTAssertEqual(kept, Data("separate".utf8))
    }

    func testDescriptionSearchReflectsEditMoveTrashAndRestoreWithKindFilter() async throws {
        let f = try await fresh()
        let shelf = try await f.store.createFolder(name: "Reading", parent: nil)
        let entry = try await f.store.createText(name: "Entry.md", text: "", parent: nil)
        let index = try await f.store.createText(name: "Blue index.txt", text: "", parent: nil)
        try await f.store.updateAnnotation(entry.id, patch: .note("Blue notebook"), session: f.session)
        let named = try await f.store.search("blue", kinds: [.text])
        XCTAssertEqual(Set(named.map(\.id)), [entry.id, index.id])
        let folders = try await f.store.search("blue", kinds: [.folder])
        XCTAssertTrue(folders.isEmpty)
        _ = try await f.store.transfer([entry.id], to: shelf.id, copy: false)
        try await f.store.updateAnnotation(entry.id, patch: .note("Green notebook"), session: f.session)
        let blue = try await f.store.search("blue", kinds: [.text])
        XCTAssertEqual(blue.map(\.id), [index.id])
        try await f.store.moveToTrash([shelf.id])
        let hidden = try await f.store.search("green", kinds: [.text])
        XCTAssertTrue(hidden.isEmpty)
        _ = try await f.store.restoreFromTrash([shelf.id])
        let reopened = try await coldOpen(f)
        let visible = try await reopened.store.search("green", kinds: [.text])
        XCTAssertEqual(visible.map(\.id), [entry.id])
        let locations = try await reopened.store.locations(for: [entry.id])
        XCTAssertEqual(locations[entry.id], "Reading")
    }

    func testFolderCountsAndVisibleSizesTrackCopyDeleteAndRestore() async throws {
        let f = try await fresh()
        let folder = try await f.store.createFolder(name: "Bundle", parent: nil)
        let empty = try await f.store.createFolder(name: "Empty", parent: folder.id)
        let a = try await f.store.importData(Data(repeating: 1, count: 13), name: "A.bin", parent: folder.id)
        _ = try await f.store.importData(Data(), name: "Zero.bin", parent: folder.id)
        let copies = try await f.store.transfer([a.id], to: empty.id, copy: true)
        XCTAssertEqual(copies.count, 1)
        let full = FolderStatistics(files: 3, folders: 1, bytes: 26)
        let first = try await f.store.statistics(of: folder.id)
        XCTAssertEqual(first, full)
        try await f.store.moveToTrash([empty.id])
        let without = try await f.store.statistics(of: folder.id)
        let including = try await f.store.statistics(of: folder.id, includingDeleted: true)
        XCTAssertEqual(without, FolderStatistics(files: 2, folders: 0, bytes: 13))
        XCTAssertEqual(including, full)
        _ = try await f.store.restoreFromTrash([empty.id])
        let reopened = try await coldOpen(f)
        let counted = try await reopened.store.statistics(of: folder.id)
        let children = try await reopened.store.childCounts()
        XCTAssertEqual(counted, full); XCTAssertEqual(children[folder.id], 3); XCTAssertEqual(children[empty.id], 1)
    }

    func testImportCapturedAndFileSourcesWithSameNamePreservesBothPayloads() async throws {
        let f = try await fresh()
        let borrowed = f.root.appendingPathComponent("picker-one.txt"), local = f.root.appendingPathComponent("picker-two.txt")
        try Data("captured".utf8).write(to: borrowed)
        try Data("separate".utf8).write(to: local)
        let captured = try XCTUnwrap(VaultImportSource.capturingSmallFile(borrowed, named: "Report.txt"))
        try FileManager.default.removeItem(at: borrowed) // A provider's temporary URL no longer exists.
        let result = try await f.store.importSources([captured, .file(local, name: "Report.txt")], parent: nil, session: f.session)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.items.count, 2); XCTAssertEqual(Set(result.items.map(\.name)).count, 2)
        let first = try XCTUnwrap(result.items.first), second = try XCTUnwrap(result.items.last)
        XCTAssertEqual(first.name, "Report.txt"); XCTAssertNotEqual(second.id, first.id)
        let reopened = try await coldOpen(f)
        let x = try await body(first.id, in: reopened), y = try await body(second.id, in: reopened)
        XCTAssertEqual(x, Data("captured".utf8)); XCTAssertEqual(y, Data("separate".utf8))
        XCTAssertEqual(try Data(contentsOf: local), y)
    }

    func testRemovingOneAlbumReferenceLeavesSecondAlbumAndOriginalIntact() async throws {
        let f = try await fresh()
        let one = try await f.store.createText(name: "One.txt", text: "original", parent: nil)
        let two = try await f.store.createText(name: "Two.txt", text: "another", parent: nil)
        let a = PlaylistReference(item: one.id), b = PlaylistReference(item: two.id)
        var shelf = FileAlbum(name: "Shelf", entries: [b, a])
        let inside = FileAlbum(name: "Inside", parentID: shelf.id, entries: [a])
        shelf.setStyle(AlbumShortcutStyle(source: a, alias: "Alias in shelf"))
        try await f.store.savePlaylists([shelf, inside], session: f.session)
        shelf.remove([a])
        try await f.store.savePlaylists([shelf, inside], session: f.session)
        let reopened = try await coldOpen(f)
        let saved = try await reopened.store.playlists()
        let parent = try XCTUnwrap(saved.first { $0.id == shelf.id })
        let child = try XCTUnwrap(saved.first { $0.id == inside.id })
        XCTAssertEqual(parent.entries, [b]); XCTAssertNil(parent.style(for: a))
        XCTAssertEqual(child.entries, [a]); XCTAssertEqual(child.parentID, parent.id)
        let data = try await body(one.id, in: reopened)
        XCTAssertEqual(data, Data("original".utf8))
    }

    func testOpenWithPreferenceSurvivesDescriptionEditsThenReturnsToUsualKind() async throws {
        let f = try await fresh()
        let item = try await f.store.importData(Data("plain bytes".utf8), name: "Notes.dat", parent: nil)
        try await f.store.updateAnnotation(item.id, patch: .openAs(.text), session: f.session)
        try await f.store.updateAnnotation(item.id, patch: .note("Travel"), session: f.session)
        let reopened = try await coldOpen(f)
        let chosen = try await reopened.store.item(item.id)
        XCTAssertEqual(chosen.kind, .document); XCTAssertEqual(chosen.annotation?.openAs, FileKind.text.rawValue)
        XCTAssertEqual(chosen.annotation?.note, "Travel")
        try await reopened.store.updateAnnotation(item.id, patch: .openAs(nil), session: reopened.session)
        let after = try await reopened.store.item(item.id)
        XCTAssertNil(after.annotation?.openAs); XCTAssertEqual(after.annotation?.note, "Travel")
        let unchanged = try await body(item.id, in: reopened)
        XCTAssertEqual(unchanged, Data("plain bytes".utf8))
    }

    func testUserExportCopiesOnlyVisibleTreeAndRemainsIndependent() async throws {
        let f = try await fresh()
        let folder = try await f.store.createFolder(name: "Bundle", parent: nil)
        _ = try await f.store.createFolder(name: "Empty", parent: folder.id)
        let file = try await f.store.createText(name: "Note.txt", text: "exported edition", parent: folder.id)
        let hidden = try await f.store.createText(name: "Removed.txt", text: "trash only", parent: folder.id)
        try await f.store.moveToTrash([hidden.id])
        let external = f.root.appendingPathComponent("Export")
        try await f.store.exportDecrypted(to: external, session: f.session)
        let files = external.appendingPathComponent("Bundle")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: files.path)), ["Empty", "Note.txt"])
        let empty = try FileManager.default.contentsOfDirectory(atPath: files.appendingPathComponent("Empty").path)
        XCTAssertTrue(empty.isEmpty)
        try await f.store.saveText(file.id, text: "new internal edition", session: f.session)
        let reopened = try await coldOpen(f)
        let internalBytes = try await body(file.id, in: reopened)
        XCTAssertEqual(internalBytes, Data("new internal edition".utf8))
        XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent("Note.txt")), Data("exported edition".utf8))
        let retired = try await reopened.store.trashedItems()
        XCTAssertEqual(retired.map(\.id), [hidden.id])
    }
}
