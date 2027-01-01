import Foundation
import XCTest
@testable import FileManagerCore

/// Interactions across public storage commands, not private vault setup or test doubles.
final class ComprehensiveExplorerCoreTests: XCTestCase {
    private struct Home {
        let base: URL
        init() { base = FileManager.default.temporaryDirectory.appendingPathComponent("ExplorerScenarios-" + UUID().uuidString, isDirectory: true) }
        func store() -> PublicStore { PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash")) }
        func clean() { try? FileManager.default.removeItem(at: base) }
        func bytes(_ path: String) throws -> Data { try Data(contentsOf: store().fileURL(path)) }
        func exists(_ path: String) throws -> Bool { FileManager.default.fileExists(atPath: try store().fileURL(path).path) }
    }

    func testMoveIntoCollisionKeepsBothFilesAndMoveIdentityAfterReopen() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let from = try await s.savePublication(Data([10,11]), named: "Route.gpx", in: "Documents")
        let resident = try await s.savePublication(Data([20]), named: "Route.gpx", in: "Projects")
        let moved = try await s.transferPublication(from.path, to: "Projects", copy: false, expectedIdentity: from.identity)
        XCTAssertNotEqual(moved.path, resident.path); XCTAssertEqual(moved.identity, from.identity)
        XCTAssertFalse(try h.exists(from.path))
        let reopen = h.store(); try await reopen.prepare()
        let files = try await reopen.list("Projects")
        XCTAssertEqual(Set(files.map(\.path)), Set([resident.path, moved.path]))
        XCTAssertEqual(try h.bytes(resident.path), Data([20])); XCTAssertEqual(try h.bytes(moved.path), Data([10,11]))
        let originals = try reopen.findAlbumOriginals([from.identity, resident.identity])
        XCTAssertEqual(originals[from.identity], moved.path); XCTAssertEqual(originals[resident.identity], resident.path)
    }

    func testDuplicateAncestorAndSelectedChildOnceAndEditTheCopyIndependently() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let folder = try await s.createFolder("Field Notes", in: "Projects")
        let sub = try await s.createFolder("Day 1", in: folder)
        let first = try await s.save(Data("Original".utf8), named: "notes.txt", in: sub)
        let copies = try await s.duplicate([first, folder, sub])
        XCTAssertEqual(copies.count, 1)
        let copy = try XCTUnwrap(copies.first); XCTAssertNotEqual(copy, folder)
        let copyDoc = copy + "/Day 1/notes.txt"
        _ = try await s.writeText("Only the copy changed", path: copyDoc)
        XCTAssertEqual(try h.bytes(first), Data("Original".utf8))
        XCTAssertEqual(try h.bytes(copyDoc), Data("Only the copy changed".utf8))
        let summary = try await s.statistics(copy)
        XCTAssertEqual(summary.files, 1); XCTAssertEqual(summary.folders, 1)
    }

    func testTrashFolderAndSelectedDescendantOnceRestoreBesideOccupiedDirectory() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let folder = try await s.createFolder("Receipts", in: "Projects")
        let sub = try await s.createFolder("March", in: folder)
        let child = try await s.save(Data([0,128,255]), named: "scan.bin", in: sub)
        _ = try await s.save(Data(), named: "empty.txt", in: folder)
        let ids = try await s.moveToTrash([folder, sub, child])
        XCTAssertEqual(ids.count, 1); let id = try XCTUnwrap(ids.first)
        XCTAssertFalse(try h.exists(child))
        let reopen = h.store(); try await reopen.prepare()
        let entries = try await reopen.trashedItems()
        XCTAssertEqual(entries.map(\.originalPath), [folder]); XCTAssertEqual(entries.first?.folder, true)
        let stats = try await reopen.statistics(trashed: id)
        XCTAssertEqual(stats.files, 2); XCTAssertEqual(stats.folders, 1); XCTAssertEqual(stats.bytes, 3)
        let replacement = try await reopen.createFolder("Receipts", in: "Projects")
        _ = try await reopen.save(Data([9]), named: "resident.bin", in: replacement)
        let paths = try await reopen.restoreFromTrash([id]); XCTAssertEqual(paths.count, 1)
        let restored = try XCTUnwrap(paths.first); XCTAssertNotEqual(restored, replacement)
        XCTAssertEqual(try h.bytes(restored + "/March/scan.bin"), Data([0,128,255]))
        XCTAssertEqual(try h.bytes(restored + "/empty.txt"), Data())
        XCTAssertEqual(try h.bytes(replacement + "/resident.bin"), Data([9]))
        let remaining = try await reopen.trashedItems(); XCTAssertTrue(remaining.isEmpty)
    }

    func testRestoreWithoutFormerParentUsesRootAndNeverClobbersSameNamedFile() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let folder = try await s.createFolder("Transient", in: "Documents")
        let file = try await s.save(Data("rescued".utf8), named: "note.txt", in: folder)
        let gone = try await s.moveToTrash([file])
        let parentGone = try await s.moveToTrash([folder])
        let rootFile = try await s.save(Data("existing".utf8), named: "note.txt", in: "")
        let restored = try await s.restoreFromTrash(gone); let recovered = try XCTUnwrap(restored.first)
        XCTAssertEqual(PublicStore.parent(of: recovered), ""); XCTAssertNotEqual(recovered, rootFile)
        XCTAssertEqual(try h.bytes(rootFile), Data("existing".utf8))
        XCTAssertEqual(try h.bytes(recovered), Data("rescued".utf8))
        let left = try await s.trashedItems(); XCTAssertEqual(Set(left.map(\.id)), Set(parentGone))
    }

    func testBatchRenameCyclesPreserveEachNoteAndConflictingBatchChangesNothing() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        for name in ["One", "Two", "Three"] {
            _ = try await s.save(Data(name.utf8), named: name + ".txt", in: "Projects")
        }
        _ = try await s.rename([("Projects/One.txt","Two.txt"),("Projects/Two.txt","Three.txt"),("Projects/Three.txt","One.txt")])
        let wanted = ["One":"Three","Two":"One","Three":"Two"]
        do {
            _ = try await s.rename([("Projects/One.txt","New.txt"),("Projects/Two.txt","Three.txt")])
            XCTFail("A rename into the unselected resident must fail")
        } catch { XCTAssertEqual(error as? FMError, .nameTaken) }
        let reopened = h.store(); try await reopened.prepare()
        let entries = try await reopened.list("Projects"); XCTAssertEqual(Set(entries.map(\.name)), ["One.txt","Two.txt","Three.txt"])
        for (name, body) in wanted { XCTAssertEqual(try h.bytes("Projects/" + name + ".txt"), Data(body.utf8)) }
    }

    func testStaleEditorCannotOverwriteASecondSaveAndIdenticalSaveKeepsIdentity() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let old = Data("draft".utf8), fresh = "A revised note\nLine 2"
        let p = try await s.savePublication(old, named: "Draft.txt", in: "Documents")
        let written = try await s.writeText(fresh, path: p.path, expectedDigest: Checksum.sha256(old), expectedIdentity: p.identity)
        let id = try XCTUnwrap(written.1)
        let identical = try await s.writeText(fresh, path: p.path, expectedDigest: Checksum.sha256(Data(fresh.utf8)), expectedIdentity: id)
        XCTAssertEqual(identical.0, id); XCTAssertEqual(identical.1, id)
        do {
            _ = try await s.writeText("stale edit", path: p.path, expectedDigest: Checksum.sha256(old))
            XCTFail("Conflicting editor must not erase the saved revision")
        } catch { XCTAssertEqual(error as? FMError, .conflict) }
        XCTAssertEqual(try h.bytes(p.path), Data(fresh.utf8))
    }

    func testSearchInFolderAfterMoveAndTrashNeverLeaksSiblingsOrTrashedFiles() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let branch = try await s.createFolder("Nested", in: "Projects")
        let moving = try await s.save(Data([1]), named: "Map log.txt", in: branch)
        let other = try await s.save(Data([2]), named: "Map outside.txt", in: "Documents")
        let nontext = try await s.save(Data([3]), named: "Map still.png", in: branch)
        let first = try await s.search("map", in: "Projects", kinds: [.text])
        XCTAssertEqual(first.map(\.path), [moving])
        let everywhere = try await s.search("MAP", kinds: [.text]); XCTAssertEqual(Set(everywhere.map(\.path)), [moving, other])
        let moved = try await s.transfer(moving, to: "Documents", copy: false)
        let oldSearch = try await s.search("map", in: "Projects"); XCTAssertEqual(oldSearch.map(\.path), [nontext])
        let removed = try await s.moveToTrash([other]); let next = try await s.search("MAP", kinds: [.text])
        XCTAssertEqual(next.map(\.path), [moved])
        _ = try await s.restoreFromTrash(removed)
        let last = try await s.search("map", in: "Documents", kinds: [.text]); XCTAssertEqual(Set(last.map(\.path)), [other,moved])
    }

    func testFolderPickerListingAndSearchReflectMoveWithNoFileNamedLikeFolder() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let alpha = try await s.createFolder("Alpha Project", in: "Projects")
        let target = try await s.createFolder("Journey Alpha", in: alpha)
        let namesake = try await s.save(Data([1]), named: "Journey Alpha.txt", in: "Documents")
        _ = try await s.save(Data([42]), named: "Inside.txt", in: target)
        let old = try await s.folders(in: alpha); XCTAssertEqual(old.map(\.path), [target])
        let moved = try await s.transfer(target, to: "Documents", copy: false)
        let dirs = try await s.searchFolders("Journey Alpha"); XCTAssertEqual(dirs.map(\.path), [moved])
        let after = try await s.folders(in: alpha); XCTAssertTrue(after.isEmpty)
        let both = try await s.search("Journey Alpha", in: "Documents")
        XCTAssertEqual(Set(both.map(\.path)), [namesake, moved])
        XCTAssertEqual(try h.bytes(moved + "/Inside.txt"), Data([42]))
    }

    func testExportedFileWithSameNameDoesNotInheritOrDisplaceAStoredAlbumIdentity() async throws {
        let h = Home(); defer { h.clean() }
        let s = h.store(); try await s.prepare()
        let p = try await s.savePublication(Data([8,9]), named: "Cover.jpg", in: "Pictures")
        let copy = try await s.transferPublication(p.path, to: "Projects", copy: true)
        XCTAssertNotEqual(copy.identity, p.identity)
        let renamed = try await s.rename(p.path, to: "Front.jpg", expectedIdentity: p.identity)
        let replacement = try await s.savePublication(Data([1]), named: "Cover.jpg", in: "Pictures")
        let paths = try s.findAlbumOriginals([p.identity, copy.identity, replacement.identity])
        XCTAssertEqual(paths[p.identity], renamed); XCTAssertEqual(paths[copy.identity], copy.path); XCTAssertEqual(paths[replacement.identity], replacement.path)
        XCTAssertEqual(try h.bytes(renamed), try h.bytes(copy.path)); XCTAssertNotEqual(try h.bytes(renamed), try h.bytes(replacement.path))
    }
}
