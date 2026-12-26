import XCTest
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import FileManagerCore

/// A03: what the operation center, conflicts, Undo, Get Info and batch rename rely on.
final class OperationSupportTests: XCTestCase {
    private var scratch: URL!
    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("OperationSupport-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }
    private func vault() async throws -> VaultStore {
        let store = VaultStore(root: scratch.appendingPathComponent("Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        try await store.setup(passcode: "2468")
        return store
    }
    private func file(_ name: String, bytes: Int, seed: UInt8 = 7) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) }).write(to: url)
        return url
    }

    // MARK: Vault format

    func testUnsupportedInventoryFlagsDoNotTriggerRepair() throws {
        let master = SymmetricKey(size: .bits256)
        let ledger = try VaultLedger.create(in: scratch, master: master, items: [])
        let validSnapshot = try Data(contentsOf: ledger.snapshotURL)
        var item = LibraryItem(name: "Old", folder: true)
        item.added = nil
        item.created = nil
        var snapshot = InventoryCodec.encodeSnapshot([item], count: 1)
        snapshot[16] |= 0x02
        try CryptoReader.write(length: UInt64(snapshot.count), to: ledger.snapshotURL, master: master,
                               id: ledger.snapshotID, domain: VaultLedger.domain, replacing: true) { offset, amount in
            snapshot.subdata(in: Int(offset)..<(Int(offset) + amount))
        }
        let unsupportedSnapshot = try Data(contentsOf: ledger.snapshotURL)
        let originalJournal = try Data(contentsOf: ledger.journalURL)
        func checkLoad(snapshot expectedSnapshot: Data, journal expectedJournal: Data) throws {
            XCTAssertThrowsError(try VaultLedger.load(from: scratch, master: master)) { error in
                guard case FMError.unsupported = error else { return XCTFail("Expected an unsupported format error, got \(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: ledger.snapshotURL), expectedSnapshot)
            XCTAssertEqual(try Data(contentsOf: ledger.journalURL), expectedJournal)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: scratch.path)), [VaultLedger.snapshotName, VaultLedger.journalName])
        }
        try checkLoad(snapshot: unsupportedSnapshot, journal: originalJournal)

        try validSnapshot.write(to: ledger.snapshotURL)
        var change = InventoryCodec.encodeChange(InventoryChange(upserts: [item]))
        change[4] |= 0x40
        change.insert(contentsOf: [1, 3] + Array("red".utf8), at: change.count - 4)
        let key = VaultLedger.journalKey(master, snapshot: ledger.snapshotID)
        let record = try KeyDerivation.seal(change, key: key, aad: VaultLedger.aad(snapshot: ledger.snapshotID, sequence: 0))
        var writer = ByteWriter(capacity: originalJournal.count + 4 + record.count)
        writer.bytes(originalJournal); writer.u32(UInt32(record.count)); writer.bytes(record)
        try writer.data.write(to: ledger.journalURL)
        try checkLoad(snapshot: validSnapshot, journal: writer.data)
    }

    // MARK: Private library

    func testVaultImportReportsUnreadableFilesAndKeepsTheRest() async throws {
        let store = try await vault()
        let good = try file("good.bin", bytes: 3_000), missing = scratch.appendingPathComponent("gone.bin")
        let later = try file("later.bin", bytes: 10)
        let result = try await store.importFiles([good, missing, later], parent: nil)
        XCTAssertEqual(result.items.map(\.name).sorted(), ["good.bin", "later.bin"])
        XCTAssertEqual(result.failures.map(\.name), ["gone.bin"])
        XCTAssertFalse(result.failures[0].message.isEmpty)
        let orphans = try await store.unreferencedData()
        XCTAssertEqual(orphans.files, 0, "a failed file leaves no encrypted data behind")
    }

    /// Encryption runs off the actor: the library lists while a long import is still running. The later files stand still until
    /// it has listed, so nothing here depends on how fast this computer is or whom it lets run first.
    func testVaultListsWhileImportEncrypts() async throws {
        let store = try await vault()
        let sources = try (0..<24).map { try file("big-\($0).bin", bytes: 256 * 1_024, seed: UInt8($0)) }
        let gate = ImportGate(free: 8)
        StorageFaults.hook = { step in
            if case .write(let url) = step, url.deletingLastPathComponent().lastPathComponent == "FileManagerTransactions" { gate.pass() }
        }
        defer { StorageFaults.hook = nil; gate.open() }
        let importing = Task { try await store.importFiles(sources, parent: nil).items.count }
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(20))
        while !gate.reached, clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(gate.reached, "the import never came to its ninth file")
        _ = try await store.list(parent: nil)
        XCTAssertFalse(gate.gaveUp, "listing waited for the import")
        gate.open()
        let count = try await importing.value
        XCTAssertEqual(count, 24)
    }

    func testVaultConflictHelpersAndTrashCount() async throws {
        let store = try await vault()
        let folder = try await store.createFolder(name: "Trip", parent: nil)
        let inner = try await store.createFolder(name: "Inner", parent: folder.id)
        let photo = try await store.importData(Data("p".utf8), name: "Photo.JPG", parent: nil)
        let owners = try await store.owners(ofNames: ["photo.jpg", "trip", "absent.txt"], in: nil)
        XCTAssertEqual(owners["photo.jpg"], photo.id, "names compare without case")
        XCTAssertEqual(owners["trip"], folder.id)
        XCTAssertNil(owners["absent.txt"])
        let keys = try await store.nameKeys(in: nil)
        XCTAssertEqual(keys, [FileNaming.key("Trip"), FileNaming.key("Photo.JPG")])
        let top = try await store.topLevel([inner.id, folder.id, photo.id, folder.id])
        XCTAssertEqual(top, [folder.id, photo.id], "items inside another listed item travel with it")
        var count = try await store.trashedCount()
        XCTAssertEqual(count, 0)
        try await store.moveToTrash([folder.id, photo.id])
        count = try await store.trashedCount()
        XCTAssertEqual(count, 2)
        // A copy of a folder brings its tree, and a second copy in the same place is numbered.
        let restored = try await store.restoreFromTrash([folder.id])
        let copies = try await store.transfer([restored[0].id], to: nil, copy: true)
        let again = try await store.transfer([restored[0].id], to: nil, copy: true)
        XCTAssertEqual(copies.map(\.name) + again.map(\.name), ["Trip copy", "Trip copy 2"])
        let copiedChildren = try await store.list(parent: copies[0].id).map(\.name)
        XCTAssertEqual(copiedChildren, ["Inner"])
    }

    // MARK: Public library

    func testPublicNamesFoldersConflictsAndDiscard() async throws {
        let store = PublicStore(root: scratch.appendingPathComponent("Library", isDirectory: true), trash: scratch.appendingPathComponent("Trash", isDirectory: true))
        try await store.prepare()
        _ = try await store.createFolder("Trips", in: "Pictures")
        _ = try await store.createFolder("Beach", in: "Pictures/Trips")
        _ = try await store.save(Data("a".utf8), named: "a.txt", in: "Pictures")
        let names = try await store.names(in: "Pictures").sorted()
        XCTAssertEqual(names, ["Trips", "a.txt"])
        let folders = try await store.folders(in: "Pictures")
        XCTAssertEqual(folders.map(\.path), ["Pictures/Trips"])
        let found = try await store.searchFolders("bea")
        XCTAssertEqual(found.map(\.path), ["Pictures/Trips/Beach"])
        let alternate = try store.fileURL("Pictures/A.TXT")
        // Probe the actual fixture volume rather than assuming a platform-wide default.
        let existingAlias = FileManager.default.fileExists(atPath: alternate.path)
        let namesToCheck = ["a.txt", "A.TXT", "b.txt", "../x"]
        let taken = try await store.existingNames(namesToCheck, in: "Pictures")
        XCTAssertEqual(taken, existingAlias ? ["a.txt": "a.txt", "A.TXT": "a.txt"] : ["a.txt": "a.txt"],
                       "Report the on-disk name for real matches only (alternate spelling resolves: \(existingAlias))")
        if !existingAlias {
            // A case-sensitive volume can hold both; neither may be reported as the other.
            try Data("second".utf8).write(to: alternate, options: .withoutOverwriting)
            let separate = try await store.existingNames(namesToCheck, in: "Pictures")
            XCTAssertEqual(separate, ["a.txt": "a.txt", "A.TXT": "A.TXT"])
            try FileManager.default.removeItem(at: alternate)
        }
        let ids = try await store.moveToTrash(["Pictures/a.txt"])
        var count = await store.trashedCount()
        XCTAssertEqual(count, 1)
        try await store.deletePermanently(trashed: ids)
        count = await store.trashedCount()
        XCTAssertEqual(count, 0)
        try await store.delete(["Pictures/Trips"])
        let after = try await store.names(in: "Pictures")
        XCTAssertTrue(after.isEmpty)
        // A cancelled import publishes nothing.
        let source = try file("import.bin", bytes: 64)
        let cancelled = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await store.importFile(source, in: "Pictures") }
        do { _ = try await cancelled.value; XCTFail("A cancelled import was published") } catch is CancellationError {}
        let empty = try await store.names(in: "Pictures")
        XCTAssertTrue(empty.isEmpty)
    }

    // MARK: Checksums

    func testChecksumKnownAnswersAndStreaming() throws {
        let all = Set(ChecksumKind.allCases)
        let empty = try Checksum.digests(all, length: 0) { _, _ in Data() }
        XCTAssertEqual(empty[.sha256], "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(empty[.sha1], "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(empty[.md5], "d41d8cd98f00b204e9800998ecf8427e")
        let abc = scratch.appendingPathComponent("abc.txt"); try Data("abc".utf8).write(to: abc)
        let small = try Checksum.digests(of: abc, kinds: all)
        XCTAssertEqual(small[.sha256], "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(small[.sha1], "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(small[.md5], "900150983cd24fb0d6963f7d28e17f72")
        // 3 MiB plus a tail: several chunks, compared with a one-shot digest.
        let large = try file("pattern.bin", bytes: 3 * 1_048_576 + 123)
        var seen: UInt64 = 0
        let streamed = try Checksum.digests(of: large, kinds: [.sha256]) { seen = $0 }
        XCTAssertEqual(seen, UInt64(3 * 1_048_576 + 123))
        let whole = SHA256.hash(data: try Data(contentsOf: large)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(streamed[.sha256], whole)
        // Data that ends before its promised length is an error, not a wrong digest.
        XCTAssertThrowsError(try Checksum.digests([.sha256], length: 10) { offset, _ in offset == 0 ? Data([1, 2]) : Data() })
    }

    func testBoundedReadsAndChecksumsRejectChangingFiles() throws {
        let tiny = scratch.appendingPathComponent("tiny")
        try Data([1,2,3]).write(to: tiny)
        XCTAssertEqual(try BoundedIO.read(tiny, limit: Int.max - 1), Data([1,2,3]))
        XCTAssertThrowsError(try BoundedIO.read(tiny, limit: 2))
        let link = scratch.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tiny)
        XCTAssertThrowsError(try BoundedIO.read(link, limit: 10))
        let changing = try file("changing.bin", bytes: 2 * 1_048_576)
        var changed = false
        XCTAssertThrowsError(try Checksum.digests(of: changing, kinds: [.sha256]) { _ in
            guard !changed else { return }
            if let handle = try? FileHandle(forWritingTo: changing) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data([9]))
                try? handle.close()
                changed = true
            }
        }) { error in
            guard case FMError.conflict = error else { return XCTFail("Expected a changed-file conflict, got \(error)") }
        }
        XCTAssertTrue(changed)
    }

    // MARK: Batch rename

    func testRenamePlannerRules() {
        let items = [RenameInput(name: "IMG_1.JPG", folder: false, parent: "a"), RenameInput(name: "IMG_2.JPG", folder: false, parent: "a"),
                     RenameInput(name: "Notes", folder: true, parent: "a")]
        let number = RenamePlanner.plan(items, rule: RenameRule(.number(text: "Trip", start: 1, digits: 3, placement: .replace)), taken: [:])
        XCTAssertEqual(number.names, ["Trip 001.JPG", "Trip 002.JPG", "Trip 003"])
        XCTAssertTrue(number.canApply)
        let regex = RenamePlanner.plan(items, rule: RenameRule(.replace(find: #"IMG_(\d)"#, with: "Photo $1", regex: true, ignoreCase: false)), taken: [:])
        XCTAssertEqual(regex.names, ["Photo 1.JPG", "Photo 2.JPG", "Notes"])
        let lower = RenamePlanner.plan(items, rule: RenameRule(.changeCase(.lower), keepExtension: false), taken: [:])
        XCTAssertEqual(lower.names, ["img_1.jpg", "img_2.jpg", "notes"])
        // Two items ending up with one name, and a name already used in the folder.
        let same = RenamePlanner.plan(items, rule: RenameRule(.replace(find: #"\d"#, with: "", regex: true, ignoreCase: false)), taken: ["a": [FileNaming.key("other.txt")]])
        XCTAssertEqual(same.problems, [.duplicate, .duplicate, nil])
        let clash = RenamePlanner.plan([items[2]], rule: RenameRule(.add(text: "Old ", atEnd: false)), taken: ["a": [FileNaming.key("old notes")]])
        XCTAssertEqual(clash.problems, [.taken])
        let hidden = RenamePlanner.plan([items[0]], rule: RenameRule(.add(text: ".", atEnd: false)), taken: [:])
        XCTAssertEqual(hidden.problems, [.invalid])
        let broken = RenamePlanner.plan(items, rule: RenameRule(.replace(find: "(", with: "", regex: true, ignoreCase: false)), taken: [:])
        XCTAssertFalse(broken.canApply); XCTAssertEqual(broken.problems.first, .pattern)
        let unchanged = RenamePlanner.plan(items, rule: RenameRule(.add(text: "", atEnd: true)), taken: [:])
        XCTAssertEqual(unchanged.changed, 0); XCTAssertFalse(unchanged.canApply)
    }
}

/// Lets a few files through and holds the others until it is opened, or for ten seconds, which it remembers.
private final class ImportGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var free: Int, closed = true, held = false, late = false
    init(free: Int) { self.free = free }
    var reached: Bool { condition.withLock { held } }
    var gaveUp: Bool { condition.withLock { late } }
    func pass() {
        condition.lock(); defer { condition.unlock() }
        if free > 0 { free -= 1; return }
        held = true
        let limit = Date().addingTimeInterval(10)
        while closed { if !condition.wait(until: limit) { late = true; closed = false; condition.broadcast() } }
    }
    func open() { condition.withLock { closed = false; condition.broadcast() } }
}
