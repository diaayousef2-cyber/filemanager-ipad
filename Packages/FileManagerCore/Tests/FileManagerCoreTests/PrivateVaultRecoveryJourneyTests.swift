import Foundation
import XCTest
import FileManagerCore

/// User-operated backups, restores and imports using only the ordinary public store API.
/// Each test has its own synthetic vault and drives. The source and restorations
/// intentionally use separate memory keystores and the owner's known *test* PIN.
final class PrivateVaultRecoveryJourneyTests: XCTestCase {
    private struct Sandbox {
        let parent: URL
        let drive: URL
        let keys: MemoryDeviceKeyStore
        let vault: VaultStore
        let session: UUID
    }

    private func startVault() async throws -> Sandbox {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let drive = parent.appendingPathComponent("Drive", isDirectory: true)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: parent) }
        let keys = MemoryDeviceKeyStore()
        let vault = VaultStore(root: parent.appendingPathComponent("Source"), keys: keys)
        let token = try await vault.setupSession(passcode: "2468")
        return Sandbox(parent: parent, drive: drive, keys: keys, vault: vault, session: token)
    }

    private func backup(_ s: Sandbox) async throws -> URL {
        let result = try await s.vault.backup(into: s.drive, session: s.session)
        XCTAssertEqual(result.damaged, []); XCTAssertEqual(result.skippedLists, [])
        return result.folder
    }

    private func restored(_ s: Sandbox, from folder: URL, named name: String) async throws -> (VaultStore, UUID) {
        let fresh = VaultStore(root: s.parent.appendingPathComponent(name), keys: MemoryDeviceKeyStore())
        let result = try await fresh.restoreSession(from: folder, passcode: "2468")
        XCTAssertFalse(result.report.incomplete); XCTAssertEqual(result.report.missing, [])
        XCTAssertEqual(result.report.lists, [])
        return (fresh, result.session)
    }

    private func bytes(_ id: UUID, in vault: VaultStore, session: UUID) async throws -> Data {
        let reader = try await vault.reader(for: id, session: session)
        let value = Result { try reader.all() }
        await vault.release(reader)
        return try value.get()
    }

    func testFullBackupRestoresOriginalVersionsAlbumAndDescriptionsAfterTheLiveFileChanges() async throws {
        let s = try await startVault()
        let folder = try await s.vault.createFolder(name: "Conference", parent: nil)
        let main = try await s.vault.createText(name: "Schedule.txt", text: "9 AM", parent: folder.id)
        let spare = try await s.vault.importData(Data(), name: "Empty.txt", parent: folder.id)
        try await s.vault.updateAnnotation(main.id, patch: .note("Room 17"), session: s.session)
        let order = [PlaylistReference(item: spare.id), PlaylistReference(item: main.id)]
        let album = FileAlbum(name: "Agenda", entries: order)
        try await s.vault.savePlaylists([album], session: s.session)
        let saved = try await backup(s)
        try await s.vault.saveText(main.id, text: "12 PM", session: s.session)
        try await s.vault.rename(main.id, name: "Changed.txt", session: s.session)
        try await s.vault.updateAnnotation(main.id, patch: .note("Room 25"), session: s.session)
        try await s.vault.moveToTrash([spare.id], session: s.session)
        let (copy, token) = try await restored(s, from: saved, named: "Restored")
        let rows = try await copy.list(parent: folder.id), albums = try await copy.playlists()
        XCTAssertEqual(Set(rows.map(\.id)), [main.id, spare.id])
        XCTAssertEqual(rows.first { $0.id == main.id }?.name, "Schedule.txt"); XCTAssertEqual(albums, [album])
        let found = try await copy.search("Room 17"), annotations = try await copy.itemAnnotations(for: [main.id])
        XCTAssertEqual(found.map(\.id), [main.id]); XCTAssertEqual(annotations[main.id]?.note, "Room 17")
        let oldBytes = try await bytes(main.id, in: copy, session: token), empty = try await bytes(spare.id, in: copy, session: token)
        XCTAssertEqual(oldBytes, Data("9 AM".utf8)); XCTAssertEqual(empty, Data())
        let live = try await bytes(main.id, in: s.vault, session: s.session)
        XCTAssertEqual(live, Data("12 PM".utf8))
    }

    func testIncrementalBackupPersistsMovedRenamedItemWithoutWritingItsUnchangedPayloadAgain() async throws {
        let s = try await startVault()
        let inbox = try await s.vault.createFolder(name: "Inbox", parent: nil)
        let dest = try await s.vault.createFolder(name: "Archives", parent: nil)
        let item = try await s.vault.createText(name: "Article.txt", text: "First and last edition.", parent: inbox.id)
        let saved = try await backup(s)
        _ = try await s.vault.transfer([item.id], to: dest.id, copy: false)
        try await s.vault.rename(item.id, name: "Retained.md")
        try await s.vault.updateAnnotation(item.id, patch: .note("index entry"), session: s.session)
        let candidate = try await s.vault.backupToUpdate(in: saved, session: s.session), update = try XCTUnwrap(candidate)
        XCTAssertEqual(update.added, 0); XCTAssertEqual(update.bytes, 0); XCTAssertEqual(update.removed, 0)
        let updated = try await s.vault.updateBackup(update)
        XCTAssertEqual(updated.updated, 0, "Metadata-only moves must not rewrite the media object")
        XCTAssertEqual(updated.damaged, []); XCTAssertEqual(updated.skippedLists, [])
        // An update can date-stamp the backup with a new folder name; Settings gives the user this returned location.
        let (copy, token) = try await restored(s, from: updated.folder, named: "Restored update")
        let old = try await copy.list(parent: inbox.id), current = try await copy.list(parent: dest.id)
        XCTAssertTrue(old.isEmpty); XCTAssertEqual(current.map(\.name), ["Retained.md"]); XCTAssertEqual(current.map(\.id), [item.id])
        let located = try await copy.search("index entry"); XCTAssertEqual(located.map(\.id), [item.id])
        let data = try await bytes(item.id, in: copy, session: token); XCTAssertEqual(data, Data("First and last edition.".utf8))
    }

    func testRepeatedRestoresAreIndependentAndNeverWriteBackIntoTheBackup() async throws {
        let s = try await startVault()
        let item = try await s.vault.createText(name: "Plan.txt", text: "Snapshot", parent: nil)
        let saved = try await backup(s)
        let (first, one) = try await restored(s, from: saved, named: "First restore")
        try await first.saveText(item.id, text: "Only in first restored library", session: one)
        try await first.rename(item.id, name: "Edited first.txt")
        await first.lock()
        let (second, two) = try await restored(s, from: saved, named: "Second restore")
        let secondRows = try await second.list(parent: nil), sourceRows = try await s.vault.list(parent: nil)
        XCTAssertEqual(secondRows.map(\.name), ["Plan.txt"]); XCTAssertEqual(sourceRows.map(\.name), ["Plan.txt"])
        let secondData = try await bytes(item.id, in: second, session: two)
        let sourceData = try await bytes(item.id, in: s.vault, session: s.session)
        XCTAssertEqual(secondData, Data("Snapshot".utf8)); XCTAssertEqual(sourceData, secondData)
        let oneAgain = try await first.unlockSession(passcode: "2468")
        let firstData = try await bytes(item.id, in: first, session: oneAgain)
        XCTAssertEqual(firstData, Data("Only in first restored library".utf8))
        let changed = try await first.item(item.id); XCTAssertEqual(changed.name, "Edited first.txt")
    }

    func testBatchImportKeepsReadableFilesAndRetryAddsOnlyTheMissingSource() async throws {
        let s = try await startVault()
        let target = try await s.vault.createFolder(name: "Imports", parent: nil)
        let names = ["A.txt", "B.txt", "C.txt"]
        let inputs = names.map { s.parent.appendingPathComponent($0) }
        try Data("a".utf8).write(to: inputs[0]); try Data("c".utf8).write(to: inputs[2])
        let result = try await s.vault.importFiles(inputs, parent: target.id, session: s.session)
        XCTAssertEqual(result.items.map(\.name), ["A.txt", "C.txt"])
        XCTAssertEqual(result.failures.map(\.name), ["B.txt"])
        let before = Set(result.items.map(\.id))
        try Data("b".utf8).write(to: inputs[1])
        let retry = try await s.vault.importFiles([inputs[1]], parent: target.id, session: s.session)
        XCTAssertTrue(retry.failures.isEmpty); XCTAssertEqual(retry.items.map(\.name), ["B.txt"])
        for input in inputs { try FileManager.default.removeItem(at: input) }
        await s.vault.lock()
        let reopened = VaultStore(root: s.parent.appendingPathComponent("Source"), keys: s.keys)
        let token = try await reopened.unlockSession(passcode: "2468")
        let rows = try await reopened.list(parent: target.id)
        XCTAssertEqual(rows.count, 3); XCTAssertEqual(Set(rows.map(\.name)), Set(names))
        XCTAssertEqual(Set(rows.filter { $0.name != "B.txt" }.map(\.id)), before)
        for row in rows {
            let data = try await bytes(row.id, in: reopened, session: token)
            XCTAssertEqual(data, Data(row.name.prefix(1).lowercased().utf8))
        }
    }

    func testAFilePickerCopyIsReadableAtCrossingAndEndOffsetsAfterRemovingItsExternalSource() async throws {
        let s = try await startVault()
        let block = 1_048_576, size = 1_048_576 + 7_111
        var sample = Data(count: size)
        sample.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for i in out.indices { out[i] = UInt8(truncatingIfNeeded: i * 37 + (i / 251) * 13) }
        }
        let input = s.parent.appendingPathComponent("Capture.dat"); try sample.write(to: input)
        let folder = try await s.vault.createFolder(name: "Portable", parent: nil)
        let item = try await s.vault.importFile(input, parent: folder.id)
        let copy = try await s.vault.transfer([item.id], to: nil, copy: true)
        let second = try XCTUnwrap(copy.first); XCTAssertNotEqual(second.id, item.id)
        try FileManager.default.removeItem(at: input)
        await s.vault.lock()
        let reopened = VaultStore(root: s.parent.appendingPathComponent("Source"), keys: s.keys)
        let token = try await reopened.unlockSession(passcode: "2468")
        for file in [second.id, item.id] {
            let r = try await reopened.reader(for: file, session: token)
            for (offset, wanted) in [(size - 17, 48), (0, 13), (block - 43, 152), (size, 25), (block + 7, 183), (90, 0)] {
                let decoded = try r.read(offset: UInt64(offset), count: wanted)
                XCTAssertEqual(decoded, sample.subdata(in: offset..<min(size, offset + wanted)))
            }
            await reopened.release(r)
        }
    }

    func testRestoringAUserSelectionContainingParentAndIndividuallyTrashedChildRebuildsTheTree() async throws {
        let s = try await startVault()
        let trunk = try await s.vault.createFolder(name: "Trip", parent: nil)
        let nested = try await s.vault.createFolder(name: "Docs", parent: trunk.id)
        let a = try await s.vault.createText(name: "Receipt.txt", text: "Selected", parent: nested.id)
        let b = try await s.vault.createText(name: "Seat.txt", text: "Sibling", parent: nested.id)
        try await s.vault.moveToTrash([a.id], session: s.session)
        try await s.vault.moveToTrash([trunk.id], session: s.session)
        let removed = try await s.vault.trashedItems()
        XCTAssertEqual(Set(removed.map(\.id)), [a.id, trunk.id])
        _ = try await s.vault.restoreFromTrash([a.id, trunk.id, a.id], session: s.session)
        let rows = try await s.vault.list(parent: nested.id), top = try await s.vault.list(parent: nil)
        XCTAssertEqual(Set(rows.map(\.id)), [a.id, b.id]); XCTAssertEqual(top.map(\.id), [trunk.id])
        let chain = try await s.vault.ancestors(of: a.id)
        XCTAssertEqual(chain.map(\.id), [trunk.id, nested.id])
        let data = try await bytes(a.id, in: s.vault, session: s.session); XCTAssertEqual(data, Data("Selected".utf8))
        let trash = try await s.vault.trashedItems(); XCTAssertTrue(trash.isEmpty)
    }

    func testNestedAlbumAliasAndLoopRemainIndependentOfAnOriginalAndASecondAlbumAfterRestore() async throws {
        let s = try await startVault()
        // Only metadata is under test here; no claim that these bytes are a playable film.
        let clip = try await s.vault.importData(Data([7, 8, 9]), name: "Practice.mp4", parent: nil)
        let ref = PlaylistReference(item: clip.id)
        let originalLoop = ABLoop(start: 1, end: 3), personalLoop = ABLoop(start: 7, end: 11)
        try await s.vault.updateAnnotation(clip.id, patch: .alwaysLoop(originalLoop), session: s.session)
        let parent = FileAlbum(name: "Lessons")
        var first = FileAlbum(name: "Rehearsal", parentID: parent.id, entries: [ref])
        var style = AlbumShortcutStyle(source: ref, alias: "Ending")
        style.alwaysLoop = personalLoop; first.setStyle(style)
        let plain = FileAlbum(name: "Review", parentID: parent.id, entries: [ref])
        try await s.vault.savePlaylists([parent, first, plain], session: s.session)
        let saved = try await backup(s), (clean, token) = try await restored(s, from: saved, named: "Restored lessons")
        var albums = try await clean.playlists()
        let ix = try XCTUnwrap(albums.firstIndex { $0.id == first.id }), other = try XCTUnwrap(albums.first { $0.id == plain.id })
        XCTAssertEqual(albums[ix].parentID, parent.id); XCTAssertEqual(other.parentID, parent.id)
        var kept = try XCTUnwrap(albums[ix].style(for: ref))
        XCTAssertEqual(kept.alias, "Ending"); XCTAssertEqual(kept.alwaysLoop, personalLoop); XCTAssertNil(other.style(for: ref))
        kept.alwaysLoop = nil; albums[ix].setStyle(kept); try await clean.savePlaylists(albums, session: token)
        let stored = try await clean.playlists(), original = try await clean.itemAnnotations(for: [clip.id])
        XCTAssertEqual(stored.first { $0.id == first.id }?.style(for: ref)?.alias, "Ending")
        XCTAssertNil(stored.first { $0.id == first.id }?.style(for: ref)?.alwaysLoop)
        XCTAssertEqual(original[clip.id]?.alwaysLoop, originalLoop)
        XCTAssertEqual(stored.first { $0.id == plain.id }?.entries, [ref])
        let item = try await clean.item(clip.id); XCTAssertEqual(item.name, "Practice.mp4")
    }
}
