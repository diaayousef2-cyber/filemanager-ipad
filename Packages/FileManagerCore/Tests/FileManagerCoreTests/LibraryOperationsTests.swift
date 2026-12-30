import XCTest
import Foundation
@testable import FileManagerCore

/// Recently Deleted, batch operations and naming in both libraries.
final class LibraryOperationsTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func vault() async throws -> VaultStore {
        let store = VaultStore(root: scratch.appendingPathComponent("Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        return store
    }
    private func isConflict(_ error: Error) -> Bool {
        guard let error = error as? FMError else { return false }
        return error == .nameTaken || error == .conflict
    }

    // MARK: Private library

    func testVaultTrashHidesRestoresAndPurges() async throws {
        let store = try await vault()
        let folder = try await store.createFolder(name: "Trip", parent: nil)
        let inside = try await store.importData(Data("a".utf8), name: "a.txt", parent: folder.id)
        let loose = try await store.importData(Data("b".utf8), name: "b.txt", parent: nil)
        try await store.moveToTrash([folder.id])
        let rootNames = try await store.list(parent: nil).map(\.name)
        XCTAssertEqual(rootNames, ["b.txt"])
        let files = try await store.allFiles().map(\.id)
        XCTAssertEqual(files, [loose.id])
        let found = try await store.search("a.txt")
        XCTAssertTrue(found.isEmpty)
        let counts = try await store.childCounts()
        XCTAssertNil(counts[folder.id])
        let isVisible = await store.isVisible(inside.id)
        XCTAssertFalse(isVisible)
        let trashed = try await store.trashedItems().map(\.id)
        XCTAssertEqual(trashed, [folder.id])
        let restored = try await store.restoreFromTrash([folder.id])
        XCTAssertEqual(restored.map(\.name), ["Trip"])
        let back = try await store.list(parent: folder.id).map(\.id)
        XCTAssertEqual(back, [inside.id])

        // An item restored after its folder was deleted goes to the top level.
        try await store.moveToTrash([inside.id]); try await store.moveToTrash([folder.id])
        let orphan = try await store.restoreFromTrash([inside.id])
        XCTAssertEqual(orphan.map(\.id), [inside.id])
        XCTAssertNil(try XCTUnwrap(orphan.first).parent)

        // A name taken in the meantime receives a numbered suffix.
        try await store.moveToTrash([loose.id])
        _ = try await store.importData(Data("new".utf8), name: "b.txt", parent: nil)
        let renamed = try await store.restoreFromTrash([loose.id])
        XCTAssertEqual(renamed.first?.name, "b (1).txt")

        // Expired items are purged; recent ones stay.
        let none = try await store.purgeTrash(olderThan: Date().addingTimeInterval(-86_400))
        XCTAssertEqual(none, 0)
        let purged = try await store.purgeTrash(olderThan: Date().addingTimeInterval(1))
        XCTAssertEqual(purged, 1)
        let remaining = try await store.trashedItems()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPermanentDeleteRevokesOnlyItsReaders() async throws {
        let store = try await vault()
        let keep = try await store.importData(Data(repeating: 1, count: 4096), name: "keep.bin", parent: nil)
        let drop = try await store.importData(Data(repeating: 2, count: 4096), name: "drop.bin", parent: nil)
        let kept = try await store.reader(for: keep.id), dropped = try await store.reader(for: drop.id)
        try await store.moveToTrash([drop.id])
        try await store.deletePermanently([drop.id])
        XCTAssertThrowsError(try dropped.read(offset: 0, count: 1))
        XCTAssertEqual(try kept.read(offset: 0, count: 4), Data(repeating: 1, count: 4))
        let blobs = try FileManager.default.contentsOfDirectory(atPath: scratch.appendingPathComponent("Index").path).filter { $0.hasSuffix(".dat") && UUID(uuidString: String($0.dropLast(4))) != nil }
        XCTAssertEqual(blobs.count, 1, "the deleted item's encrypted data is removed")
        let orphans = try await store.unreferencedData()
        XCTAssertEqual(orphans.files, 0)
    }

    func testBatchImportKeepsFilesFinishedBeforeCancellation() async throws {
        let store = try await vault()
        let sources = try (0..<40).map { index -> URL in
            let url = scratch.appendingPathComponent("file-\(index).txt")
            try Data("payload \(index)".utf8).write(to: url); return url
        }
        let task = Task {
            try await store.importFiles(sources, parent: nil, progress: { done, _ in
                // Called on the importing task: cancel it after 20 files.
                if done == 20 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do { _ = try await task.value; XCTFail("The import should stop when cancelled") }
        catch is CancellationError {}
        let imported = try await store.allFiles()
        XCTAssertEqual(imported.count, 20)
        let all = try await store.importFiles(sources, parent: nil)
        XCTAssertEqual(all.items.count, 40); XCTAssertTrue(all.failures.isEmpty)
        let names = try await store.list(parent: nil).map(\.name)
        XCTAssertEqual(Set(names.map(FileNaming.key)).count, 60, "every name in a folder is distinct")
        XCTAssertTrue(names.contains("file-0 (1).txt"))
    }

    func testDuplicateMoveAndBatchRenameRules() async throws {
        let store = try await vault()
        let outer = try await store.createFolder(name: "Outer", parent: nil)
        let inner = try await store.createFolder(name: "Inner", parent: outer.id)
        let x = try await store.importData(Data("x".utf8), name: "x.txt", parent: nil)
        let y = try await store.importData(Data("y".utf8), name: "y.txt", parent: nil)
        let copies = try await store.duplicate([x.id])
        XCTAssertEqual(copies.map(\.name), ["x copy.txt"])
        let again = try await store.duplicate([copies[0].id])
        XCTAssertEqual(again.map(\.name), ["x copy 2.txt"])
        do { _ = try await store.transfer([outer.id], to: inner.id, copy: false); XCTFail("A folder moved into itself") } catch {}
        let copiedTree = try await store.transfer([outer.id], to: nil, copy: true)
        XCTAssertEqual(copiedTree.map(\.name), ["Outer copy"])
        let copiedChildren = try await store.list(parent: copiedTree[0].id).map(\.name)
        XCTAssertEqual(copiedChildren, ["Inner"])
        // Swapping two names in one update is allowed; a collision is not.
        try await store.rename([x.id: "y.txt", y.id: "x.txt"])
        let swapped = try await store.item(x.id).name
        XCTAssertEqual(swapped, "y.txt")
        do { try await store.rename([x.id: "Z.txt", y.id: "z.txt"]); XCTFail("Colliding names were accepted") }
        catch { XCTAssertTrue(isConflict(error)) }
        // Moving into the same folder is a no-op; moving elsewhere keeps both names.
        let stay = try await store.transfer([x.id], to: nil, copy: false)
        XCTAssertEqual(stay.first?.name, "y.txt")
        _ = try await store.importData(Data("dup".utf8), name: "y.txt", parent: outer.id)
        let moved = try await store.transfer([x.id], to: outer.id, copy: false)
        XCTAssertEqual(moved.first?.name, "y (1).txt")
    }

    // MARK: Public library

    private func publicStore() async throws -> PublicStore {
        let store = PublicStore(root: scratch.appendingPathComponent("Library", isDirectory: true), trash: scratch.appendingPathComponent("Trash", isDirectory: true))
        try await store.prepare()
        return store
    }

    func testPublicRenameCopyAndMove() async throws {
        let store = try await publicStore()
        let path = try await store.save(Data("hello".utf8), named: "notes.txt", in: "Documents")
        let renamed = try await store.rename(path, to: "Notes.txt")
        XCTAssertEqual(renamed, "Documents/Notes.txt")
        let names = try await store.list("Documents").map(\.name)
        XCTAssertEqual(names, ["Notes.txt"])
        let copy = try await store.transfer(["Documents/Notes.txt"], to: "Documents", copy: true)
        XCTAssertEqual(copy, ["Documents/Notes copy.txt"])
        let same = try await store.transfer(["Documents/Notes.txt"], to: "Documents", copy: false)
        XCTAssertEqual(same, ["Documents/Notes.txt"])
        _ = try await store.createFolder("Inside", in: "Documents")
        do { _ = try await store.transfer(["Documents/Inside"], to: "documents/inside", copy: false); XCTFail("A folder moved into itself") } catch {}
        do { _ = try await store.rename("Documents", to: "Docs"); XCTFail("Standard folders must stay") } catch {}
    }

    func testPublicNoteSurvivesTextReplacementAndTrashRestore() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Library"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        let path = try await store.save(Data("old".utf8), named: "note.txt", in: "Documents")
        let note = ItemAnnotation(note: "searchable note")
        try await store.setAnnotation(path, value: note)
        let url = try store.fileURL(path)
        let identity = try XCTUnwrap(PublicFileIdentity.read(url))
        _ = try await store.writeText("updated", path: path, expectedDigest: Checksum.sha256(Data("old".utf8)), expectedIdentity: identity)
        XCTAssertEqual(PublicStore.annotation(at: url), note)
        XCTAssertEqual(try Data(contentsOf: url), Data("updated".utf8))
        let matches = try await store.search("searchable")
        XCTAssertEqual(matches.map(\.path), [path])
        let trash = try await store.moveToTrash([path])
        let restored = try await store.restoreFromTrash(trash)
        XCTAssertEqual(restored, [path])
        XCTAssertEqual(PublicStore.annotation(at: try store.fileURL(path)), note)
    }

    func testDuplicateDeletionRefusesChangedRevisions() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Library"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        let path = try await store.save(Data("old".utf8), named: "file.txt", in: "")
        let items = try await store.list()
        let item = try XCTUnwrap(items.first { $0.path == path })
        let identity = try XCTUnwrap(item.identity)
        let revision = PublicFileRevision(identity: identity, size: item.size, modified: item.modified)
        let url = try store.fileURL(path)
        XCTAssertTrue(revision.matches(url), "A freshly listed file must match its on-disk revision")
        let walked = try await store.allFiles()
        let same = try XCTUnwrap(walked.first { $0.path == path })
        XCTAssertEqual(same.identity, identity, "Folder view and recursive inventory must identify the same file")
        XCTAssertEqual(same.modified, item.modified, "Both views must record exactly the same modification time")
        // A same-sized edit still changes the revision. Set a definite mtime so the
        // assertion doesn't depend on a particular filesystem's timestamp resolution.
        try Data("new".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: item.modified.addingTimeInterval(20)], ofItemAtPath: url.path)
        XCTAssertFalse(revision.matches(url), "Matching byte length is not enough")
        try Data("changed".utf8).write(to: url)
        do { _ = try await store.moveToTrash([path], expected: [path: revision]); XCTFail("Moved a changed file") }
        catch { XCTAssertTrue(isConflict(error)) }
        XCTAssertEqual(try Data(contentsOf: url), Data("changed".utf8))
        let privateStore = try await vault()
        let privateItem = try await privateStore.createText(name: "private.txt", text: "keep", parent: nil)
        do { try await privateStore.moveToTrash([privateItem.id], expectedStorage: [privateItem.id: UUID()]); XCTFail("Moved the wrong storage revision") }
        catch { XCTAssertTrue(isConflict(error)) }
        let visible = await privateStore.isVisible(privateItem.id)
        XCTAssertTrue(visible)
    }

    func testDuplicateTrashRechecksRetainedCopiesInBothLibraries() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Library"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        let bytes = Data("same file bytes".utf8)
        let target = try await store.save(bytes, named: "copy.txt", in: "")
        let keeper = try await store.save(bytes, named: "original.txt", in: "Documents")
        let entries = try await store.allFiles()
        func revision(_ path: String) throws -> PublicFileRevision {
            let entry = try XCTUnwrap(entries.first { $0.path == path })
            return PublicFileRevision(identity: try XCTUnwrap(entry.identity), size: entry.size, modified: entry.modified)
        }
        let targetRev = try revision(target), keptRev = try revision(keeper)
        let guarding = [target: (path: keeper, revision: keptRev)]
        let keeperURL = try store.fileURL(keeper), targetURL = try store.fileURL(target)
        XCTAssertTrue(targetRev.matches(targetURL), "Unchanged recursive target revision")
        XCTAssertTrue(keptRev.matches(keeperURL), "Unchanged recursive keeper revision")
        try Data("replacement, not the original".utf8).write(to: keeperURL)
        do {
            _ = try await store.moveToTrash([target], expected: [target: targetRev], keeping: guarding)
            XCTFail("A changed keeper is not a surviving duplicate")
        } catch { XCTAssertTrue(isConflict(error)) }
        try FileManager.default.removeItem(at: keeperURL)
        do {
            _ = try await store.moveToTrash([target], expected: [target: targetRev], keeping: guarding)
            XCTFail("Moved the last remaining public copy")
        } catch { XCTAssertTrue(isConflict(error)) }
        XCTAssertEqual(try Data(contentsOf: targetURL), bytes)
        let publicTrash = try await store.trashedItems()
        XCTAssertTrue(publicTrash.isEmpty)
        let valid = try await store.save(bytes, named: "another.txt", in: "")
        let validEntry = try await store.list().first { $0.path == valid }
        let kept = try XCTUnwrap(validEntry)
        let current = PublicFileRevision(identity: try XCTUnwrap(kept.identity), size: kept.size, modified: kept.modified)
        XCTAssertTrue(current.matches(try store.fileURL(valid)), "Unchanged folder-list keeper revision")
        let moved = try await store.moveToTrash([target], expected: [target: targetRev], keeping: [target: (valid, current)])
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(try Data(contentsOf: store.fileURL(valid)), bytes)

        let vault = try await self.vault()
        let folder = try await vault.createFolder(name: "Keepers", parent: nil)
        let original = try await vault.importData(bytes, name: "Original", parent: folder.id)
        let copy = try await vault.importData(bytes, name: "Copy", parent: nil)
        let checked = [copy.id: (id: original.id, storage: original.storageID)]
        do {
            try await vault.moveToTrash([folder.id, copy.id], expectedStorage: [copy.id: copy.storageID], keeping: checked)
            XCTFail("Keeper's parent is in the same delete batch")
        } catch { XCTAssertTrue(isConflict(error)) }
        try await vault.moveToTrash([folder.id])
        do {
            try await vault.moveToTrash([copy.id], expectedStorage: [copy.id: copy.storageID], keeping: checked)
            XCTFail("A keeper in Recently Deleted isn't a live copy")
        } catch { XCTAssertTrue(isConflict(error)) }
        let visible = await vault.isVisible(copy.id)
        XCTAssertTrue(visible)
        _ = try await vault.restoreFromTrash([folder.id])
        do {
            try await vault.moveToTrash([copy.id], keeping: [copy.id: (original.id, UUID())])
            XCTFail("Changed content must not count as an identical keeper")
        } catch { XCTAssertTrue(isConflict(error)) }
        let blobName = original.storageID.uuidString.lowercased() + ".dat"
        let files = try XCTUnwrap(FileManager.default.enumerator(at: scratch, includingPropertiesForKeys: nil))
        let blob = try XCTUnwrap(files.compactMap { $0 as? URL }.first { $0.lastPathComponent == blobName })
        let saved = scratch.appendingPathComponent("retained-fixture")
        try FileManager.default.moveItem(at: blob, to: saved)
        do {
            try await vault.moveToTrash([copy.id], expectedStorage: [copy.id: copy.storageID], keeping: checked)
            XCTFail("Inventory alone is not a copy if Files removed the underlying private blob")
        } catch { XCTAssertTrue(isConflict(error)) }
        try FileManager.default.moveItem(at: saved, to: blob)
        try await vault.moveToTrash([copy.id], expectedStorage: [copy.id: copy.storageID], keeping: checked)
        let remaining = try await vault.allFiles().map(\.id)
        XCTAssertEqual(remaining, [original.id])
    }

    #if canImport(Darwin)
    func testScanStampRejectsSameSizeRestoredMtimeAndMismatchedOpenDescriptor() throws {
        let first = scratch.appendingPathComponent("first.bin"), other = scratch.appendingPathComponent("other.bin")
        try Data([1,2,3,4]).write(to: first); try Data([1,2,3,4]).write(to: other)
        let stamp = try DuplicateFileStamp(first), original = try first.resourceValues(forKeys: [.contentModificationDateKey])
        let fd = try FileHandle(forReadingFrom: first), wrong = try FileHandle(forReadingFrom: other)
        defer { try? fd.close(); try? wrong.close() }
        XCTAssertTrue(stamp.matches(first, descriptor: fd.fileDescriptor))
        XCTAssertFalse(stamp.matches(first, descriptor: wrong.fileDescriptor))
        let editor = try FileHandle(forWritingTo: first); try editor.write(contentsOf: Data([4,3,2,1])); try editor.close()
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(original.contentModificationDate)], ofItemAtPath: first.path)
        XCTAssertFalse(stamp.matches(first, descriptor: fd.fileDescriptor))
    }
    #endif

    func testPrivatePackageProtectionAndLaterSameSizeKeeperEdit() async throws {
        let store = try await vault(), bytes = Data([1,3,3,7])
        let page = try await store.createFolder(name: "Arbitrarily renamed", parent: nil)
        let child = try await store.createFolder(name: "pieces", parent: page.id)
        let keeper = try await store.importData(bytes, name: "keeper.bin", parent: nil)
        let target = try await store.importData(bytes, name: "asset.bin", parent: child.id)
        let kr = try await store.reader(for: keeper.id), tr = try await store.reader(for: target.id)
        let observations = [keeper.id: kr.openingRevision, target.id: tr.openingRevision]
        await store.release(kr); await store.release(tr)
        _ = try await store.importData(Data("#EXTM3U".utf8), name: "index.m3u8", parent: page.id)
        let catalog = try await store.duplicateCatalog()
        XCTAssertEqual(Set(catalog.files.map(\.id)), [keeper.id]); XCTAssertEqual(catalog.protectedCount, 2)
        do {
            try await store.moveToTrash([target.id], expectedStorage: [target.id: target.storageID], keeping: [target.id: (keeper.id, keeper.storageID)], scanStamps: observations)
            XCTFail("A playlist added after the scan protects descendants at confirmation")
        } catch { XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("playlist")) }
        let plain = try await store.importData(bytes, name: "plain.txt", parent: nil)
        let rd = try await store.reader(for: plain.id), plainStamp = rd.openingRevision
        await store.release(rd)
        let blob = scratch.appendingPathComponent("Index").appendingPathComponent(keeper.storageID.uuidString.lowercased() + ".dat")
        let before = try blob.resourceValues(forKeys: [.contentModificationDateKey])
        let editor = try FileHandle(forUpdating: blob)
        let end = try editor.seekToEnd(); try editor.seek(toOffset: end - 1)
        let last = try XCTUnwrap(try editor.read(upToCount: 1)?.first)
        try editor.seek(toOffset: end - 1); try editor.write(contentsOf: Data([last ^ 1])); try editor.close()
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(before.contentModificationDate)], ofItemAtPath: blob.path)
        do {
            try await store.moveToTrash([plain.id], expectedStorage: [plain.id: plain.storageID], keeping: [plain.id: (keeper.id, keeper.storageID)], scanStamps: [plain.id: plainStamp, keeper.id: observations[keeper.id]!])
            XCTFail("An externally edited same-sized keeper must not authorize removal")
        } catch { XCTAssertTrue(isConflict(error)) }
        let unchanged = try await store.trashedItems(); XCTAssertTrue(unchanged.isEmpty)
    }

    func testPublicPackageAppearingAfterScanAllowsOtherSelectedFilesToFinish() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Library"), trash: scratch.appendingPathComponent("Trash"))
        try await store.prepare()
        let parent = try await store.createFolder("Renamed stream", in: "Projects")
        let child = try await store.createFolder("nested", in: parent), bytes = Data([3,2,1])
        let target = try await store.save(bytes, named: "media.bin", in: child)
        let keeper = try await store.save(bytes, named: "original.bin", in: "Documents")
        let plain = try await store.save(bytes, named: "plain.bin", in: "Pictures")
        let catalog = try await store.duplicateCatalog()
        let revisions = try Dictionary(uniqueKeysWithValues: catalog.files.map { entry in
            (entry.path, PublicFileRevision(identity: try XCTUnwrap(entry.identity), size: entry.size, modified: entry.modified,
                                            observation: try DuplicateFileStamp(store.fileURL(entry.path))))
        })
        _ = try await store.save(Data("<MPD/>".utf8), named: "not-Play.MPD", in: parent)
        let revised = try await store.duplicateCatalog()
        XCTAssertFalse(revised.files.contains { $0.path == target }); XCTAssertEqual(revised.protectedCount, 2)
        let receipt = try await store.moveDuplicateCopies([target, plain], expected: [target: revisions[target]!, plain: revisions[plain]!],
                                                         keeping: [target: (keeper, revisions[keeper]!), plain: (keeper, revisions[keeper]!)])
        XCTAssertEqual(Set(receipt.moved.keys), [plain]); XCTAssertEqual(Set(receipt.failures.keys), [target])
        XCTAssertEqual(try Data(contentsOf: store.fileURL(target)), bytes); XCTAssertEqual(try Data(contentsOf: store.fileURL(keeper)), bytes)
        let trashed = try await store.trashedItems(); XCTAssertEqual(trashed.map(\.id), [receipt.moved[plain]!])
    }

    func testEncryptedMiddleSamplesNeverDecryptTwoChunksAndStayInsideSource() {
        let span = UInt64(DuplicateReadPlan.sampleBytes), chunk = UInt64(CryptoReader.chunkSize)
        XCTAssertTrue(DuplicateReadPlan.fullFirst(chunk, privateFile: true))
        XCTAssertFalse(DuplicateReadPlan.fullFirst(chunk + 1, privateFile: true))
        XCTAssertTrue(DuplicateReadPlan.fullFirst(3 * span, privateFile: false))
        for i in 1...65_536 {
            let size = chunk + UInt64(i) * 9_973
            let offset = DuplicateReadPlan.middle(size, privateFile: true)
            XCTAssertLessThanOrEqual(offset + span, size); XCTAssertEqual(offset / chunk, (offset + span - 1) / chunk)
        }
    }

    func testPublicTrashRoundTripKeepsMetadata() async throws {
        let store = try await publicStore()
        _ = try await store.createFolder("Trip", in: "Pictures")
        _ = try await store.save(Data([0xFF, 0xD8]), named: "x.jpg", in: "Pictures/Trip")
        _ = try await store.save(Data([0, 0, 0, 0x18]), named: "clip.mp4", in: "Pictures/Trip")
        let choice = ThumbnailChoice(mode: .live, start: 1, end: 5, frames: 5)
        try store.setThumbnail("Pictures/Trip/clip.mp4", choice: choice)
        let ids = try await store.moveToTrash(["Pictures/Trip", "Pictures/Trip/x.jpg"])
        XCTAssertEqual(ids.count, 1, "items inside a deleted folder travel with it")
        let listed = try await store.trashedItems()
        XCTAssertEqual(listed.first?.originalPath, "Pictures/Trip")
        let restored = try await store.restoreFromTrash(ids)
        XCTAssertEqual(restored, ["Pictures/Trip"])
        let clip = try await store.list("Pictures/Trip").first { $0.name == "clip.mp4" }
        XCTAssertEqual(clip?.thumbnail, choice, "metadata kept with the item follows it through Recently Deleted")

        // Restoring when the original folder is gone uses the top level.
        _ = try await store.createFolder("Old", in: "Projects")
        _ = try await store.save(Data("z".utf8), named: "file.txt", in: "Projects/Old")
        let lone = try await store.moveToTrash(["Projects/Old/file.txt"])
        try await store.delete(["Projects/Old"])
        let rescued = try await store.restoreFromTrash(lone)
        XCTAssertEqual(rescued, ["file.txt"])
    }

    func testPublicPurgeRemovesIncompleteEntriesAndSearchSkipsHiddenItems() async throws {
        let store = try await publicStore()
        let broken = scratch.appendingPathComponent("Trash/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let uncertain = scratch.appendingPathComponent("Trash/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: uncertain, withIntermediateDirectories: true)
        for name in [".first", ".second"] { try Data("keep".utf8).write(to: uncertain.appendingPathComponent(name)) }
        // Birth times cannot be backdated on every filesystem. Advance the clock of
        // the real purge instead, checking both sides of its one-day orphan grace.
        let now = Date()
        let fresh = try await store.purgeTrash(olderThan: .distantPast, now: now)
        XCTAssertEqual(fresh, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
        let removed = try await store.purgeTrash(olderThan: .distantPast, now: now.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: uncertain.path)), [".first", ".second"])
        for name in [".first", ".second"] { XCTAssertEqual(try Data(contentsOf: uncertain.appendingPathComponent(name)), Data("keep".utf8)) }
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path))

        _ = try await store.save(Data("v".utf8), named: "visible.txt", in: "Documents")
        let documents = try store.fileURL("Documents")
        try Data("h".utf8).write(to: documents.appendingPathComponent(".hidden.txt"))
        try FileManager.default.createSymbolicLink(at: documents.appendingPathComponent("link.txt"), withDestinationURL: documents.appendingPathComponent("visible.txt"))
        let results = try await store.search("txt").map(\.name)
        XCTAssertEqual(results, ["visible.txt"])
    }

    // MARK: Naming

    func testNamingCountsUpAndStaysWithinLimits() throws {
        func unique(_ name: String, folder: Bool = false, style: FileNaming.Style = .number, taken: [String]) throws -> String {
            let keys = Set(taken.map(FileNaming.key))
            return try FileNaming.unique(name, folder: folder, style: style) { keys.contains(FileNaming.key($0)) }
        }
        XCTAssertEqual(try unique("A (2).txt", taken: ["A (2).txt"]), "A (3).txt")
        XCTAssertEqual(try unique("Clip.mov", style: .copy, taken: ["Clip.mov", "Clip copy.mov"]), "Clip copy 2.mov")
        XCTAssertEqual(try unique("v1.2", folder: true, taken: ["v1.2"]), "v1.2 (1)")
        let long = String(repeating: "x", count: 240) + "          .txt"
        let result = try unique(long, taken: [long])
        XCTAssertLessThanOrEqual(result.utf8.count, 255)
        XCTAssertNoThrow(try PathPolicy.filename(result))
        XCTAssertEqual(PublicStore.topLevel(["a/b", "a", "c", "a/b/c", "c"]), ["a", "c"])
    }
}
