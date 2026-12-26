import Foundation
import XCTest
@testable import FileManagerCore

/// Exercise the updater and the same strict restore used by Settings, not just the presence of a blob.
final class IncrementalBackupCustodyTests: XCTestCase {
    func testAnInterruptedUpdateProvesOnlyItsOwnUnlistedPayloads() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { StorageFaults.hook = nil; try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let original = try await vault.createText(name: "Original.txt", text: "original", parent: nil)
        let backup = try await vault.backup(into: drive), index = backup.folder.appendingPathComponent("Index")
        let abandoned = try await vault.createText(name: "Abandoned.txt", text: "added", parent: nil)
        let target = index.appendingPathComponent(VaultLedger.snapshotName).standardizedFileURL.path
        let proposal = try await vault.backupToUpdate(in: drive)
        StorageFaults.hook = { step in
            if case .rename(_, let to) = step, to.standardizedFileURL.path == target {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        do { _ = try await vault.updateBackup(XCTUnwrap(proposal)); XCTFail("Expected interrupted update") }
        catch { XCTAssertTrue(FileSystemSupport.outOfSpace(error)) }
        StorageFaults.hook = nil
        let abandonedBlob = VaultStore.blob(abandoned.storageID, in: index)
        XCTAssertTrue(fm.fileExists(atPath: abandonedBlob.path))
        let restored = VaultStore(root: scratch.appendingPathComponent("OldRestore"), keys: MemoryDeviceKeyStore())
        let old = try await restored.restoreCopy(from: backup.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(old.incomplete)
        let oldRecords = try await restored.records()
        XCTAssertEqual(oldRecords.map(\.id), [original.id])
        await restored.lock()

        // A well-formed but unlisted blob is not made disposable by the interrupted-update marker.
        let id = UUID(), extra = VaultStore.blob(id, in: index), key = try XCTUnwrap(VaultCatalog.read(index).open("2468"))
        try CryptoReader.write(data: Data("unclaimed".utf8), to: extra, master: key, id: id)
        let saved = try Data(contentsOf: extra)
        let denied = VaultStore(root: scratch.appendingPathComponent("DeniedRestore"), keys: MemoryDeviceKeyStore())
        do {
            _ = try await denied.restoreCopy(from: backup.folder, passcode: "2468", strict: true) { _, _ in }
            XCTFail("An interrupted-update marker hid unclaimed data from strict restore")
        } catch FMError.unsupported {}
        XCTAssertEqual(try Data(contentsOf: extra), saved)

        // The owner edits the source between the two attempts. The old intent still proves
        // the now-obsolete newly published payload, so an ordinary update can resume.
        try fm.removeItem(at: extra)
        try await vault.deletePermanently([abandoned.id])
        let final = try await vault.createText(name: "Final.txt", text: "final", parent: nil)
        let next = try await vault.backupToUpdate(in: drive), updated = try await vault.updateBackup(XCTUnwrap(next))
        let result = VaultStore(root: scratch.appendingPathComponent("FinalRestore"), keys: MemoryDeviceKeyStore())
        let receipt = try await result.restoreCopy(from: updated.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(receipt.incomplete)
        let finalRecords = try await result.records()
        XCTAssertEqual(Set(finalRecords.map(\.id)), Set([original.id, final.id]))
        XCTAssertFalse(fm.fileExists(atPath: VaultStore.blob(abandoned.storageID, in: updated.folder.appendingPathComponent("Index")).path))
        await result.lock()
        await vault.lock()
    }

    func testASecondInterruptedUpdateStillRetiresPreviouslyRemovedFiles() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { StorageFaults.hook = nil; try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let old = try await vault.createText(name: "Old.txt", text: "old", parent: nil)
        let backup = try await vault.backup(into: drive), index = backup.folder.appendingPathComponent("Index")
        let oldBlob = VaultStore.blob(old.storageID, in: index).standardizedFileURL.path
        let snapshot = index.appendingPathComponent(VaultLedger.snapshotName).standardizedFileURL.path
        let master = try XCTUnwrap(VaultCatalog.read(index).open("2468"))
        let raw = try CryptoReader(url: URL(fileURLWithPath: snapshot), master: master, domain: VaultLedger.domain)
        let rawItems = try InventoryCodec.decodeSnapshot(raw.all())
        raw.revoke()
        XCTAssertFalse(rawItems.contains { $0.storageID == old.storageID },
                       "This fixture must exercise an old file recorded in the journal, not the raw snapshot")
        let oldInventory = try VaultLedger.load(from: index, master: master)
        XCTAssertEqual(oldInventory.items[old.id]?.storageID, old.storageID)
        XCTAssertTrue(fm.fileExists(atPath: oldBlob))
        try await vault.deletePermanently([old.id])
        let new = try await vault.createText(name: "New.txt", text: "new", parent: nil)
        for attempt in 0..<2 {
            let proposal = try await vault.backupToUpdate(in: drive)
            StorageFaults.hook = { step in
                // First stop after the new inventory, then again before its next publication.
                // Losing the old proof on either retry must not strand the unreferenced old blob.
                switch step {
                case .remove(let url) where attempt == 0 && url.standardizedFileURL.path == oldBlob,
                     .rename(_, let url) where attempt == 1 && url.standardizedFileURL.path == snapshot:
                    throw CocoaError(.fileWriteOutOfSpace)
                default: break
                }
            }
            do { _ = try await vault.updateBackup(XCTUnwrap(proposal)); XCTFail("Attempt \(attempt + 1) did not reach the interruption") }
            catch {
                XCTAssertTrue(FileSystemSupport.outOfSpace(error),
                              "Attempt \(attempt + 1) failed before its deliberate interruption: \(error)")
                if !FileSystemSupport.outOfSpace(error) { throw error }
            }
            StorageFaults.hook = nil
            if attempt == 0 { XCTAssertTrue(fm.fileExists(atPath: oldBlob), "The first interruption must leave the old payload") }
            XCTAssertTrue(fm.fileExists(atPath: VaultStore.blob(new.storageID, in: index).path),
                          "Attempt \(attempt + 1) lost the committed payload")
            let checkpoint = VaultStore(root: scratch.appendingPathComponent("Checkpoint-\(attempt)"), keys: MemoryDeviceKeyStore())
            let interim = try await checkpoint.restoreCopy(from: backup.folder, passcode: "2468", strict: true) { _, _ in }
            XCTAssertFalse(interim.incomplete, "Attempt \(attempt + 1) must leave a complete backup")
            let checkpointReader = try await checkpoint.reader(for: new.id)
            XCTAssertEqual(try checkpointReader.read(offset: 0, count: 3), Data("new".utf8))
            await checkpoint.release(checkpointReader)
            await checkpoint.lock()
        }
        let proposal = try await vault.backupToUpdate(in: drive)
        let latest = try await vault.updateBackup(XCTUnwrap(proposal))
        let restored = VaultStore(root: scratch.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        let receipt = try await restored.restoreCopy(from: latest.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(receipt.incomplete)
        let reader = try await restored.reader(for: new.id)
        XCTAssertEqual(try reader.read(offset: 0, count: 3), Data("new".utf8))
        XCTAssertFalse(fm.fileExists(atPath: VaultStore.blob(old.storageID, in: latest.folder.appendingPathComponent("Index")).path))
        await restored.release(reader)
        await restored.lock()
        await vault.lock()
    }

    func testInterruptedPageRetirementNeverLeavesAVisiblePartialPage() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { StorageFaults.hook = nil; try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let entry = ReadingEntry(address: "https://example.com/", title: "Old page"), bytes = Data("old page".utf8)
        try await vault.publishReading(ReadingPacket(entry: entry, body: bytes, text: "old page",
                                                    pictures: [("image/png", bytes)], thumbnail: nil), session: session)
        let backup = try await vault.backup(into: drive), index = backup.folder.appendingPathComponent("Index")
        let key = try XCTUnwrap(VaultCatalog.read(index).open("2468"))
        let pages = VaultStore.readingFolders(in: index) { key }
        try await vault.removeReading([entry.id], session: session)
        let proposal = try await vault.backupToUpdate(in: drive)
        StorageFaults.hook = { step in
            // The entry is the last member of the actual retirement operation to be removed.
            if case .remove(let file) = step, file.lastPathComponent == ReadingPacket.entryFile,
               file.deletingLastPathComponent().lastPathComponent.hasSuffix(entry.id.uuidString.lowercased()) {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        do { _ = try await vault.updateBackup(XCTUnwrap(proposal)); XCTFail("Expected interrupted retirement") }
        catch { XCTAssertTrue(FileSystemSupport.outOfSpace(error)) }
        StorageFaults.hook = nil
        if try pages.pages().contains(entry.id) {
            for name in ["entry", "text", "body", "p0"] { XCTAssertNoThrow(try pages.file(entry.id, name)) }
        }
        let restored = VaultStore(root: scratch.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        let report = try await restored.restoreCopy(from: backup.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(report.incomplete)
        await restored.lock()
        let retry = try await vault.backupToUpdate(in: drive)
        let updated = try await vault.updateBackup(XCTUnwrap(retry))
        let reading = updated.folder.appendingPathComponent("Index/reading")
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: reading.path).isEmpty)
        await vault.lock()
    }

    func testStoppingWhileReplacingASavedPageNeverMixesTwoEditions() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { StorageFaults.hook = nil; try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let entry = ReadingEntry(address: "https://example.com/", title: "A page")
        func packet(_ mark: String) throws -> ReadingPacket {
            try ReadingPacket(entry: entry, body: Data(mark.utf8), text: mark,
                              pictures: [("image/png", Data(mark.utf8))], thumbnail: nil)
        }
        try await vault.publishReading(packet("old"), session: session)
        let backup = try await vault.backup(into: drive)
        let index = backup.folder.appendingPathComponent("Index"), key = try XCTUnwrap(VaultCatalog.read(index).open("2468"))
        let pages = VaultStore.readingFolders(in: index) { key }
        let dest = pages.folder(entry.id).standardizedFileURL.path
        try await vault.publishReading(packet("new"), session: session)
        let proposal = try await vault.backupToUpdate(in: drive)
        StorageFaults.hook = { step in
            // On both implementations, interrupt the actual target publication. The legacy file-by-file
            // updater writes text and photo before body, leaving an authenticated but mixed page.
            switch step {
            case .rename(_, let target) where target.standardizedFileURL.path == dest + "/body",
                 .exchange(_, let target) where target.standardizedFileURL.path == dest:
                throw CocoaError(.fileWriteOutOfSpace)
            default: break
            }
        }
        do { _ = try await vault.updateBackup(XCTUnwrap(proposal)); XCTFail("Expected interruption during publication") }
        catch { XCTAssertTrue(FileSystemSupport.outOfSpace(error)) }
        StorageFaults.hook = nil
        let pieces = try ["body", "text", "p0"].map { try pages.file(entry.id, $0) }
        XCTAssertTrue(pieces.allSatisfy { $0 == Data("old".utf8) } || pieces.allSatisfy { $0 == Data("new".utf8) },
                      "The drive contains a page assembled from different editions")
        let retry = try await vault.backupToUpdate(in: drive)
        let updated = try await vault.updateBackup(XCTUnwrap(retry))
        let final = VaultStore.readingFolders(in: updated.folder.appendingPathComponent("Index")) { key }
        for name in ["body", "text", "p0"] { XCTAssertEqual(try final.file(entry.id, name), Data("new".utf8)) }
        await vault.lock()
    }

    func testAnUnknownFileInsideASavedBackupPageSurvivesUpdateAndRemoval() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let entry = ReadingEntry(address: "https://example.com/", title: "A page")
        func packet(_ text: String) throws -> ReadingPacket {
            try ReadingPacket(entry: entry, body: Data(text.utf8), text: text, pictures: [], thumbnail: nil)
        }
        try await vault.publishReading(packet("before"), session: session)
        let backup = try await vault.backup(into: drive)
        let path = "Index/reading/" + entry.id.uuidString.lowercased() + "/Owner.txt", keep = Data("original".utf8)
        var folder = backup.folder
        try keep.write(to: folder.appendingPathComponent(path))
        try await vault.publishReading(packet("after"), session: session)
        for remove in [false, true] {
            if remove { try await vault.removeReading([entry.id], session: session) }
            let proposal = try await vault.backupToUpdate(in: drive)
            do { folder = try await vault.updateBackup(XCTUnwrap(proposal)).folder }
            catch FMError.unsupported {}
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(path)), keep,
                           "Updating or removing a page must not delete unrelated data on the drive")
        }
        await vault.lock()
    }

    func testAnUnlistedEncryptedFileOnTheDriveIsNotPrunedByFilename() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Original"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let backup = try await vault.backup(into: drive)
        let index = backup.folder.appendingPathComponent("Index"), id = UUID()
        let key = try XCTUnwrap(VaultCatalog.read(index).open("2468"))
        let extra = VaultStore.blob(id, in: index)
        try CryptoReader.write(data: Data("an orphan awaiting recovery".utf8), to: extra, master: key, id: id)
        let expected = try Data(contentsOf: extra)
        let proposal = try await vault.backupToUpdate(in: drive)
        var result = backup.folder
        do {
            result = try await vault.updateBackup(XCTUnwrap(proposal)).folder
            XCTFail("A file that neither inventory claimed was pruned")
        } catch FMError.unsupported {}
        XCTAssertEqual(try Data(contentsOf: VaultStore.blob(id, in: result.appendingPathComponent("Index"))), expected)
        await vault.lock()
    }

    func testAnUnrelatedLibraryOnTheDriveIsNotTreatedAsARetiredSecondLibrary() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let source = VaultStore(root: scratch.appendingPathComponent("Original"), keys: MemoryDeviceKeyStore())
        _ = try await source.setupSession(passcode: "2468")
        let backup = try await source.backup(into: drive), subdir = UUID().uuidString.lowercased()
        let otherURL = backup.folder.appendingPathComponent("Index").appendingPathComponent(subdir)
        let other = VaultStore(root: otherURL, keys: MemoryDeviceKeyStore())
        _ = try await other.setupSession(passcode: "1357")
        let plain = Data("belongs to a different vault".utf8)
        let only = try await other.importData(plain, name: "Only.txt", parent: nil)
        await other.lock()
        let proposal = try await source.backupToUpdate(in: drive)
        let updated = try await source.updateBackup(XCTUnwrap(proposal))
        let reopened = VaultStore(root: updated.folder.appendingPathComponent("Index").appendingPathComponent(subdir), keys: MemoryDeviceKeyStore())
        _ = try await reopened.unlockSession(passcode: "1357")
        let reader = try await reopened.reader(for: only.id)
        XCTAssertEqual(try reader.read(offset: 0, count: plain.count), plain)
        await reopened.release(reader)
        await reopened.lock()
        await source.lock()
    }

    func testAnUnownedUpdateFolderIsNeverEmptied() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let backup = try await vault.backup(into: drive)
        let existing = backup.folder.appendingPathComponent("Index").appendingPathComponent(VaultStore.updateFolder)
        try fm.createDirectory(at: existing, withIntermediateDirectories: false)
        let kept = existing.appendingPathComponent("Personal notes.txt")
        let bytes = Data("not created by this app".utf8)
        try bytes.write(to: kept)
        let proposal = try await vault.backupToUpdate(in: drive)
        do {
            _ = try await vault.updateBackup(XCTUnwrap(proposal))
            XCTFail("An unrelated directory was treated as a disposable transaction")
        } catch FMError.unsupported {}
        XCTAssertEqual(try Data(contentsOf: kept), bytes)
        await vault.lock()
    }

    func testIncompleteSavedPageDoesNotOverwriteThePreviousCompletePage() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let entry = ReadingEntry(address: "https://example.com/example", title: "Saved page")
        func packet(_ text: String) throws -> ReadingPacket {
            try ReadingPacket(entry: entry, body: Data(text.utf8), text: text, pictures: [("image/png", Data([1, 2, 3]))], thumbnail: nil)
        }
        try await vault.publishReading(packet("yesterday's page"), session: session)
        _ = try await vault.backup(into: drive)
        try await vault.publishReading(packet("today's page"), session: session)
        let missingPhoto = vault.root.appendingPathComponent("reading").appendingPathComponent(entry.id.uuidString.lowercased()).appendingPathComponent("p0")
        try fm.removeItem(at: missingPhoto)
        let proposal = try await vault.backupToUpdate(in: drive)
        let updated = try await vault.updateBackup(XCTUnwrap(proposal))
        XCTAssertFalse(updated.damaged.isEmpty)
        let restored = VaultStore(root: scratch.appendingPathComponent("Recovered"), keys: MemoryDeviceKeyStore())
        let report = try await restored.restoreCopy(from: updated.folder, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(report.incomplete)
        let restoredSession = try await restored.metadataSession()
        let body = try await restored.readingFile(entry.id, "body", session: restoredSession)
        let photo = try await restored.readingFile(entry.id, "p0", session: restoredSession)
        XCTAssertEqual(body, Data("yesterday's page".utf8))
        XCTAssertEqual(photo, Data([1, 2, 3]))
        await restored.lock()
        await vault.lock()
    }

    func testUnavailableSelectionIsNotTreatedAsAnEmptyBackupDestination() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let removed = scratch.appendingPathComponent("Disconnected drive")
        do {
            _ = try await vault.backupToUpdate(in: removed)
            XCTFail("A failed lookup must not tell Settings to start a new full backup")
        } catch { XCTAssertTrue(FileSystemSupport.isMissing(error)) }
        await vault.lock()
    }

    func testUpdaterDoesNotEraseAnAlternateCopyAlreadyOnTheBackupDrive() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        _ = try await vault.setupSession(passcode: "2468")
        let item = try await vault.createText(name: "A.txt", text: "first version", parent: nil)
        let backup = try await vault.backup(into: drive)
        let index = backup.folder.appendingPathComponent("Index")
        let actual = VaultStore.blob(item.storageID, in: index), alternate = VaultStore.aside(item.storageID, in: index)
        let key = try XCTUnwrap(VaultCatalog.read(index).open("2468"))
        try CryptoReader.write(data: Data("other version".utf8), to: alternate, master: key, id: item.storageID)
        let originalBytes = try Data(contentsOf: actual), otherBytes = try Data(contentsOf: alternate)
        var location = backup.folder
        do {
            let discovered = try await vault.backupToUpdate(in: drive)
            location = try await vault.updateBackup(XCTUnwrap(discovered)).folder
            XCTFail("An update discarded a second encrypted copy it does not own")
        } catch FMError.unsupported {}
        let finalIndex = location.appendingPathComponent("Index")
        XCTAssertEqual(try Data(contentsOf: VaultStore.blob(item.storageID, in: finalIndex)), originalBytes)
        XCTAssertEqual(try Data(contentsOf: VaultStore.aside(item.storageID, in: finalIndex)), otherBytes)
        await vault.lock()
    }

    func testSkippedNewListStillWarnsOnRestoreUntilAHealthyVersionReachesTheBackup() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let vault = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        _ = try await vault.backup(into: drive)
        // The backup never contained this newly created list, so it cannot serve an older copy.
        try await vault.saveResumeBook(ResumeBook())
        let list = vault.root.appendingPathComponent("resume.dat")
        let healthy = try Data(contentsOf: list)
        try Data([1, 2, 3]).write(to: list)
        let first = try await vault.backupToUpdate(in: drive)
        let plan = try XCTUnwrap(first)
        let approval: VaultStore.BackupListReview
        do {
            _ = try await vault.updateBackup(plan)
            return XCTFail("The updater failed to ask for approval")
        } catch let review as VaultStore.BackupListReview { approval = review }
        let partial = try await vault.updateBackup(plan, skipping: approval)
        XCTAssertEqual(partial.skippedLists, ["playback positions"])
        let stage = try await vault.prepareReplacement(from: partial.folder, passcode: "2468", session: session)
        XCTAssertEqual(stage.report.lists, ["playback positions"])
        XCTAssertTrue(stage.report.incomplete)

        try healthy.write(to: list)
        let second = try await vault.backupToUpdate(in: drive)
        let fixed = try await vault.updateBackup(XCTUnwrap(second))
        let checked = try await vault.prepareReplacement(from: fixed.folder, passcode: "2468", session: session)
        XCTAssertFalse(checked.report.incomplete)
        XCTAssertFalse(fm.fileExists(atPath: fixed.folder.appendingPathComponent("Index/backup-omissions.dat").path))
        await vault.lock()
    }

    func testUnreadableEditCannotReplaceTheLastRestorableBackup() async throws {
        let fm = FileManager.default, scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drive = scratch.appendingPathComponent("Drive")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let source = VaultStore(root: scratch.appendingPathComponent("Source"), keys: MemoryDeviceKeyStore())
        _ = try await source.setupSession(passcode: "2468")
        let oldBytes = Data("the last good edition".utf8)
        let old = try await source.importData(oldBytes, name: "Letter.txt", parent: nil)
        let backup = try await source.backup(into: drive)
        try await source.saveText(old.id, text: "today's different edition")
        let changed = try await source.item(old.id)
        XCTAssertNotEqual(old.storageID, changed.storageID)
        let editedFile = VaultStore.blob(changed.storageID, in: source.root)
        let healthy = try Data(contentsOf: editedFile)
        var damaged = healthy
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: editedFile)
        let proposal = try await source.backupToUpdate(in: drive)
        let plan = try XCTUnwrap(proposal)
        var published = backup.folder
        do {
            published = try await source.updateBackup(plan).folder
            XCTFail("The updater replaced an intact backup with an unreadable edition")
        } catch FMError.unsupported(let message) {
            XCTAssertTrue(message.contains("Letter.txt"), "The owner must know what could not be copied")
        }
        let recovered = VaultStore(root: scratch.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
        let receipt = try await recovered.restoreCopy(from: published, passcode: "2468", strict: true) { _, _ in }
        XCTAssertFalse(receipt.incomplete)
        let reader = try await recovered.reader(for: old.id)
        XCTAssertEqual(try reader.read(offset: 0, count: oldBytes.count), oldBytes)
        await recovered.release(reader)
        await recovered.lock()
        // Repair the actual live file and retry. This is a failed attempt, not a permanent ban on updating this backup.
        try healthy.write(to: editedFile)
        let retry = try await source.backupToUpdate(in: drive)
        let report = try await source.updateBackup(XCTUnwrap(retry))
        XCTAssertEqual(report.updated, 1)
        XCTAssertTrue(report.damaged.isEmpty)
        await source.lock()
    }
}
