// What a person does with a library, in order: set up, lock, passcodes, back up, restore, export.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension VaultChecks {
    // MARK: Cross-language interop

    /// Restores the backup written by Tests/Recovery/recovery_v2_fixture.py (Python,
    /// from the format document) with the Swift sources.
    static func interopChecks(_ base: URL) async {
        guard let path = ProcessInfo.processInfo.environment["FM_V2_FIXTURE"] else { expect(false, "FM_V2_FIXTURE not set"); return }
        let store = VaultStore(root: base.appendingPathComponent("Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        guard let report = await ok("restore Python fixture", { try await store.restore(from: URL(fileURLWithPath: path, isDirectory: true), passcode: "2468") }) else { return }
        expect(report.files == 3 && !report.incomplete && report.missing.isEmpty, "interop report \(report)")
        let files = (try? await store.allFiles()) ?? []
        let expected: [String: String] = ["hello-猫.txt": "Independent v2 fixture for Swift interop.\n", "Later.txt": "added through the journal\n", "empty.bin": ""]
        expect(Set(files.map(\.name)) == Set(expected.keys), "interop names \(files.map(\.name))")
        for file in files { expect(await contents(store, file.id) == Data((expected[file.name] ?? "?").utf8), "interop content of \(file.name)") }
        let poster = files.first { $0.name == "empty.bin" }?.thumbnail
        expect(poster?.mode == .still && poster?.start == 1.5 && poster?.revision == ThumbnailChoice.legacy, "interop poster time becomes a still choice")
        await store.lock()
        _ = await ok("interop second library opens with its own passcode") { try await store.unlock(passcode: "8024") }
        let second = (try? await store.allFiles()) ?? []
        expect(second.map(\.name) == ["groceries.txt"], "interop second library \(second.map(\.name))")
        if let item = second.first { expect(await contents(store, item.id) == Data("second library\n".utf8), "interop second content") }
        await store.lock()
        print("INTEROP done")
    }

    // MARK: The library on the owner's iPad

    /// Opens the library that the code of version 2.3 wrote (Tests/Fixtures/Library-2.3), finds all of
    /// it, finishes its two interrupted transfers, and carries it through a change, a backup and a restore.
    static func earlierLibraryChecks(_ base: URL) async {
        guard let fixtures = ProcessInfo.processInfo.environment["FM_FIXTURES"] else { expect(false, "FM_FIXTURES not set"); return }
        let library = base.appendingPathComponent("Copy", isDirectory: true), documents = library.appendingPathComponent("Documents", isDirectory: true)
        copyDirectory(URL(fileURLWithPath: fixtures).appendingPathComponent("Library-2.3", isDirectory: true), library)
        do {
            let contents = try JSONDecoder().decode(FixtureContents.self, from: Data(contentsOf: library.appendingPathComponent("contents.json")))
            let root = library.appendingPathComponent("Library", isDirectory: true)
            func opened(_ passcode: String) async throws -> VaultStore {
                let store = VaultStore(root: root, keys: MemoryDeviceKeyStore(), transferRoot: library.appendingPathComponent("Support", isDirectory: true))
                try await store.unlock(passcode: passcode)
                return store
            }
            let store = try await opened(contents.passcode)
            expect(await store.takeRepairNotice() == nil, "a library of version 2.3 needs no repair")
            var found = try await LibraryFixture.entries(store)
            expect(found == contents.main, "a library of version 2.3 is complete: \(Set(found.keys).symmetricDifference(contents.main.keys))")
            let albums = try await store.playlists().map(\.name), book = try await store.checkedResumeBook(), orders = try await store.checkedFolderOrders()
            expect(albums == contents.albums && book.points.count == contents.positions && orders.count == contents.ordered, "its albums, positions and orders")
            for (part, data) in try await store.browserState() { expect(contents.browser[part.rawValue] == String(decoding: data, as: UTF8.self), "its browser: \(part)") }
            // The two transfers it was stopped in. The files were copied since, so their originals stay.
            let waiting = await store.crossings()
            expect(waiting.count == 2, "its interrupted transfers are offered: \(waiting.count)")
            for transfer in waiting { _ = await ok("finish the transfer into \(transfer.destination)") { try await store.runCrossing(transfer.id, publicRoot: documents) } }
            expect(await store.crossings().isEmpty, "no transfer is left")
            found = try await LibraryFixture.entries(store)
            for (path, entry) in contents.main { expect(found[path] == entry, "\(path) is unchanged after the transfers") }
            for (path, digest) in contents.documents { expect(found.values.contains { $0.sha256 == digest }, "\(path) arrived in the library") }
            expect(found.count == contents.main.count + 3, "one folder and two files arrived: \(Set(found.keys).subtracting(contents.main.keys))")
            let lost = try await store.unreferencedData()
            expect(lost.files == 0, "every file has its record")
            // It goes on living.
            _ = try await store.createFolder(name: "Added now", parent: nil)
            let backups = base.appendingPathComponent("Backups", isDirectory: true)
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            let backup = try await store.backup(into: backups), now = try await LibraryFixture.entries(store)
            await store.lock()
            let restored = VaultStore(root: base.appendingPathComponent("Restored/Index", isDirectory: true), keys: MemoryDeviceKeyStore())
            let report = try await restored.restore(from: backup.folder, passcode: contents.passcode)
            expect(!report.incomplete && report.missing.isEmpty, "its backup restores completely")
            expect(try await LibraryFixture.entries(restored) == now, "restored as it was")
            await restored.lock()
            let second = try await opened(contents.secondPasscode)
            expect(try await LibraryFixture.entries(second) == contents.second, "its second library is complete")
            await second.lock()
            print("LIBRARY_2_3 passed with \(contents.main.count) items")
        } catch { expect(false, "a library of version 2.3: \(error)") }
    }

    // MARK: Vault flows

    static func records(_ store: VaultStore) async -> [UUID: LibraryItem] {
        (try? await store.records()).map { Dictionary(uniqueKeysWithValues: $0.map { ($0.id, $0) }) } ?? [:]
    }
    static func contents(_ store: VaultStore, _ id: UUID) async -> Data? {
        guard let reader = try? await store.reader(for: id) else { return nil }
        defer { Task { await store.release(reader) } }
        return try? reader.all()
    }
    static func copyDirectory(_ source: URL, _ target: URL) {
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try FileManager.default.copyItem(at: source, to: target) } catch { expect(false, "copy \(source.lastPathComponent): \(error)") }
    }
    static func exportSessionChecks(_ base: URL) async {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let store = VaultStore(root: base.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
            let session = try await store.setupSession(passcode: "2468")
            let folder = try await store.createFolder(name: "Folder", parent: nil, session: session)
            _ = try await store.importData(Data([1,2,3]), name: "File.bin", parent: folder.id, session: session)
            let destination = base.appendingPathComponent("Export", isDirectory: true)
            try await store.exportDecrypted(to: destination, session: session)
            let bytes = try Data(contentsOf: destination.appendingPathComponent("Folder/File.bin"))
            expect(bytes == Data([1,2,3]), "async export preserves original folder and bytes")
            // A large real file gives the concurrent lock a concrete live IO
            // witness: observe the staging file before asking the actor to lock.
            let source = base.appendingPathComponent("large.bin")
            try Data().write(to: source, options: .withoutOverwriting)
            let out = try FileHandle(forWritingTo: source)
            let pattern = Data(repeating: 0x42, count: 1_048_576)
            for _ in 0..<96 { try out.write(contentsOf: pattern) }
            try out.close()
            let large = try await store.importFile(source, parent: nil, session: session)
            let canceled = base.appendingPathComponent("Canceled Export", isDirectory: true)
            let task = Task { try await store.exportDecrypted(to: canceled, session: session) }
            var witnessed = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < deadline {
                let entries = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                if entries.contains(where: { $0.lastPathComponent.hasPrefix(".FileManager-export-") && fm.fileExists(atPath: $0.appendingPathComponent(large.name).path) }) {
                    witnessed = true; break
                }
                if fm.fileExists(atPath: canceled.path) { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            expect(witnessed, "witnessed real export streaming")
            await store.lock()
            do { try await task.value; expect(false, "locked export published") }
            catch { expect((error as? FMError) == .locked || error is CancellationError, "export stopped by lock") }
            expect(!fm.fileExists(atPath: canceled.path), "no incomplete export appeared")
            let remaining = try fm.contentsOfDirectory(atPath: base.path)
            expect(!remaining.contains(where: { $0.hasPrefix(".FileManager-export-") }), "staged plaintext removed on lock")
            print("ASYNC_EXPORT_LOCK passed")
        } catch { expect(false, "async export: " + String(describing: error)) }
    }

    /// A backup and an export hold the library as it was when they began, while files are deleted,
    /// edited, moved and added; a lock in the middle leaves nothing behind.
    static func busyLibraryChecks(_ base: URL, seed: UInt64) async {
        let fm = FileManager.default
        var random = Random(state: seed)
        do {
            let outside = base.appendingPathComponent("Outside", isDirectory: true)
            try fm.createDirectory(at: outside, withIntermediateDirectories: true)
            let root = base.appendingPathComponent("Private", isDirectory: true), store = VaultStore(root: root, keys: MemoryDeviceKeyStore())
            try await store.setup(passcode: "2468")
            let folder = try await store.createFolder(name: "Folder", parent: nil)
            for index in 0..<80 {
                let data = LibraryFixture.bytes(index % 20 == 0 ? 6 * 1_048_576 + index : random.int(0...300_000), index)
                _ = try await store.importData(data, name: "file \(index)." + (index % 4 == 1 ? "txt" : "bin"), parent: index % 2 == 0 ? folder.id : nil)
            }
            /// Changes the library until `done`, starting once the job has taken its picture.
            func disturb(until done: Handover, after stage: String) async throws -> Int {
                var changes = 0
                let deadline = Date().addingTimeInterval(20)
                while Date() < deadline, try !fm.contentsOfDirectory(atPath: outside.path).contains(where: { $0.hasPrefix(stage) }), !done.passed { try await Task.sleep(for: .milliseconds(1)) }
                while !done.passed {
                    let files = try await store.allFiles()
                    guard files.count > 10, let item = files.randomElement(using: &random) else { break }
                    switch random.int(0...4) {
                    case 0, 1: try await store.deletePermanently([item.id])
                    case 2: if item.kind == .text { try await store.saveText(item.id, text: "edited \(changes)") }
                    case 3: _ = try await store.transfer([item.id], to: item.parent == nil ? folder.id : nil, copy: false)
                    default: _ = try await store.importData(LibraryFixture.bytes(5_000, changes), name: "new.bin", parent: nil, uniquing: true)
                    }
                    changes += 1
                }
                return changes
            }
            for job in ["backup", "export"] {
                let before = try await LibraryFixture.entries(store), done = Handover()
                let destination = outside.appendingPathComponent("Export", isDirectory: true)
                let task = Task { () throws -> URL in
                    defer { done.pass() }
                    if job == "backup" {
                        let report = try await store.backup(into: outside)
                        guard report.damaged.isEmpty else { throw FMError.unsupported("damaged: \(report.damaged)") }
                        return report.folder
                    }
                    try await store.exportDecrypted(to: destination)
                    return destination
                }
                let changes = try await disturb(until: done, after: ".FileManager-" + job + "-"), result = try await task.value
                expect(changes > 3, "\(changes) changes were made during the \(job)")
                if job == "backup" {
                    let restored = VaultStore(root: base.appendingPathComponent("Restored"), keys: MemoryDeviceKeyStore())
                    let report = try await restored.restore(from: result, passcode: "2468")
                    expect(!report.incomplete && report.missing.isEmpty, "a backup made meanwhile is complete: \(report)")
                    expect(try await LibraryFixture.entries(restored) == before, "a backup holds the library as it was")
                    await restored.lock()
                } else {
                    for (path, entry) in before where entry.sha256 != nil {
                        let digest = try? Checksum.digests(of: result.appendingPathComponent(path), kinds: [.sha256])[.sha256]
                        expect(digest == entry.sha256, "an export holds \(path) as it was")
                    }
                }
                let left = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".deleted") }
                expect(left.isEmpty, "deleted data goes when the \(job) ends: \(left.count) left")
            }
            // Locked in the middle: nothing half done appears, and the library opens as it was.
            let now = try await LibraryFixture.entries(store)
            for job in 0..<3 {
                let target = outside.appendingPathComponent("Late \(job)")
                let task = Task { if job == 0 { _ = try await store.backup(into: outside) } else if job == 1 { try await store.exportDecrypted(to: target) } else { _ = try await store.duplicate([folder.id]) } }
                try await Task.sleep(for: .milliseconds(30))
                let visible = Set(try fm.contentsOfDirectory(atPath: outside.path).filter { !$0.hasPrefix(".") })
                await store.lock()
                var stopped = false
                do { try await task.value } catch { stopped = true; expect((error as? FMError) == .locked || error is CancellationError, "job \(job) ends with the lock: \(error)") }
                guard stopped else { try await store.unlock(passcode: "2468"); print("BUSY_LIBRARY job \(job) was faster than the lock"); if job == 2 { break } else { continue } }
                expect(Set(try fm.contentsOfDirectory(atPath: outside.path)) == visible, "job \(job) leaves nothing behind")
                try await store.unlock(passcode: "2468")
                expect(try await LibraryFixture.entries(store) == now, "the library is as it was after job \(job)")
            }
            await store.lock()
            print("BUSY_LIBRARY passed")
        } catch { expect(false, "busy library: \(error)") }
    }
    private final class Handover: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var passed: Bool { lock.withLock { value } }
        func pass() { lock.withLock { value = true } }
    }

    private final class ImportReceipt: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        func append(_ items: [LibraryItem]) { lock.withLock { ids += items.map(\.id) } }
        func snapshot() -> [UUID] { lock.withLock { ids } }
    }
    static func recoveryGuardChecks(_ base: URL) async {
        let store = VaultStore(root: base, keys: MemoryDeviceKeyStore())
        do {
            let old = try await store.setupSession(passcode: "2468")
            let note = try await store.importData(Data("keep".utf8), name: "keep.txt", parent: nil, session: old)
            weak var dropped: CryptoReader?
            do {
                let reader = try await store.reader(for: note.id, session: old)
                dropped = reader
                _ = try reader.read(offset: 0, count: 1)
            }
            expect(dropped == nil, "registry does not retain dropped readers")
            let live = try await store.reader(for: note.id, session: old)
            let editable = try await store.importData(Data("before".utf8), name: "editable.txt", parent: nil, session: old)
            try await store.saveText(editable.id, text: "after", session: old)
            await expectError("old content cannot open replaced reader", { ($0 as? FMError) == .conflict }) {
                _ = try await store.reader(for: editable.id, session: old, expectedStorage: editable.storageID)
            }
            try await store.moveToTrash([note.id], session: old)
            guard let tomb = try await store.item(note.id).trashed else { throw FMError.invalidData }
            _ = try await store.restoreFromTrash([note.id], session: old)
            await expectError("restored file cannot be permanently deleted by old confirmation", { ($0 as? FMError) == .conflict }) {
                try await store.deleteFromTrash([note.id], expectedDeleted: [note.id: tomb], session: old)
            }
            expect(await contents(store, note.id) == Data("keep".utf8), "restored content intact")
            let transfer = UUID()
            let a = try await store.sealedSpool(for: transfer, track: 99, session: old)
            let b = try await store.sealedSpool(for: transfer, track: 100, session: old)
            let c = try await store.sealedSpool(for: transfer, track: 255, session: old)
            try a.append(Data([1])); try b.append(Data([2])); try c.append(Data([3]))
            _ = try a.commit(); _ = try b.commit(); _ = try c.commit()
            let aa = try a.reader().read(1), bb = try b.reader().read(1), cc = try c.reader().read(1)
            expect(aa == Data([1]) && bb == Data([2]) && cc == Data([3]), "high distinct track numbers")
            await expectError("track 256 is invalid", { ($0 as? FMError) == .invalidPath }) { _ = try await store.sealedSpool(for: transfer, track: 256, session: old) }
            await store.lock()
            do { _ = try live.read(offset: 0, count: 1); expect(false, "active reader not revoked") }
            catch { expect((error as? FMError) == .locked, "active reader revoked") }
            let fresh = try await store.unlockSession(passcode: "2468")
            await expectError("retired session cannot enumerate", { ($0 as? FMError) == .locked }) { _ = try await store.list(parent: nil, session: old) }
            await expectError("retired session cannot open reader", { ($0 as? FMError) == .locked }) { _ = try await store.reader(for: editable.id, session: old) }
            await expectError("retired session cannot import", { ($0 as? FMError) == .locked }) {
                _ = try await store.importData(Data([0]), name: "late.bin", parent: nil, session: old)
            }
            await expectError("retired session cannot discard", { ($0 as? FMError) == .locked }) {
                try await store.discardTransfer(transfer, session: old)
            }
            let original = try await store.importData(Data("original".utf8), name: "replace.txt", parent: nil, session: fresh)
            let candidate = try await store.importData(Data("candidate".utf8), name: "replace.txt", parent: nil, uniquing: true, session: fresh)
            await expectError("wrong original witness", { ($0 as? FMError) == .conflict }) {
                try await store.commitImportReplacement(candidate: candidate.id, replacing: original.id, named: original.name, parent: nil, session: fresh, expectedOriginalStorage: UUID())
            }
            let before = try await store.item(original.id)
            expect(before.trashed == nil, "failed replace leaves old destination")
            try await store.commitImportReplacement(candidate: candidate.id, replacing: original.id, named: original.name, parent: nil, session: fresh, expectedOriginalStorage: original.storageID)
            let after = try await store.item(original.id), published = try await store.item(candidate.id)
            expect(after.trashed != nil && published.name == original.name, "replace publishes atomically")
            _ = try await store.restoreFromTrash([original.id])
            expect(await contents(store, original.id) == Data("original".utf8), "replaced original recoverable")
            let folder = try await store.createFolder(name: "Move source", parent: nil, session: fresh)
            let receiptFolder = try await store.createFolder(name: "Receipts", parent: nil, session: fresh)
            let fixture = base.deletingLastPathComponent().appendingPathComponent("receipt-inputs")
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
            let sources = try (0..<35).map { i -> URL in
                let url = fixture.appendingPathComponent("row-\(i).bin")
                try Data([UInt8(i)]).write(to: url)
                return url
            }
            let receipt = ImportReceipt()
            let imported = try await store.importFiles(sources + [fixture.appendingPathComponent("missing")], parent: receiptFolder.id, session: fresh, committed: { receipt.append($0) })
            expect(imported.items.count == 35 && imported.failures.count == 1, "batch imports preserve successful files")
            expect(receipt.snapshot() == imported.items.map(\.id), "each committed batch reports exact undo receipts")
            let moving = try await store.importData(Data([8]), name: published.name, parent: folder.id, session: fresh)
            try await store.commitMoveReplacement(candidate: moving.id, replacing: candidate.id, named: published.name, from: folder.id, to: nil, session: fresh, expectedOriginalStorage: candidate.storageID, expectedCandidateStorage: moving.storageID)
            let moved = try await store.item(moving.id), retired = try await store.item(candidate.id)
            expect(moved.parent == nil && retired.trashed != nil, "atomic move replace")
            try await store.discardTransfer(transfer, session: fresh)
            await store.lock()
            print("SESSION_TOMBSTONE_AND_TRACKS passed")
        } catch { expect(false, "session/tombstone guards: " + String(describing: error)) }
    }
    static func spoolRecoveryChecks(_ base: URL, seed: UInt64) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            var random = Random(state: seed)
            for round in 0..<24 {
                let url = base.appendingPathComponent("track-\(round)")
                let key = SymmetricKey(size: .bits256), id = UUID()
                let first = Data(repeating: UInt8(round), count: random.int(1...SealedSpool.block-1))
                let second = Data(repeating: UInt8(round+42), count: random.int(SealedSpool.block...2*SealedSpool.block))
                let spool = try SealedSpool(url: url, key: key, identity: id, committedLength: 0)
                try spool.append(first); _ = try spool.commit()
                let marker = url.appendingPathExtension("tail"), before = try FileSystemSupport.Stamp(url.appendingPathExtension("tail"))
                _ = try spool.commit()
                let after = try FileSystemSupport.Stamp(marker)
                expect(before == after, "unchanged checkpoint no write")
                try spool.append(second); spool.close()
                let file = try FileHandle(forUpdating: url)
                try file.seek(toOffset: 40); try file.write(contentsOf: Data([0xDE,0xAD])); try file.close()
                let resumed = try SealedSpool(url: url, key: key, identity: id, committedLength: Int64(first.count))
                let recovered = try resumed.reader().read(first.count+10)
                expect(recovered == first, "torn new record preserves previous tail")
                try resumed.append(second); _ = try resumed.commit(); resumed.close()
                let rolled = try SealedSpool(url: url, key: key, identity: id, committedLength: Int64(first.count))
                let prefix = try rolled.reader().read(first.count+10)
                expect(prefix == first, "rollback to old control preserves tail")
                try rolled.append(second); _ = try rolled.commit(); rolled.close()
                let completed = try SealedSpool(url: url, key: key, identity: id, committedLength: Int64(first.count+second.count))
                let output = try completed.reader().read(first.count+second.count+10)
                expect(output == first+second, "exact resumed output")
                completed.close()
                try fm.removeItem(at: url); try fm.removeItem(at: marker)
            }
            let path = base.appendingPathComponent("public"), plain = try PlainSpool(url: path)
            try plain.append(Data([1,2,3])); try plain.truncate(to: 2)
            let stamp = try FileSystemSupport.Stamp(path)
            expect(stamp.length == 0, "public rollback without disk flush")
            _ = try plain.commit(); try plain.append(Data([4,5])); plain.close()
            let data = try Data(contentsOf: path)
            expect(data == Data([1,2]), "uncommitted tail stays in RAM")
            let direct = try PlainSpool(url: path), large = Data(repeating: 7, count: 2*SealedSpool.block+123)
            try direct.append(Data([3])); try direct.append(large); try direct.append(Data([4])); _ = try direct.commit(); direct.close()
            let finalData = try Data(contentsOf: path)
            expect(finalData == Data([1,2,3])+large+Data([4]), "direct large append ordered")
            print("SPOOL_RECOVERY passed 24 tears and rollback/replay")
        } catch { expect(false, "spool recovery: " + String(describing: error)) }
    }

    static func vaultFlows(_ base: URL) async {
        let keys = MemoryDeviceKeyStore()
        let root = base.appendingPathComponent("Index", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let store = VaultStore(root: root, keys: keys)
        await expectError("setup rejects letters", { if case .unsupported? = $0 as? FMError { return true }; return false }) { try await store.setup(passcode: "12ab") }
        guard await ok("setup", { try await store.setup(passcode: "2468") }) != nil else { return }
        let unlocked = await store.unlocked; expect(unlocked, "setup opens the library")
        let security = try? await store.security()
        expect(security?.mainLibrary == true && security?.secondPasscode == false, "security after setup \(String(describing: security))")
        expect((try? VaultCatalog.read(root))?.passcode?.iterations == VaultCatalog.iterations, "passcode slot written")
        expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(VaultCatalog.copyName).path), "hidden catalog copy written")
        guard let trips = await ok("create folder", { try await store.createFolder(name: "Trips", parent: nil) }),
              let note = await ok("import data", { try await store.importData(Data("hello".utf8), name: "note.txt", parent: trips.id) }) else { return }
        _ = await ok("poster") { try await store.setThumbnail(note.id, choice: .still(at: 4)) }
        _ = await ok("rename") { try await store.rename(note.id, name: "Note.txt") }
        await expectError("name clash", { ($0 as? FMError) == .nameTaken }) { try await store.createFolder(name: "trips", parent: nil) }
        let before = await records(store)
        await store.lock()

        // Wrong passcodes and the persistent delay.
        for attempt in 1...6 {
            await expectError("wrong passcode \(attempt)", { ($0 as? FMError) == .wrongPasscode }) { try await store.unlock(passcode: "1111") }
        }
        await expectError("lockout after six failures", { if case .lockedOut(let seconds)? = $0 as? FMError { return (55...60).contains(seconds) }; return false }) { try await store.unlock(passcode: "2468") }
        let restarted = VaultStore(root: root, keys: keys)
        await expectError("lockout survives a restart", { if case .lockedOut? = $0 as? FMError { return true }; return false }) { try await restarted.unlock(passcode: "2468") }
        let status = await restarted.lockoutStatus()
        expect(status.failures == 6 && status.remaining > 50, "lockout status \(status)")
        await expectError("Face ID needs to be turned on first") { try await restarted.unlockWithBiometrics(reason: "test") }
        // Time passes (the stored deadline moves into the past).
        try? keys.saveAttempts(UnlockAttempts(failures: 6, lockedUntil: 0), for: VaultCatalog.read(root).vaultID)
        _ = await ok("unlock after the delay") { try await restarted.unlock(passcode: "2468") }
        let missed = await restarted.takeFailureNotice()
        expect(missed?.failures == 6, "failures reported after the unlock: \(String(describing: missed))")
        expect(await restarted.takeFailureNotice() == nil, "the notice is reported once")
        expect((try? await restarted.verifySample(files: 50)) == [], "integrity sample of a sound library")
        expect(await records(restarted) == before, "records survive lock and reload")
        expect(await contents(restarted, note.id) == Data("hello".utf8), "content readable")
        expect(await restarted.lockoutStatus().failures == 0, "success resets failures")
        await restarted.lock()

        // The passcode is all it takes: on another device, and after the Keychain is lost.
        let copyRoot = base.appendingPathComponent("Copy/Index", isDirectory: true)
        copyDirectory(root, copyRoot)
        let copy = VaultStore(root: copyRoot, keys: MemoryDeviceKeyStore())
        _ = await ok("a copy opens with the passcode on another device") { try await copy.unlock(passcode: "2468") }
        expect(await records(copy) == before, "the copy has the same records")
        await copy.lock()
        // A lost main catalog: the hidden copy opens the library, and the next change rewrites both.
        try? FileManager.default.removeItem(at: copyRoot.appendingPathComponent(VaultCatalog.fileName))
        expect(await copy.exists, "the library still exists with only the hidden catalog copy")
        _ = await ok("the hidden catalog copy opens the library") { try await copy.unlock(passcode: "2468") }
        _ = await ok("a passcode change rewrites both copies") { try await copy.changePasscode(current: "2468", new: "1357") }
        expect(FileManager.default.fileExists(atPath: copyRoot.appendingPathComponent(VaultCatalog.fileName).path), "main catalog written again")
        await copy.lock()
        // A damaged main catalog is read from the copy too.
        try? Data("{ not a catalog".utf8).write(to: copyRoot.appendingPathComponent(VaultCatalog.fileName))
        _ = await ok("a damaged catalog falls back to its copy") { try await copy.unlock(passcode: "1357") }
        await copy.lock()

        // Second passcode.
        _ = await ok("unlock main") { try await restarted.unlock(passcode: "2468") }
        await expectError("second passcode must differ") { try await restarted.setSecondPasscode("2468") }
        _ = await ok("set second passcode") { try await restarted.setSecondPasscode("8024") }
        expect((try? await restarted.security())?.secondPasscode == true, "second passcode reported")
        await expectError("main passcode cannot equal the second") { try await restarted.changePasscode(current: "2468", new: "8024") }
        await restarted.lock()
        _ = await ok("second passcode opens the second library") { try await restarted.unlock(passcode: "8024") }
        expect((try? await restarted.security())?.mainLibrary == false, "second library is not the main one")
        expect((try? await restarted.list(parent: nil))?.isEmpty == true, "second library starts empty")
        let decoyNote = await ok("write in second library") { try await restarted.createText(name: "groceries.txt", text: "milk", parent: nil) }
        await expectError("second library cannot set a second passcode") { try await restarted.setSecondPasscode("5555") }
        await restarted.lock()
        _ = await ok("main again") { try await restarted.unlock(passcode: "2468") }
        expect(await records(restarted) == before, "main library unaffected by the second")

        // Face ID.
        _ = await ok("enable Face ID") { try await restarted.enableBiometrics(passcode: "2468") }
        await restarted.lock()
        _ = await ok("Face ID unlock") { try await restarted.unlockWithBiometrics(reason: "test") }
        expect((try? await restarted.security())?.mainLibrary == true, "Face ID opens the main library")
        _ = await ok("change passcode") { try await restarted.changePasscode(current: "2468", new: "9753") }
        await restarted.lock()
        await expectError("one wrong passcode before Face ID") { try await restarted.unlock(passcode: "1111") }
        _ = await ok("Face ID after a passcode change") { try await restarted.unlockWithBiometrics(reason: "test") }
        expect(await restarted.lockoutStatus().failures == 0, "Face ID clears earlier failures")
        expect(await restarted.takeFailureNotice()?.failures == 1, "Face ID reports earlier failures")
        // A lockout someone else caused does not block the owner's Face ID.
        await restarted.lock()
        for _ in 0..<6 { await expectError("wrong passcode before Face ID") { try await restarted.unlock(passcode: "0000") } }
        await expectError("keypad locked out", { if case .lockedOut? = $0 as? FMError { return true }; return false }) { try await restarted.unlock(passcode: "9753") }
        _ = await ok("Face ID during a lockout") { try await restarted.unlockWithBiometrics(reason: "test") }
        expect(await restarted.lockoutStatus().failures == 0, "Face ID ends the lockout")
        keys.cancelBiometrics = true
        await restarted.lock()
        await expectError("cancelled Face ID", { $0 is CancellationError }) { try await restarted.unlockWithBiometrics(reason: "test") }
        _ = await ok("the new passcode works") { try await restarted.unlock(passcode: "9753") }

        // Backup, then restore on a new device with the passcode.
        let backups = base.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        guard let backup = await ok("backup", { try await restarted.backup(into: backups) }) else { return }
        expect(backup.damaged.isEmpty, "backup of a sound library")
        await restarted.lock()
        let fresh = VaultStore(root: base.appendingPathComponent("Fresh/Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        await expectError("restore with a wrong passcode creates nothing", { ($0 as? FMError) == .wrongPasscode }) {
            try await fresh.restore(from: backup.folder, passcode: "1111")
        }
        expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("Fresh/Index").path), "nothing published after a wrong passcode")
        // The folder that holds the backup is enough to find it.
        let report = await ok("restore") { try await fresh.restore(from: backups, passcode: "9753") }
        expect(report?.files == 1 && report?.missing == [] && report?.incomplete == false, "restore report \(String(describing: report))")
        expect(await records(fresh) == before, "restored records match")
        expect(await contents(fresh, note.id) == Data("hello".utf8), "restored content")
        await expectError("restore never replaces a library") { try await fresh.restore(from: backup.folder, passcode: "9753") }
        await fresh.lock()
        _ = await ok("the second passcode works after a restore") { try await fresh.unlock(passcode: "8024") }
        if let decoyNote { expect(await contents(fresh, decoyNote.id) == Data("milk".utf8), "second library content restored") }
        await fresh.lock()
        // A damaged file in the backup is reported; everything else is restored.
        let damagedBlob = backup.folder.appendingPathComponent("Index/" + note.storageID.uuidString.lowercased() + ".dat")
        if var bytes = try? Data(contentsOf: damagedBlob) { bytes[bytes.count - 1] ^= 1; try? bytes.write(to: damagedBlob) }
        let partial = VaultStore(root: base.appendingPathComponent("Partial/Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        let partialReport = await ok("restore with a damaged file") { try await partial.restore(from: backup.folder, passcode: "9753") }
        expect(partialReport?.missing == ["Note.txt"] && partialReport?.files == 0, "damaged file reported: \(String(describing: partialReport))")
        expect((try? await partial.folders())?.map(\.name) == ["Trips"], "folders restored around the damaged file")
        await partial.lock()

        // The unlock-time sample finds a damaged file in the library.
        let libraryBlob = root.appendingPathComponent(note.storageID.uuidString.lowercased() + ".dat")
        if var bytes = try? Data(contentsOf: libraryBlob) { bytes[bytes.count - 1] ^= 1; try? bytes.write(to: libraryBlob) }
        _ = await ok("unlock for the integrity sample") { try await restarted.unlock(passcode: "9753") }
        expect((try? await restarted.verifySample(files: 50)) == ["Note.txt"], "integrity sample names the damaged file")
        let damagedBackup = await ok("a backup with a damaged file still completes") { try await restarted.backup(into: backups) }
        expect(damagedBackup?.damaged == ["Note.txt"], "backup names the damaged file")
        _ = await ok("remove second library") { try await restarted.removeSecondPasscode(erasingContents: true) }
        await restarted.lock()
        await expectError("erased second library no longer opens") { try await restarted.unlock(passcode: "8024") }
        print("VAULT_FLOWS done")
    }
}
