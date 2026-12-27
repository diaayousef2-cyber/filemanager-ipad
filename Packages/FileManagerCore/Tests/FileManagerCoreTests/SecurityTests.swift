import XCTest
import Foundation
import CryptoKit
@testable import FileManagerCore

final class SecurityTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: scratch) }
    private func source(_ data: Data, name: String = "source.bin") throws -> URL {
        let url = scratch.appendingPathComponent(name); try data.write(to: url); return url
    }
    func testRestoreReplacementRefusesPartialAndExchangesOnce() async throws {
        let backup = VaultStore(root: scratch.appendingPathComponent("Backup"), keys: MemoryDeviceKeyStore())
        let active = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let code = "036924"
        try await backup.setup(passcode: code)
        let item = try await backup.createText(name: "saved.txt", text: "restored", parent: nil)
        try await backup.setSecondPasscode("7328")
        await backup.lock()
        try await active.setup(passcode: "2468")
        let original = try await active.createText(name: "original.txt", text: "unchanged", parent: nil)
        let file = VaultStore.blob(item.storageID, in: backup.root)
        let ciphertext = try Data(contentsOf: file)
        try ciphertext.dropLast().write(to: file)
        do { _ = try await active.prepareReplacement(from: backup.root, passcode: code); XCTFail("accepted damaged backup") } catch {}
        try ciphertext.write(to: file)
        do { _ = try await active.prepareReplacement(from: backup.root, passcode: "9999"); XCTFail("accepted wrong passcode") } catch {}
        let before = try await active.item(original.id)
        XCTAssertEqual(before, original)
        let prepared = try await active.prepareReplacement(from: backup.root, passcode: code)
        do { try await active.installReplacement(prepared); XCTFail("replaced a live session") } catch {}
        await active.lock()
        try await active.installReplacement(prepared)
        do { try await active.installReplacement(prepared); XCTFail("reused exchange ticket") } catch {}
        try await active.unlock(passcode: code)
        let files = try await active.allFiles()
        XCTAssertEqual(files.map(\.name), ["saved.txt"])
        let reader = try await active.reader(for: item.id)
        XCTAssertEqual(try reader.all(), Data("restored".utf8))
        await active.lock()
        try await active.unlock(passcode: "7328")
        let security = try await active.security()
        XCTAssertFalse(security.mainLibrary)
        await active.lock()
    }

    func testStreamingSnapshotMatchesCanonicalBytesAcrossChunks() throws {
        let master = SymmetricKey(size: .bits256)
        let items = (0..<20_000).map { index -> FileManagerCore.LibraryItem in
            var item = FileManagerCore.LibraryItem(name: "row-\(index)-" + String(repeating: "x", count: index % 190), folder: index % 3 == 0)
            if index % 5 == 0 { item.added = nil; item.created = nil }
            if !item.folder && index % 7 == 0 { item.contentID = UUID() }
            if index % 11 == 0 { item.trashed = Date(timeIntervalSinceReferenceDate: Double(index)) }
            if index % 13 == 0 { item.thumbnail = ThumbnailChoice(mode: .still, start: 1) }
            return item
        }
        let ledger = try VaultLedger.create(in: scratch, master: master, items: items)
        let reader = try CryptoReader(url: ledger.snapshotURL, master: master, domain: VaultLedger.domain)
        defer { reader.revoke() }
        let canonical = InventoryCodec.encodeSnapshot(items, count: items.count)
        XCTAssertGreaterThan(canonical.count, 2 * CryptoReader.chunkSize)
        XCTAssertEqual(try reader.all(), canonical)
        var decoded: [FileManagerCore.LibraryItem] = []
        try InventoryCodec.decodeSnapshot(reader, maximum: VaultLedger.maximumSnapshot) { decoded.append($0) }
        XCTAssertEqual(decoded, items)
        XCTAssertThrowsError(try InventoryCodec.decodeSnapshot(reader, maximum: 16) { _ in })
    }

    private final class HeldSource: MediaByteSource, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        func read(_ count: Int) throws -> Data {
            entered.signal()
            guard release.wait(timeout: .now() + 20) == .success else { throw FMError.invalidData }
            return Data(repeating: 0x62, count: count)
        }
    }

    /// Codecs that wait must not hold the shared threads: the rest of the app goes on.
    func testBlockedWorkLeavesTheSharedThreadsFree() async throws {
        enum Deadline: Error { case sharedWorkStalled, cancellationIgnored }
        let gate = DispatchSemaphore(value: 0), jobs = 3
        let entered = expectation(description: "all blocking jobs entered")
        entered.expectedFulfillmentCount = jobs + 1
        let hold: @Sendable () throws -> Void = {
            entered.fulfill()
            // Release shared threads even when precisely the regression under test occurs.
            guard gate.wait(timeout: .now() + 15) == .success else { throw Deadline.sharedWorkStalled }
        }
        let blocked = (0..<jobs).map { _ in Task { try await BackgroundWork.run { try hold(); return Thread.current.isMainThread } } }
        let filling = Task { try await BackgroundWork.each(1) { _ in try hold() } }
        await fulfillment(of: [entered], timeout: 10)
        var sum = 0
        for number in 0..<200 { sum += await Task.detached { number }.value }
        XCTAssertEqual(sum, 19_900)
        for _ in 0...jobs { gate.signal() }
        for job in blocked { let onMain = try await job.value; XCTAssertFalse(onMain) }
        try await filling.value
        // Cancelling still reaches the work itself.
        let started = expectation(description: "cancellable worker entered")
        let endless = Task { try await BackgroundWork.run {
            let deadline = DispatchTime.now() + 15
            started.fulfill()
            while DispatchTime.now() < deadline { try Task.checkCancellation(); Thread.sleep(forTimeInterval: 0.002) }
            throw Deadline.cancellationIgnored
        } as Void }
        await fulfillment(of: [started], timeout: 10); endless.cancel()
        do { try await endless.value; XCTFail("not cancelled") } catch { XCTAssertTrue(error is CancellationError) }
    }
    func testUnfinishedStreamDoesNotPublishIntoLockedOrReopenedVault() async throws {
        let root = scratch.appendingPathComponent("Private")
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let source = HeldSource()
        let task = Task { try await vault.importStream(length: 128, name: "late.bin", parent: nil, source: source) }
        let entered = try await BackgroundWork.run { source.entered.wait(timeout: .now() + 10) == .success }
        defer { source.release.signal() }
        XCTAssertTrue(entered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(VaultStore.sessionMarker).path))
        await vault.lock()
        try await vault.unlock(passcode: "2468")
        source.release.signal()
        do { _ = try await task.value; XCTFail("Retired transfer published into reopened vault") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        let files = try await vault.allFiles()
        let orphans = try await vault.unreferencedData()
        XCTAssertTrue(files.isEmpty)
        XCTAssertEqual(orphans.files, 0)
        await vault.lock()
    }

    func testInterruptedRepairRetainsOrphanEvenWhenNewLedgerIsClean() async throws {
        let root = scratch.appendingPathComponent("Private")
        let keys = MemoryDeviceKeyStore()
        let vault = VaultStore(root: root, keys: keys)
        try await vault.setup(passcode: "2468")
        let note = try await vault.createText(name: "kept.txt", text: "keep these bytes", parent: nil)
        await vault.lock()
        let catalog = try VaultCatalog.read(root)
        let master = try XCTUnwrap(catalog.open("2468"))
        let fm = FileManager.default
        // The journal is lost and a deletion was interrupted. The metadata repair
        // completes, then the process ends before it gets to blob reconciliation.
        try fm.removeItem(at: root.appendingPathComponent(VaultLedger.journalName))
        let blob = VaultStore.blob(note.storageID, in: root)
        let aside = root.appendingPathComponent(note.storageID.uuidString.lowercased() + ".deleted")
        try fm.moveItem(at: blob, to: aside)
        let repaired = try VaultLedger.load(from: root, master: master)
        XCTAssertTrue(repaired.damaged)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(VaultLedger.repairMarker).path), "Reading changes nothing")
        try repaired.ledger.settle(repaired.items.values)
        repaired.ledger.close()
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(VaultLedger.repairMarker).path))
        let restarted = VaultStore(root: root, keys: keys)
        try await restarted.unlock(passcode: "2468")
        let files = try await restarted.allFiles()
        let rescued = try XCTUnwrap(files.first { $0.storageID == note.storageID })
        let reader = try await restarted.reader(for: rescued.id)
        XCTAssertEqual(try reader.all(), Data("keep these bytes".utf8))
        await restarted.lock()
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(VaultLedger.repairMarker).path))
    }

    func testStreamingReplayAndExternalReplacement() throws {
        let key = SymmetricKey(size: .bits256)
        let ledger = try VaultLedger.create(in: scratch, master: key, items: [])
        // Include records larger than the read-ahead window, split across boundaries.
        var all = Set<UUID>()
        for count in [17, 3_000, 5, 6_000, 1] {
            let items = (0..<count).map { LibraryItem(name: "row-\(all.count + $0)", folder: true) }
            try ledger.append(InventoryChange(upserts: items))
            all.formUnion(items.map(\.id))
        }
        let loaded = try VaultLedger.load(from: scratch, master: key)
        XCTAssertEqual(Set(loaded.items.keys), all)
        let old = try Data(contentsOf: ledger.journalURL)
        try old.write(to: ledger.journalURL, options: .atomic)
        XCTAssertThrowsError(try ledger.append(InventoryChange(upserts: [LibraryItem(name: "lost", folder: true)])))
        XCTAssertThrowsError(try ledger.compact(loaded.items.values))
        XCTAssertEqual(try Data(contentsOf: ledger.journalURL), old)
    }

    func testNoOpEditsAndMissingJournalRecovery() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "1234")
        let item = try await vault.createText(name: "file.txt", text: "unchanged", parent: nil)
        let journal = vault.root.appendingPathComponent(VaultLedger.journalName)
        await vault.lock()
        try await vault.unlock(passcode: "1234")
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.root.appendingPathComponent(VaultStore.sessionMarker).path))
        let stamp = try FileSystemSupport.Stamp(journal)
        try await vault.saveText(item.id, text: "unchanged")
        try await vault.rename([item.id: item.name])
        try await vault.setThumbnail(item.id, choice: nil)
        XCTAssertEqual(try FileSystemSupport.Stamp(journal), stamp)
        await vault.lock()
        try FileManager.default.removeItem(at: journal)
        try await vault.unlock(passcode: "1234")
        let files = try await vault.allFiles()
        XCTAssertEqual(files.map(\.storageID), [item.storageID])
        await vault.lock()
    }

    func testRescueBeyondCollisionBudgetKeepsEveryFile() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "1234")
        var expected: [UUID: Data] = [:]
        for index in 0..<40 {
            let text = "sample \(index)"
            let item = try await vault.createText(name: "file-\(index).txt", text: text, parent: nil)
            expected[item.storageID] = Data(text.utf8)
        }
        await vault.lock()
        try FileManager.default.removeItem(at: vault.root.appendingPathComponent(VaultLedger.journalName))
        try await vault.unlock(passcode: "1234")
        let files = try await vault.allFiles()
        XCTAssertEqual(files.count, expected.count)
        XCTAssertEqual(Set(files.map(\.storageID)), Set(expected.keys))
        XCTAssertEqual(Set(files.map(\.name)).count, expected.count)
        XCTAssertTrue(files.contains { $0.name.hasPrefix("Recovered File ") })
        for file in files {
            let reader = try await vault.reader(for: file.id)
            XCTAssertEqual(try reader.all(), try XCTUnwrap(expected[file.storageID]), "Every recovered ID must still own its exact entire payload")
            await vault.release(reader)
        }
        await vault.lock()
    }

    func testInterruptedPublicMoveNeverPublishesPlaintextInsidePrivateOrDeletesOriginalForChangedCopy() async throws {
        let privateRoot = scratch.appendingPathComponent("Private")
        let publicRoot = scratch.appendingPathComponent("Public")
        let support = scratch.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: privateRoot, keys: MemoryDeviceKeyStore(), transferRoot: support)
        try await vault.setup(passcode: "1357")
        let item = try await vault.createText(name: "move.txt", text: "original", parent: nil)
        let id = try await vault.planIntoPublic([item.id], folder: "", copy: false, destination: "Public")
        for fault in ["rename", "removeVault"] {
            do {
                _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) { point in
                    if point == fault { throw CancellationError() }
                }
                XCTFail("missed interruption")
            } catch is CancellationError {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: privateRoot.appendingPathComponent("Transfers").path))
            await vault.lock()
            try await vault.unlock(passcode: "1357")
        }
        let destination = publicRoot.appendingPathComponent(item.name)
        try Data("replaced".utf8).write(to: destination, options: .atomic)
        let result = try await vault.runCrossing(id, publicRoot: publicRoot)
        XCTAssertEqual(result.failures.count, 1)
        let reader = try await vault.reader(for: item.id)
        XCTAssertEqual(try reader.all(), Data("original".utf8))
        await vault.lock()
    }

    func testRandomAccessAcrossAuthenticatedRecords() throws {
        let data = Data((0..<(3 * CryptoReader.chunkSize + 53)).map { UInt8(truncatingIfNeeded: $0 &* 37) })
        let key = SymmetricKey(size: .bits256), encrypted = scratch.appendingPathComponent("encrypted")
        try CryptoReader.write(from: source(data), to: encrypted, master: key)
        let r = try CryptoReader(url: encrypted, master: key)
        for start in [0, 1, CryptoReader.chunkSize - 7, CryptoReader.chunkSize, data.count - 51, data.count] {
            let count = min(120_000, data.count - start)
            XCTAssertEqual(try r.read(offset: UInt64(start), count: count), data.subdata(in: start..<(start + count)))
        }
        XCTAssertEqual(try r.all(), data)
        r.revoke(); XCTAssertThrowsError(try r.read(offset: 0, count: 1))
    }
    func testTamperAndTruncationFailClosed() throws {
        let key = SymmetricKey(size: .bits256), encrypted = scratch.appendingPathComponent("encrypted")
        try CryptoReader.write(from: source(Data(repeating: 0xA5, count: 4096)), to: encrypted, master: key)
        let original = try Data(contentsOf: encrypted)
        for position in [0, 8, 20, 32, 63, 64, original.count - 1] {
            var changed = original; changed[position] ^= 1; try changed.write(to: encrypted)
            XCTAssertThrowsError(try CryptoReader(url: encrypted, master: key).all(), "Tamper at \(position) accepted")
        }
        try original.dropLast().write(to: encrypted)
        XCTAssertThrowsError(try CryptoReader(url: encrypted, master: key))
        try (original + Data([0])).write(to: encrypted)
        XCTAssertThrowsError(try CryptoReader(url: encrypted, master: key))
    }
    func testEmptyAndWrongKey() throws {
        let key = SymmetricKey(size: .bits256), encrypted = scratch.appendingPathComponent("empty")
        try CryptoReader.write(from: source(Data()), to: encrypted, master: key)
        XCTAssertEqual(try CryptoReader(url: encrypted, master: key).all(), Data())
        XCTAssertThrowsError(try CryptoReader(url: encrypted, master: SymmetricKey(size: .bits256)))
    }
    func testRecordReorderingFails() throws {
        let key = SymmetricKey(size: .bits256), encrypted = scratch.appendingPathComponent("encrypted")
        try CryptoReader.write(from: source(Data(repeating: 3, count: 2 * CryptoReader.chunkSize)), to: encrypted, master: key)
        var data = try Data(contentsOf: encrypted)
        let record = CryptoReader.chunkSize + 28
        let a = data.subdata(in: 64..<(64 + record)), b = data.subdata(in: (64 + record)..<(64 + 2 * record))
        data.replaceSubrange(64..<(64 + record), with: b); data.replaceSubrange((64 + record)..<(64 + 2 * record), with: a)
        try data.write(to: encrypted)
        XCTAssertThrowsError(try CryptoReader(url: encrypted, master: key).read(offset: 0, count: 1))
    }
    func testBlobIsBoundToItsInventoryIdentifier() throws {
        let key = SymmetricKey(size: .bits256), file = scratch.appendingPathComponent("bound.dat"), id = UUID()
        try CryptoReader.write(data: Data([1,2,3]), to: file, master: key, id: id)
        XCTAssertEqual(try CryptoReader(url: file, master: key, expectedID: id).all(), Data([1,2,3]))
        XCTAssertThrowsError(try CryptoReader(url: file, master: key, expectedID: UUID()))
    }
    #if canImport(Darwin)
    func testEncryptedPullStreamSeekShortReadsRevocationAndClose() throws {
        let plain = Data((0..<(2 * CryptoReader.chunkSize + 19)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let file = scratch.appendingPathComponent("stream.dat"), key = SymmetricKey(size: .bits256)
        try CryptoReader.write(from: source(plain), to: file, master: key)
        let reader = try CryptoReader(url: file, master: key), stream = EncryptedInputStream(reader: reader)
        XCTAssertEqual(stream.streamStatus, .notOpen); stream.open()
        XCTAssertEqual(stream.streamStatus, .open)
        var seed: UInt64 = 0xC0FFEE, buffer = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<256 {
            seed = seed &* 6364136223846793005 &+ 1
            let offset = Int(seed % UInt64(plain.count + 1))
            seed = seed &* 6364136223846793005 &+ 1
            let length = Int(seed % 65537)
            XCTAssertTrue(stream.setProperty(NSNumber(value: offset), forKey: .fileCurrentOffsetKey))
            let count = buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress!, maxLength: length) }
            let expected = min(length, plain.count - offset)
            guard count == expected else { return XCTFail("Read at \(offset) returned \(count), expected \(expected)") }
            XCTAssertEqual(Data(buffer.prefix(count)), plain.subdata(in: offset..<(offset + count)))
        }
        XCTAssertFalse(stream.setProperty(NSNumber(value: -1), forKey: .fileCurrentOffsetKey))
        XCTAssertFalse(stream.setProperty(NSNumber(value: UInt64.max), forKey: .fileCurrentOffsetKey))
        XCTAssertTrue(stream.setProperty(NSNumber(value: plain.count), forKey: .fileCurrentOffsetKey))
        XCTAssertEqual(buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress!, maxLength: 1) }, 0)
        XCTAssertEqual(stream.streamStatus, .atEnd)
        XCTAssertTrue(stream.setProperty(NSNumber(value: 0), forKey: .fileCurrentOffsetKey))
        // VLC closes the stream at the end and opens it again to repeat. VLCKit reopens only a
        // stream that says it is not open: a closed one says so and starts over, every time.
        for _ in 0..<3 {
            XCTAssertTrue(stream.setProperty(NSNumber(value: 100), forKey: .fileCurrentOffsetKey))
            stream.close(); XCTAssertEqual(stream.streamStatus, .notOpen)
            stream.open(); XCTAssertEqual(stream.streamStatus, .open)
            let again = buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress!, maxLength: 16) }
            guard again == 16 else { return XCTFail("Reopened stream returned \(again) bytes, expected 16") }
            XCTAssertEqual(Data(buffer.prefix(again)), plain.prefix(16))
        }
        // A stream whose player was let go never reads or opens again.
        let retired = EncryptedInputStream(reader: reader); retired.open(); retired.retire()
        XCTAssertEqual(retired.streamStatus, .closed)
        XCTAssertEqual(buffer.withUnsafeMutableBufferPointer { retired.read($0.baseAddress!, maxLength: 1) }, -1)
        retired.close(); retired.open(); XCTAssertEqual(retired.streamStatus, .closed)
        reader.revoke()
        XCTAssertEqual(buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress!, maxLength: 1) }, -1)
        XCTAssertEqual(stream.streamStatus, .error); XCTAssertNotNil(stream.streamError)
        // A revoked reader never opens again.
        stream.close(); stream.open(); XCTAssertEqual(stream.streamStatus, .error)
    }
    #endif
    func testVaultPortableRestoreAndRecursiveDeletion() async throws {
        let root = scratch.appendingPathComponent("old"), restoredRoot = scratch.appendingPathComponent("new")
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore()), restored = VaultStore(root: restoredRoot, keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        try await store.createFolder(name: "Images", parent: nil)
        let folder = try await store.list(parent: nil)[0]
        let plain = Data("private content".utf8)
        try await store.importFile(source(plain, name: "secret.txt"), parent: folder.id)
        let imported = try await store.list(parent: folder.id)[0]
        let choice = ThumbnailChoice(mode: .live, start: 2.5, end: 6.5, frames: 5, crop: ThumbnailCrop(x: 0.1, y: 0, width: 0.5625, height: 1))
        try await store.setThumbnail(imported.id, choice: choice)
        await store.lock()
        // Another device needs nothing but the passcode.
        let report = try await restored.restore(from: root, passcode: "2468")
        XCTAssertEqual(report.missing, [])
        let item = try await restored.list(parent: folder.id)[0]
        XCTAssertEqual(item.thumbnail, choice, "the thumbnail choice travels with the record")
        let reader = try await restored.reader(for: item.id)
        XCTAssertEqual(try reader.all(), plain)
        await restored.lock(); XCTAssertThrowsError(try reader.all())
        try await restored.unlock(passcode: "2468")
        try await restored.delete(folder.id)
        let remaining = try await restored.list(parent: nil); XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restoredRoot.appendingPathComponent(item.storageID.uuidString.lowercased() + ".dat").path))
    }
    func testCopiedLibraryOpensWithThePasscodeAnywhere() async throws {
        let root = scratch.appendingPathComponent("device"), copy = scratch.appendingPathComponent("copy")
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        try await store.createText(name: "note.txt", text: "kept", parent: nil)
        await store.lock()
        try FileManager.default.copyItem(at: root, to: copy)
        let elsewhere = VaultStore(root: copy, keys: MemoryDeviceKeyStore())
        try await elsewhere.unlock(passcode: "2468")
        let files = try await elsewhere.allFiles(); XCTAssertEqual(files.map(\.name), ["note.txt"])
        await elsewhere.lock()
        // The main catalog lost: its hidden copy still opens the library.
        try FileManager.default.removeItem(at: copy.appendingPathComponent("catalog.dat"))
        try await elsewhere.unlock(passcode: "2468")
        await elsewhere.lock()
    }
    func testDamagedFileInBackupIsReportedAndTheRestRestored() async throws {
        let store = VaultStore(root: scratch.appendingPathComponent("old"), keys: MemoryDeviceKeyStore())
        let restored = VaultStore(root: scratch.appendingPathComponent("new"), keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        try await store.importFile(source(Data([1, 2, 3]), name: "damaged.bin"), parent: nil)
        try await store.createText(name: "fine.txt", text: "fine", parent: nil)
        let missing = try await store.createText(name: "missing.txt", text: "missing", parent: nil)
        let damaged = try await store.allFiles().first { $0.name == "damaged.bin" }!
        await store.lock()
        let blob = scratch.appendingPathComponent("old/" + damaged.storageID.uuidString.lowercased() + ".dat")
        var data = try Data(contentsOf: blob); data[data.count - 1] ^= 1; try data.write(to: blob)
        try FileManager.default.removeItem(at: scratch.appendingPathComponent("old/" + missing.storageID.uuidString.lowercased() + ".dat"))
        let report = try await restored.restore(from: scratch.appendingPathComponent("old"), passcode: "2468")
        XCTAssertEqual(Set(report.missing), Set(["damaged.bin", "missing.txt"]))
        let files = try await restored.allFiles(); XCTAssertEqual(files.map(\.name), ["fine.txt"])
    }
    func testStaleAccessCapabilityCannotLockNewerLibrary() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        let first = try await vault.setupSession(passcode: "2468")
        try await vault.setSecondPasscode("9876")
        let second = try await vault.unlockSession(passcode: "9876")
        XCTAssertNotEqual(first, second)
        await vault.lock(ifSession: first)
        let stillOpen = await vault.matchesSession(second)
        XCTAssertTrue(stillOpen)
        let security = try await vault.security()
        XCTAssertFalse(security.mainLibrary)
        await vault.lock(ifSession: second)
        let unlocked = await vault.unlocked
        XCTAssertFalse(unlocked)
    }

    func testQueuedPrivateMetadataCannotWriteIntoAnotherSession() async throws {
        let store = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        let old = try await store.metadataSession()
        try await store.setSecondPasscode("9876")
        await store.lock(); try await store.unlock(passcode: "9876")
        let fresh = try await store.metadataSession()
        XCTAssertNotEqual(old, fresh)
        let group = PictureGroup(name: "old group", members: [PictureGroupMember(source: PlaylistReference(item: UUID()), name: "old", kind: "image")])
        do { try await store.savePictureGroups([group], session: old); XCTFail("Old groups reached the other library") } catch FMError.locked {}
        do { try await store.saveFolderOrders(["": ["old"]], session: old); XCTFail("Old order reached the other library") } catch FMError.locked {}
        let groups = try await store.pictureGroups(), orders = try await store.checkedFolderOrders()
        XCTAssertTrue(groups.isEmpty); XCTAssertTrue(orders.isEmpty)
        try await store.savePictureGroups([group], session: fresh)
        try await store.saveFolderOrders(["": ["new"]], session: fresh)
    }

    func testSealedSideMetadataSkipsNoOpsAndRejectsStaleRevisions() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        var book = ResumeBook()
        book.record(key: "item", name: "video", position: 80, duration: 300, now: Date(timeIntervalSince1970: 1_700_000_000))
        let group = PictureGroup(name: "Group", created: Date(timeIntervalSince1970: 1_700_000_000), members: [PictureGroupMember(source: PlaylistReference(item: UUID()), name: "photo", kind: "image")])
        let orders = ["": ["one", "two"]]
        let browser = Data("{\"stable\":true}".utf8)
        try await vault.saveResumeBook(book)
        try await vault.savePictureGroups([group])
        try await vault.saveFolderOrders(orders)
        try await vault.saveBrowserState(browser, part: .library)
        let names = ["resume.dat", "groups.dat", "order.dat", "browser-library.dat"]
        let files = names.map { vault.root.appendingPathComponent($0) }
        let before = try files.map(FileSystemSupport.Stamp.init)
        try await vault.saveResumeBook(book)
        try await vault.savePictureGroups([group])
        try await vault.saveFolderOrders(orders)
        try await vault.saveBrowserState(browser, part: .library)
        XCTAssertEqual(try files.map(FileSystemSupport.Stamp.init), before)
        await vault.lock()
        try await vault.unlock(passcode: "2468")
        let restoredBook = try await vault.checkedResumeBook()
        let restoredGroups = try await vault.pictureGroups()
        let restoredOrders = try await vault.checkedFolderOrders()
        let restoredBrowser = try await vault.browserState()
        XCTAssertEqual(restoredBook, book)
        XCTAssertEqual(restoredGroups, [group])
        XCTAssertEqual(restoredOrders, orders)
        XCTAssertEqual(restoredBrowser[.library], browser)
        try await vault.saveResumeBook(restoredBook)
        try await vault.savePictureGroups(restoredGroups)
        try await vault.saveFolderOrders(restoredOrders)
        try await vault.saveBrowserState(browser, part: .library)
        XCTAssertEqual(try files.map(FileSystemSupport.Stamp.init), before)
        let orderURL = files[2]
        let copy = try Data(contentsOf: orderURL)
        try copy.write(to: orderURL, options: .atomic)
        do { try await vault.saveFolderOrders(["": ["stale"]]); XCTFail("Overwrote external revision") } catch FMError.conflict {}
        XCTAssertEqual(try Data(contentsOf: orderURL), copy)
        _ = try await vault.checkedFolderOrders()
        try await vault.saveFolderOrders(["": ["fresh"]])
        let fresh = try await vault.checkedFolderOrders()
        XCTAssertEqual(fresh, ["": ["fresh"]])
        await vault.lock()
    }

    func testDamagedPrivateBrowserMetadataIsSetAsideNotLost() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let original = Data("{\"bookmarks\":[\"keep\"]}".utf8)
        try await vault.saveBrowserState(original, part: .library)
        await vault.lock()
        let file = vault.root.appendingPathComponent("browser-library.dat")
        let intact = try Data(contentsOf: file)
        var broken = intact; broken[broken.count - 1] ^= 1
        try broken.write(to: file, options: .atomic)
        try await vault.unlock(passcode: "2468")
        let failed = try await vault.browserState()
        XCTAssertNil(failed[.library])
        XCTAssertEqual(try Data(contentsOf: file), broken, "Reading changes nothing")
        // No key can open it any more. A new document starts, and the damaged one is kept beside it.
        try await vault.saveBrowserState(Data("{}".utf8), part: .library)
        let kept = try FileManager.default.contentsOfDirectory(atPath: vault.root.path).filter { $0.hasPrefix("damaged-") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: vault.root.appendingPathComponent(XCTUnwrap(kept.first)).appendingPathComponent("browser-library.dat")), broken)
        // One that merely could not be read is never replaced.
        await vault.lock()
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try await vault.unlock(passcode: "2468")
        _ = try await vault.browserState()
        do {
            try await vault.saveBrowserState(Data("{}".utf8), part: .library)
            XCTFail("An empty UI snapshot replaced unreadable data")
        } catch {}
        try FileManager.default.removeItem(at: file)
        try intact.write(to: file, options: .atomic)
        let restored = try await vault.browserState()
        XCTAssertEqual(restored[.library], original)
        try await vault.saveBrowserState(Data("{\"updated\":true}".utf8), part: .library)
        await vault.lock()
    }

    func testPrivateBrowserDraftReplayRequiresAuthenticatedBaselineAndMatchingVault() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        try await vault.setSecondPasscode("9876")
        _ = try await vault.browserState()
        let context = try await vault.browserRecoveryContext()
        XCTAssertTrue(context.unreadable.isEmpty)
        let before = Data("{\"bookmarks\":[\"before\"]}".utf8)
        let draft = Data("{\"bookmarks\":[\"after\"]}".utf8)
        let different = Data("{\"bookmarks\":[\"different\"]}".utf8)
        try await vault.restoreBrowserDraft(before, part: .library, base: nil)
        let sealed = try await vault.sealWorkspace(draft)
        try await vault.restoreBrowserDraft(draft, part: .library, base: Checksum.sha256(before))
        let file = vault.root.appendingPathComponent("browser-library.dat")
        let stamp = try FileSystemSupport.Stamp(file)
        try await vault.restoreBrowserDraft(draft, part: .library, base: Checksum.sha256(before))
        XCTAssertEqual(try FileSystemSupport.Stamp(file), stamp)
        do { try await vault.restoreBrowserDraft(different, part: .library, base: Checksum.sha256(before)); XCTFail("A stale draft replaced newer data") } catch FMError.conflict {}
        await vault.lock(); try await vault.unlock(passcode: "9876")
        _ = try await vault.browserState()
        let other = try await vault.browserRecoveryContext()
        XCTAssertNotEqual(other.vaultID, context.vaultID)
        do { _ = try await vault.openWorkspace(sealed); XCTFail("Opened first library's draft under the second one") } catch {}
        await vault.lock(); try await vault.unlock(passcode: "2468")
        let opened = try await vault.openWorkspace(sealed)
        XCTAssertEqual(opened, draft)
        let state = try await vault.browserState()
        XCTAssertEqual(state[.library], draft)
        await vault.lock()
    }

    func testStaleDocumentEditsNeverOverwriteNewerContent() async throws {
        let vault = VaultStore(root: scratch.appendingPathComponent("private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let note = try await vault.createText(name: "note.txt", text: "original", parent: nil)
        let oldDigest = Checksum.sha256(Data("original".utf8))
        try await vault.saveText(note.id, text: "newer")
        do { try await vault.saveText(note.id, text: "stale draft", expectedDigest: oldDigest); XCTFail("Overwrote newer private note") } catch FMError.conflict {}
        let current = try await vault.reader(for: note.id)
        XCTAssertEqual(try current.all(), Data("newer".utf8)); await vault.release(current)
        try await vault.saveText(note.id, text: "fresh draft", expectedDigest: Checksum.sha256(Data("newer".utf8)))
        let publicStore = PublicStore(root: scratch.appendingPathComponent("public"), trash: scratch.appendingPathComponent("trash"))
        try await publicStore.prepare()
        let path = try await publicStore.save(Data("original".utf8), named: "note.txt", in: "Projects")
        let url = try publicStore.fileURL(path), identity = PublicFileIdentity.read(url)
        try Data("different".utf8).write(to: url)
        do { _ = try await publicStore.writeText("stale draft", path: path, expectedDigest: oldDigest, expectedIdentity: identity); XCTFail("Overwrote newer public note") } catch FMError.conflict {}
        XCTAssertEqual(try Data(contentsOf: url), Data("different".utf8))
        let previous = try publicStore.fileURL("Projects/old.txt")
        try FileManager.default.moveItem(at: url, to: previous)
        try Data("different".utf8).write(to: url)
        if let identity {
            do { _ = try await publicStore.writeText("stale draft", path: path, expectedDigest: Checksum.sha256(Data("different".utf8)), expectedIdentity: identity); XCTFail("Overwrote a replacement original") } catch FMError.conflict {}
        }
        XCTAssertEqual(try Data(contentsOf: previous), Data("different".utf8))
        _ = try await publicStore.writeText("fresh draft", path: path, expectedDigest: Checksum.sha256(Data("different".utf8)), expectedIdentity: PublicFileIdentity.read(url))
        XCTAssertEqual(try Data(contentsOf: url), Data("fresh draft".utf8))
    }

    func testSetupAndRestoreNeverReplaceRecoverableData() async throws {
        let target = scratch.appendingPathComponent("damaged"), sourceRoot = scratch.appendingPathComponent("source-vault")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let inventory = target.appendingPathComponent("inventory.dat"), original = Data("recoverable data".utf8)
        try original.write(to: inventory)
        let store = VaultStore(root: target, keys: MemoryDeviceKeyStore()), backup = VaultStore(root: sourceRoot, keys: MemoryDeviceKeyStore())
        try await backup.setup(passcode: "2468"); await backup.lock()
        do { try await store.setup(passcode: "2468"); XCTFail("Replaced a partial vault") } catch {}
        do { try await store.restore(from: sourceRoot, passcode: "2468"); XCTFail("Destroyed recoverable data") } catch {}
        XCTAssertEqual(try Data(contentsOf: inventory), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["inventory.dat"])
    }
    func testRestoreAuthenticatesBeforeStagingAndCopiesCiphertextExactly() async throws {
        let sourceRoot = scratch.appendingPathComponent("backup"), target = scratch.appendingPathComponent("fresh/System Resources/Index")
        let sourceStore = VaultStore(root: sourceRoot, keys: MemoryDeviceKeyStore()), destination = VaultStore(root: target, keys: MemoryDeviceKeyStore())
        try await sourceStore.setup(passcode: "2468")
        try await sourceStore.createText(name: "note.txt", text: "keep me", parent: nil)
        let item = try await sourceStore.list(parent: nil)[0]
        await sourceStore.lock()
        do { try await destination.restore(from: sourceRoot, passcode: "1357"); XCTFail("Accepted a wrong passcode") }
        catch { XCTAssertEqual(error as? FMError, .wrongPasscode) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path))
        try await destination.restore(from: sourceRoot, passcode: "2468")
        let name = item.storageID.uuidString.lowercased() + ".dat"
        XCTAssertEqual(try Data(contentsOf: sourceRoot.appendingPathComponent(name)), try Data(contentsOf: target.appendingPathComponent(name)))
        let reader = try await destination.reader(for: item.id)
        XCTAssertEqual(try reader.all(), Data("keep me".utf8)); await destination.release(reader)
    }
    func testFailedReauthenticationRevokesExistingReader() async throws {
        let store = VaultStore(root: scratch.appendingPathComponent("locked"), keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        try await store.createText(name: "note.txt", text: "private", parent: nil)
        let item = try await store.list(parent: nil)[0], reader = try await store.reader(for: item.id)
        do { try await store.unlock(passcode: "1111"); XCTFail("Accepted wrong passcode") } catch {}
        XCTAssertThrowsError(try reader.all())
        let unlocked = await store.unlocked; XCTAssertFalse(unlocked)
    }
    func testLockoutSurvivesRestartAndSecondPasscodeOpensSecondLibrary() async throws {
        let keys = MemoryDeviceKeyStore(), root = scratch.appendingPathComponent("lockout")
        let store = VaultStore(root: root, keys: keys)
        try await store.setup(passcode: "2468")
        try await store.setSecondPasscode("8024")
        try await store.createText(name: "main.txt", text: "main", parent: nil)
        await store.lock()
        try await store.unlock(passcode: "8024")
        let second = try await store.list(parent: nil); XCTAssertTrue(second.isEmpty)
        let security = try await store.security(); XCTAssertFalse(security.mainLibrary)
        await store.lock()
        for _ in 0..<6 { do { try await store.unlock(passcode: "0000") } catch {} }
        let restarted = VaultStore(root: root, keys: keys)
        do { try await restarted.unlock(passcode: "2468"); XCTFail("Lockout ignored after restart") }
        catch { if case .lockedOut = error as? FMError {} else { XCTFail("Unexpected \(error)") } }
    }
    func testMemoryOnlyNoteEditsAndTreeCopies() async throws {
        let store = VaultStore(root: scratch.appendingPathComponent("notes"), keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        try await store.createFolder(name: "Notes", parent: nil)
        let folder = try await store.list(parent: nil)[0]
        try await store.createText(name: "Example.txt", text: "original", parent: folder.id)
        let note = try await store.list(parent: folder.id)[0]
        try await store.saveText(note.id, text: "updated")
        let reader = try await store.reader(for: note.id)
        XCTAssertEqual(try reader.all(), Data("updated".utf8))
        await store.release(reader)
        do { try await store.transfer([folder.id], to: folder.id, copy: false); XCTFail("Moved folder into itself") } catch {}
        try await store.transfer([note.id], to: nil, copy: true)
        let root = try await store.list(parent: nil), copy = root.first { !$0.folder }!
        XCTAssertNotEqual(copy.id, note.id)
        let copyReader = try await store.reader(for: copy.id)
        XCTAssertEqual(try copyReader.all(), Data("updated".utf8))
        await store.release(copyReader)
        try await store.delete(folder.id)
        let remainingReader = try await store.reader(for: copy.id)
        XCTAssertEqual(try remainingReader.all(), Data("updated".utf8)); await store.release(remainingReader)
    }
    func testProtectedFoldersAndTraversal() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("public"), trash: scratch.appendingPathComponent("public-trash")); try await store.prepare()
        do { try await store.rename("Projects", to: "Elsewhere"); XCTFail("Renamed anchor") } catch {}
        do { try await store.delete(["Downloads"]); XCTFail("Removed anchor") } catch {}
        do { try await store.delete(["downloads"]); XCTFail("Accepted case-variant anchor mutation") } catch {}
        for bad in ["", "/etc/passwd", "../escape", "a/../b", "a//b", "a\\b", "C:foo", "a/", "a\0b", "a/."] { XCTAssertThrowsError(try PathPolicy.validate(bad), bad) }
        try PathPolicy.validate("Pictures/صورة.jpg")
        let inside = scratch.appendingPathComponent("public/Projects/inside.txt")
        try Data("inside".utf8).write(to: inside)
        let outside = try source(Data("outside".utf8), name: "outside.txt")
        try FileManager.default.createSymbolicLink(at: scratch.appendingPathComponent("public/Projects/link.txt"), withDestinationURL: outside)
        let indexed = try await store.allFiles()
        XCTAssertTrue(indexed.contains { $0.path == "Projects/inside.txt" })
        XCTAssertFalse(indexed.contains { $0.path.contains("link.txt") || $0.name == "outside.txt" })
    }
    func testPublicCreationAndCancelledCopyPreserveExistingData() async throws {
        let root = scratch.appendingPathComponent("public-copy"), store = PublicStore(root: root, trash: scratch.appendingPathComponent("public-copy-trash"))
        try await store.prepare()
        try await store.createText("original", path: "Projects/note.txt")
        do { try await store.createText("replacement", path: "Projects/note.txt"); XCTFail("Overwrote existing note") } catch {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Projects/note.txt")), Data("original".utf8))
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.transfer("Projects/note.txt", to: "Pictures", copy: true)
        }
        do { try await operation.value; XCTFail("Published cancelled copy") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Pictures").path).isEmpty)
    }
    func testSymlinkEscape() throws {
        let root = scratch.appendingPathComponent("root"), outside = scratch.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)
        XCTAssertThrowsError(try PathPolicy.child("escape/file.txt", of: root))
    }
    func testSequenceTimeoutAndOverlap() {
        var sequence = FolderSequence(); let now = Date()
        for name in FolderSequence.code.dropLast() { XCTAssertFalse(sequence.tap(name, now: now)) }
        XCTAssertFalse(sequence.tap(FolderSequence.code.last!, now: now.addingTimeInterval(13)))
        for name in FolderSequence.code.dropLast() { XCTAssertFalse(sequence.tap(name, now: now.addingTimeInterval(14))) }
        XCTAssertTrue(sequence.tap(FolderSequence.code.last!, now: now.addingTimeInterval(14)))
        XCTAssertFalse(sequence.tap("Downloads", now: now.addingTimeInterval(14)))
    }
    func testCookiesNeverCrossHostPathOrTransportBoundaries() throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: ".example.com", .path: "/private", .name: "session", .value: "secret", .secure: "TRUE"]))
        func sent(_ value: String) -> Bool { HTTPPolicy.request(URL(string: value)!, cookies: [cookie]).value(forHTTPHeaderField: "Cookie")?.contains("secret") == true }
        XCTAssertTrue(sent("https://media.example.com/private/video.mp4"))
        XCTAssertFalse(sent("https://example.com.evil.test/private/video.mp4"))
        XCTAssertFalse(sent("https://unrelated.test/private/video.mp4"))
        XCTAssertFalse(sent("https://example.com/private-other/video.mp4"))
        XCTAssertFalse(sent("http://example.com/private/video.mp4"))
        XCTAssertFalse(HTTPPolicy.allowed(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(HTTPPolicy.allowed(URL(string: "https://name:password@example.com/")!))
    }
    func testRawEncryptedRecoveryCopyRequiresLockAndKeepsExactFiles() async throws {
        let source = VaultStore(root: scratch.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        try await source.setup(passcode: "2468")
        let item = try await source.createText(name: "private.txt", text: "secret", parent: nil)
        let destination = scratch.appendingPathComponent("Recovery")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        do { _ = try await source.copyEncryptedIndex(into: destination); XCTFail("Copied a live vault without locking") } catch {}
        await source.lock()
        let result = try await source.copyEncryptedIndex(into: destination)
        let index = result.appendingPathComponent("Index")
        let originalBlob = VaultStore.blob(item.storageID, in: source.root)
        let copiedBlob = VaultStore.blob(item.storageID, in: index)
        XCTAssertEqual(try Data(contentsOf: copiedBlob), try Data(contentsOf: originalBlob))
        XCTAssertNil(try Data(contentsOf: copiedBlob).range(of: Data("secret".utf8)))
        let restored = VaultStore(root: scratch.appendingPathComponent("Restore"), keys: MemoryDeviceKeyStore())
        let report = try await restored.restore(from: result, passcode: "2468")
        XCTAssertEqual(report.files, 1)
        let opened = try await restored.reader(for: item.id)
        XCTAssertEqual(try opened.all(), Data("secret".utf8))
        await restored.release(opened); await restored.lock()
    }

    func testFreshRestoreReportsCorruptSideDocumentAndPreservesExactValidCiphertext() async throws {
        let source = VaultStore(root: scratch.appendingPathComponent("Backup"), keys: MemoryDeviceKeyStore())
        let active = VaultStore(root: scratch.appendingPathComponent("Existing"), keys: MemoryDeviceKeyStore())
        try await source.setup(passcode: "2468")
        let media = try await source.createText(name: "item.txt", text: "keep", parent: nil)
        try await source.saveBrowserState(Data("{\"bookmarks\":[]}".utf8), part: .library)
        try await source.saveFolderOrders(["": [media.id.uuidString]])
        await source.lock()
        let browser = source.root.appendingPathComponent("browser-library.dat")
        var corrupt = try Data(contentsOf: browser); corrupt[corrupt.count - 1] ^= 1
        try corrupt.write(to: browser, options: .atomic)
        let order = try Data(contentsOf: source.root.appendingPathComponent("order.dat"))
        try await active.setup(passcode: "1357")
        let kept = try await active.createText(name: "original.txt", text: "do not replace", parent: nil)
        // Replacing: the damaged list is named before anything is switched, and the rest is there.
        let prepared = try await active.prepareReplacement(from: source.root, passcode: "2468")
        XCTAssertEqual(prepared.report.lists, ["bookmarks and browser settings"]); XCTAssertTrue(prepared.report.missing.isEmpty)
        let listed = try await active.allFiles()
        XCTAssertEqual(listed.map(\.id), [kept.id])
        let fresh = VaultStore(root: scratch.appendingPathComponent("Fresh"), keys: MemoryDeviceKeyStore())
        let report = try await fresh.restore(from: source.root, passcode: "2468")
        XCTAssertTrue(report.incomplete)
        XCTAssertEqual(report.lists, ["bookmarks and browser settings"]); XCTAssertTrue(report.missing.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source.root.appendingPathComponent("browser-library.dat")), corrupt)
        XCTAssertEqual(try Data(contentsOf: fresh.root.appendingPathComponent("order.dat")), order, "Valid side documents are copied byte-for-byte")
        let recovered = try await fresh.allFiles()
        XCTAssertEqual(recovered.map(\.id), [media.id])
        await fresh.lock(); await active.lock()
        try await active.installReplacement(prepared)
        try await active.unlock(passcode: "2468")
        let replaced = try await active.allFiles(), orders = try await active.checkedFolderOrders(), state = try await active.browserState()
        XCTAssertEqual(replaced.map(\.id), [media.id]); XCTAssertEqual(orders, ["": [media.id.uuidString]]); XCTAssertNil(state[.library])
        // The missing list starts again and can be written.
        try await active.saveBrowserState(Data("{}".utf8), part: .library)
        await active.lock()
    }

    func testEveryDamagedListIsNamedAndOnlyFilesStayStrict() async throws {
        let source = VaultStore(root: scratch.appendingPathComponent("Backup"), keys: MemoryDeviceKeyStore())
        let active = VaultStore(root: scratch.appendingPathComponent("Existing"), keys: MemoryDeviceKeyStore())
        let session = try await source.setupSession(passcode: "2468")
        let text = try await source.createText(name: "item.txt", text: "keep", parent: nil)
        try await source.setSecondPasscode("8024", session: session)
        await source.lock()
        let catalog = try VaultCatalog.read(source.root), master = try XCTUnwrap(catalog.open("2468"))
        let second = try XCTUnwrap(catalog.openSpare(using: master)).directory(in: source.root)
        for document in VaultStore.Document.all { try Data("no longer readable".utf8).write(to: source.root.appendingPathComponent(document.name)) }
        try Data([1, 2, 3]).write(to: second.appendingPathComponent("resume.dat"))
        try await active.setup(passcode: "1357")
        let report = try await active.prepareReplacement(from: source.root, passcode: "2468").report
        XCTAssertEqual(report.files, 1); XCTAssertTrue(report.missing.isEmpty)
        XCTAssertEqual(report.lists.count, VaultStore.Document.all.count)
        XCTAssertFalse(report.lists.contains { $0.contains(".dat") }, "names, not files: \(report.lists)")
        XCTAssertTrue(Set(["albums", "playback positions", "browser history", "the reading list"]).isSubset(of: report.lists))
        XCTAssertEqual(report.secondLists, ["playback positions"])
        // A fresh restore says that something is missing, but not of which second library.
        let fresh = VaultStore(root: scratch.appendingPathComponent("Fresh"), keys: MemoryDeviceKeyStore())
        let salvage = try await fresh.restore(from: source.root, passcode: "2468")
        XCTAssertEqual(salvage.lists, report.lists); XCTAssertTrue(salvage.secondLists.isEmpty); XCTAssertTrue(salvage.incomplete)
        await fresh.lock()
        // A damaged file is still refused.
        let blob = VaultStore.blob(text.storageID, in: source.root)
        try Data(try Data(contentsOf: blob).dropLast()).write(to: blob)
        do { _ = try await active.prepareReplacement(from: source.root, passcode: "2468"); XCTFail("accepted a damaged file") } catch {}
        await active.lock()
    }

    func testFreshRestoreRecoversUnlistedBlobEvenWithHealthyJournal() async throws {
        let source = scratch.appendingPathComponent("Source")
        let target = scratch.appendingPathComponent("Target")
        let vault = VaultStore(root: source, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        try await vault.setSecondPasscode("9876")
        let listed = try await vault.createText(name: "kept.txt", text: "listed", parent: nil)
        await vault.lock()
        let catalog = try VaultCatalog.read(source)
        let master = try XCTUnwrap(catalog.open("2468"))
        let spare = try XCTUnwrap(catalog.openSpare(using: master))
        let unlisted = UUID(), deleted = UUID(), secondary = UUID()
        try CryptoReader.write(data: Data("interrupted import".utf8), to: VaultStore.blob(unlisted, in: source), master: master, id: unlisted)
        // An unreferenced set-aside with a healthy journal is a completed delete.
        try CryptoReader.write(data: Data("already deleted".utf8), to: source.appendingPathComponent(deleted.uuidString.lowercased() + ".deleted"), master: master, id: deleted)
        try CryptoReader.write(data: Data("second import".utf8), to: VaultStore.blob(secondary, in: spare.directory(in: source)), master: spare.master, id: secondary)
        let restored = VaultStore(root: target, keys: MemoryDeviceKeyStore())
        let report = try await restored.restore(from: source, passcode: "2468")
        XCTAssertTrue(report.incomplete)
        XCTAssertEqual(report.files, 2)
        XCTAssertEqual(report.bytes, Int64("listed".utf8.count + "interrupted import".utf8.count))
        let files = try await restored.allFiles()
        XCTAssertEqual(Set(files.map(\.storageID)), Set([listed.storageID, unlisted]))
        let file = try XCTUnwrap(files.first { $0.storageID == unlisted })
        let reader = try await restored.reader(for: file.id)
        XCTAssertEqual(try reader.all(), Data("interrupted import".utf8))
        await restored.release(reader)
        await restored.lock()
        try await restored.unlock(passcode: "9876")
        let second = try await restored.allFiles()
        XCTAssertEqual(second.map(\.storageID), [secondary])
        await restored.lock()
    }

    func testFreshRestoreRecoversReferencedSetAsideAndDownloadSettings() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("Source"), target = base.appendingPathComponent("Target")
        let vault = VaultStore(root: source, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let item = try await vault.importData(Data("survives".utf8), name: "File.txt", parent: nil)
        let settings = Data("options".utf8); try await vault.saveDownloadSettings(settings)
        await vault.lock()
        let blob = VaultStore.blob(item.storageID, in: source)
        let aside = source.appendingPathComponent(item.storageID.uuidString.lowercased() + ".deleted")
        try FileManager.default.moveItem(at: blob, to: aside)
        let restored = VaultStore(root: target, keys: MemoryDeviceKeyStore())
        let report = try await restored.restore(from: source, passcode: "2468")
        XCTAssertEqual(report.files, 1); XCTAssertTrue(report.missing.isEmpty)
        let reader = try await restored.reader(for: item.id)
        XCTAssertEqual(try reader.all(), Data("survives".utf8))
        await restored.release(reader)
        let options = await restored.downloadSettings(); XCTAssertEqual(options, settings)
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path))
    }
}
