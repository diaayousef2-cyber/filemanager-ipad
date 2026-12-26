// Damaged, cut and missing metadata: the library opens and no kept file is lost.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension VaultChecks {
    // MARK: File safety

    static func journalOffsets(_ data: Data) -> [Int] {
        var offsets: [Int] = [VaultLedger.headerLength], cursor = VaultLedger.headerLength
        while cursor + 4 <= data.count {
            let length = Int(data[cursor]) | Int(data[cursor + 1]) << 8 | Int(data[cursor + 2]) << 16 | Int(data[cursor + 3]) << 24
            cursor += 4 + length; offsets.append(cursor)
        }
        return offsets
    }
    /// What survives crashes and damage: nothing a person kept is ever lost, and nothing
    /// they deleted comes back.
    static func safetyChecks(_ base: URL) async {
        let fm = FileManager.default
        let keys = MemoryDeviceKeyStore()
        let root = base.appendingPathComponent("Index", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        let store = VaultStore(root: root, keys: keys)
        guard await ok("setup", { try await store.setup(passcode: "2468") }) != nil,
              let kept = await ok("import kept", { try await store.importData(Data("kept".utf8), name: "kept.txt", parent: nil) }),
              await ok("import lost", { try await store.importData(Data("lost data".utf8), name: "lost.txt", parent: nil) }) != nil else { return }
        await store.lock()
        let journal = root.appendingPathComponent(VaultLedger.journalName)
        let marker = root.appendingPathComponent(VaultStore.sessionMarker)
        // The app was killed between writing a file and recording it.
        if let data = try? Data(contentsOf: journal) {
            let offsets = journalOffsets(data)
            try? data.prefix(offsets[offsets.count - 2]).write(to: journal)
        }
        try? Data().write(to: marker)
        let reopened = VaultStore(root: root, keys: keys)
        _ = await ok("unlock after an unclean end") { try await reopened.unlock(passcode: "2468") }
        let repair = await reopened.takeRepairNotice()
        expect(repair?.recoveredFiles == 1, "unrecorded file recovered: \(String(describing: repair))")
        let files = (try? await reopened.allFiles()) ?? []
        let recovered = files.first { $0.name == "Recovered File.txt" }
        expect(recovered != nil, "recovered file named by its content: \(files.map(\.name))")
        if let recovered {
            expect(await contents(reopened, recovered.id) == Data("lost data".utf8), "recovered content")
            expect((try? await reopened.item(recovered.parent ?? UUID()))?.name == "Recovered Files", "placed in Recovered Files")
        }
        expect((try? await reopened.recoverLostFiles()) == 0, "nothing more to recover")
        await reopened.lock()
        expect(!fm.fileExists(atPath: marker.path), "a clean lock removes the marker")
        _ = await ok("clean unlock") { try await reopened.unlock(passcode: "2468") }
        expect(await reopened.takeRepairNotice() == nil, "a clean session repairs nothing")
        expect(!fm.fileExists(atPath: marker.path), "read-only sessions do not write a marker")

        // Data set aside for a deletion: the recorded deletion wins; an unrecorded one is undone.
        guard let gone = await ok("import gone", { try await reopened.importData(Data("delete me".utf8), name: "gone.txt", parent: nil) }) else { return }
        let goneBlob = root.appendingPathComponent(gone.storageID.uuidString.lowercased() + ".dat")
        let goneBytes = try? Data(contentsOf: goneBlob)
        _ = await ok("delete permanently") { try await reopened.deletePermanently([gone.id]) }
        expect(!fm.fileExists(atPath: goneBlob.path), "deleted data removed")
        let leftovers = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasSuffix(".deleted") }
        expect(leftovers.isEmpty, "nothing set aside after a completed deletion")
        await reopened.lock()
        let keptBlob = root.appendingPathComponent(kept.storageID.uuidString.lowercased() + ".dat")
        try? goneBytes?.write(to: root.appendingPathComponent(gone.storageID.uuidString.lowercased() + ".deleted"))
        try? fm.moveItem(at: keptBlob, to: root.appendingPathComponent(kept.storageID.uuidString.lowercased() + ".deleted"))
        try? Data().write(to: marker)
        _ = await ok("unlock after an interrupted deletion") { try await reopened.unlock(passcode: "2468") }
        expect(await contents(reopened, kept.id) == Data("kept".utf8), "a kept file gets its data back")
        let names = ((try? await reopened.allFiles()) ?? []).map(\.name)
        expect(!names.contains("gone.txt") && names.filter({ $0.hasPrefix("Recovered File") }).count == 1, "a deleted file does not come back: \(names)")
        expect(!fm.fileExists(atPath: root.appendingPathComponent(gone.storageID.uuidString.lowercased() + ".deleted").path), "settled leftovers removed")
        // Data that is not ours is never adopted.
        let foreign = root.appendingPathComponent(UUID().uuidString.lowercased() + ".dat")
        try? Data((0..<500).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: foreign)
        expect((try? await reopened.recoverLostFiles()) == 0 && fm.fileExists(atPath: foreign.path), "foreign data ignored and kept")
        try? fm.removeItem(at: foreign)
        await reopened.lock()

        // A damaged file list falls back to the previous one and rescues the rest by name.
        let second = VaultStore(root: base.appendingPathComponent("Rebuild/Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        let rebuildRoot = base.appendingPathComponent("Rebuild/Index", isDirectory: true)
        try? fm.createDirectory(at: rebuildRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard await ok("setup rebuild", { try await second.setup(passcode: "2468") }) != nil,
              let early = await ok("early file", { try await second.importData(Data("early".utf8), name: "early.txt", parent: nil) }) else { return }
        VaultLedger.compactionFloor = 1
        await second.lock()                       // compacts: the previous snapshot has no files
        VaultLedger.compactionFloor = 4 * 1_048_576
        _ = await ok("unlock rebuild") { try await second.unlock(passcode: "2468") }
        guard let album = await ok("album", { try await second.createFolder(name: "Album", parent: nil) }),
              let top = await ok("top file", { try await second.importData(Data("top".utf8), name: "top.txt", parent: nil) }),
              let inside = await ok("inside file", { try await second.importData(Data("inside".utf8), name: "inside.txt", parent: album.id) }) else { return }
        await second.lock()
        let snapshot = rebuildRoot.appendingPathComponent(VaultLedger.snapshotName)
        if var bytes = try? Data(contentsOf: snapshot) { bytes[bytes.count - 2] ^= 1; try? bytes.write(to: snapshot) }
        _ = await ok("a damaged file list still opens") { try await second.unlock(passcode: "2468") }
        let rebuild = await second.takeRepairNotice()
        expect(rebuild?.rebuilt == true && rebuild?.recoveredFiles == 1, "rebuilt from the journal and one file recovered: \(String(describing: rebuild))")
        let rebuilt = (try? await second.allFiles()) ?? []
        let byName = Dictionary(rebuilt.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        expect(byName["top.txt"]?.id == top.id && byName["top.txt"]?.parent == nil, "a file named in the journal is where it was: \(rebuilt.map(\.name))")
        expect(byName["inside.txt"]?.parent == album.id && byName["Recovered File.txt"] != nil, "every file is back, in its folder: \(rebuilt.map(\.name))")
        for (name, text) in [("top.txt", "top"), ("inside.txt", "inside"), ("Recovered File.txt", "early")] {
            if let item = byName[name] { expect(await contents(second, item.id) == Data(text.utf8), "content of \(name)") }
        }
        expect(((try? fm.contentsOfDirectory(atPath: rebuildRoot.path)) ?? []).contains { $0.hasPrefix("damaged-") }, "damaged file list kept for recovery")
        _ = (early, top, inside)
        await second.lock()
        // An interrupted compaction: the previous snapshot with its own journal loses nothing.
        let expected: [UUID: LibraryItem]
        _ = await ok("unlock") { try await second.unlock(passcode: "2468") }
        _ = await ok("one more") { try await second.createFolder(name: "One more", parent: nil) }
        expected = await records(second)
        await second.lock()
        try? fm.removeItem(at: rebuildRoot.appendingPathComponent(VaultLedger.previousName))
        try? fm.moveItem(at: snapshot, to: rebuildRoot.appendingPathComponent(VaultLedger.previousName))
        _ = await ok("open from the previous snapshot") { try await second.unlock(passcode: "2468") }
        expect(await records(second) == expected, "the previous snapshot with its journal loses nothing")
        expect(await second.takeRepairNotice() == nil, "nothing to report")
        await second.lock()
        print("FILE_SAFETY done")
    }

    // MARK: Journal crash simulation

    static func journalCrashChecks(_ base: URL) async {
        let keys = MemoryDeviceKeyStore()
        let root = base.appendingPathComponent("Index", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let store = VaultStore(root: root, keys: keys)
        guard await ok("setup", { try await store.setup(passcode: "2468") }) != nil else { return }
        var states: [[UUID: LibraryItem]] = [await records(store)]
        for index in 0..<12 {
            _ = await ok("folder \(index)") { try await store.createFolder(name: "Folder \(index)", parent: nil) }
            states.append(await records(store))
        }
        await store.lock()
        let journal = root.appendingPathComponent(VaultLedger.journalName)
        guard let original = try? Data(contentsOf: journal) else { expect(false, "journal readable"); return }
        func reopen(_ label: String) async -> (records: [UUID: LibraryItem], damaged: Bool)? {
            let fresh = VaultStore(root: root, keys: keys)
            guard await ok(label, { try await fresh.unlock(passcode: "2468") }) != nil else { return nil }
            let result = (await records(fresh), await fresh.takeRepairNotice()?.droppedChanges == true)
            await fresh.lock()
            return result
        }
        let baseline = root.appendingPathComponent(VaultLedger.snapshotName)
        guard let originalSnapshot = try? Data(contentsOf: baseline) else { expect(false, "snapshot readable"); return }
        func restoreJournal() {
            // A complete bad final frame now triggers a fresh snapshot as well.
            // Each injection must start with the original matching pair.
            try? originalSnapshot.write(to: baseline)
            try? original.write(to: journal)
        }
        // Record boundaries.
        var offsets: [Int] = [VaultLedger.headerLength], cursor = VaultLedger.headerLength
        while cursor + 4 <= original.count {
            let length = Int(original[cursor]) | Int(original[cursor + 1]) << 8 | Int(original[cursor + 2]) << 16 | Int(original[cursor + 3]) << 24
            cursor += 4 + length; offsets.append(cursor)
        }
        expect(offsets.count == 13 && offsets.last == original.count, "twelve records, \(offsets.count - 1) found")

        for (label, mutate) in [
            ("zero tail", { (data: inout Data) in data.append(Data(count: 300)) }),
            ("partial length", { (data: inout Data) in data.append(contentsOf: [0x40, 0x00]) }),
            ("record past the end", { (data: inout Data) in data.append(contentsOf: [0xFF, 0x00, 0x00, 0x00, 1, 2, 3]) }),
        ] as [(String, (inout Data) -> Void)] {
            var data = original; mutate(&data); try? data.write(to: journal)
            let result = await reopen(label)
            expect(result?.records == states.last && result?.damaged == false, label + ": all changes kept")
            expect((try? Data(contentsOf: journal)) == original, label + ": tail truncated")
            restoreJournal()
        }
        // The final record cut short or corrupted: the last change is lost, nothing else.
        for (label, cut) in [("final record cut", 5), ("final record corrupted", 0)] {
            var data = original
            if cut > 0 { data.removeLast(cut) } else { data[data.count - 3] ^= 0x10 }
            try? data.write(to: journal)
            let result = await reopen(label)
            expect(result?.records == states[11] && result?.damaged == (cut == 0), label + ": state before the last change")
            restoreJournal()
        }
        // Damage in the middle: only the damaged change is lost, and the library says so.
        var damaged = original
        damaged[offsets[3] + 20] ^= 0x01
        try? damaged.write(to: journal)
        let middle = await reopen("middle damage")
        let surviving = states[12].filter { id, _ in states[4][id] == nil || states[3][id] != nil }
        expect(surviving.count == states[12].count - 1 && middle?.records == surviving && middle?.damaged == true, "middle damage costs only the damaged change")
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.contains { $0.hasPrefix("damaged-") } == true
        expect(kept, "damaged journal kept for recovery")
        // After the repair, new changes are recorded on top of the consistent state.
        let repaired = VaultStore(root: root, keys: keys)
        _ = await ok("unlock after repair") { try await repaired.unlock(passcode: "2468") }
        _ = await ok("change after repair") { try await repaired.createFolder(name: "After", parent: nil) }
        let afterRepair = await records(repaired)
        await repaired.lock()
        expect(await reopen("reload after repair")?.records == afterRepair, "changes after the repair persist")

        // A journal from before a compaction is ignored: the snapshot already holds it.
        let stale = (try? Data(contentsOf: journal)) ?? Data()
        let compacting = VaultStore(root: root, keys: keys)
        _ = await ok("unlock") { try await compacting.unlock(passcode: "2468") }
        // Enough changes for a compaction: more than half the snapshot.
        for index in 0..<20 { _ = await ok("more changes") { try await compacting.createFolder(name: "Later \(index)", parent: nil) } }
        let backups = base.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let beforeBackup = try? Data(contentsOf: root.appendingPathComponent(VaultLedger.snapshotName))
        let beforeJournal = try? Data(contentsOf: journal)
        _ = await ok("backup without compaction") { try await compacting.backup(into: backups) }
        expect((try? Data(contentsOf: root.appendingPathComponent(VaultLedger.snapshotName))) == beforeBackup, "backup leaves the snapshot alone")
        expect((try? Data(contentsOf: journal)) == beforeJournal, "backup leaves the journal alone")
        let compacted = await records(compacting)
        let floor = VaultLedger.compactionFloor
        VaultLedger.compactionFloor = 1
        await compacting.lock()
        VaultLedger.compactionFloor = floor
        try? stale.write(to: journal)
        expect(await reopen("stale journal")?.records == compacted, "stale journal ignored")
        // A damaged snapshot no longer stops the library from opening.
        let snapshot = root.appendingPathComponent(VaultLedger.snapshotName)
        if var bytes = try? Data(contentsOf: snapshot) {
            bytes[bytes.count - 2] ^= 0x01; try? bytes.write(to: snapshot)
            let broken = VaultStore(root: root, keys: keys)
            _ = await ok("a damaged snapshot falls back") { try await broken.unlock(passcode: "2468") }
            expect(await broken.takeRepairNotice()?.rebuilt == true, "the fallback is reported")
            await broken.lock()
        }
        print("JOURNAL_CRASH done")
    }

    // MARK: Crash fuzz

    /// Random libraries, a crash, then random damage to the metadata. The library must
    /// open, every kept file must still be readable, and no deleted file may come back.
    static func crashFuzz(_ base: URL, seed: UInt64, rounds: Int) async {
        let fm = FileManager.default
        var random = Random(state: seed)
        var counts: [String: Int] = [:]
        for round in 0..<rounds {
            let root = base.appendingPathComponent("round-\(round)/Index", isDirectory: true)
            try? fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            let keys = MemoryDeviceKeyStore()
            let store = VaultStore(root: root, keys: keys)
            guard await ok("setup \(round)", { try await store.setup(passcode: "2468") }) != nil else { continue }
            var kept: [UUID: Data] = [:], deleted: [Data] = []
            var folders: [UUID?] = [nil]
            for step in 0..<random.int(4...30) {
                switch random.int(0...9) {
                case 0, 1, 2, 3:
                    let data = Data("round \(round) step \(step) ".utf8) + Data((0..<random.int(0...3000)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
                    if let item = try? await store.importData(data, name: random.pick(["a.txt", "photo.jpg", "clip.mov", "b"]), parent: random.pick(folders), uniquing: true) { kept[item.id] = data }
                case 4:
                    if let folder = try? await store.createFolder(name: random.pick(["Trips", "Work", "x"]), parent: random.pick(folders), uniquing: true) { folders.append(folder.id) }
                case 5:
                    if let id = kept.keys.randomElement(using: &random), (try? await store.deletePermanently([id])) != nil, let data = kept.removeValue(forKey: id) { deleted.append(data) }
                case 6:
                    if let id = kept.keys.randomElement(using: &random) { try? await store.moveToTrash([id]) }
                case 7:
                    if let id = kept.keys.randomElement(using: &random) { _ = try? await store.transfer([id], to: random.pick(folders), copy: false) }
                case 8:
                    if let id = kept.keys.randomElement(using: &random) { try? await store.rename(id, name: "renamed \(step).txt") }
                default:
                    // Sometimes the library locks and compacts in between.
                    VaultLedger.compactionFloor = random.chance(50) ? 1 : 4 * 1_048_576
                    await store.lock()
                    VaultLedger.compactionFloor = 4 * 1_048_576
                    _ = try? await store.unlock(passcode: "2468")
                }
            }
            await store.lock()
            // The crash: the app ended without locking, then something damaged the metadata.
            try? Data().write(to: root.appendingPathComponent(VaultStore.sessionMarker))
            let journal = root.appendingPathComponent(VaultLedger.journalName)
            let snapshot = root.appendingPathComponent(VaultLedger.snapshotName)
            let damage = random.pick(["journal cut", "journal flip", "journal zero tail", "snapshot flip", "snapshot gone", "journal gone", "catalog gone", "both lists damaged", "none"])
            counts[damage, default: 0] += 1
            func flip(_ url: URL) { if var bytes = try? Data(contentsOf: url), !bytes.isEmpty { let i = random.int(0...bytes.count - 1); bytes[i] ^= UInt8(1 << random.int(0...7)); try? bytes.write(to: url) } }
            switch damage {
            case "journal cut": if let bytes = try? Data(contentsOf: journal) { try? bytes.prefix(random.int(24...max(24, bytes.count))).write(to: journal) }
            case "journal flip": flip(journal)
            case "journal zero tail": if var bytes = try? Data(contentsOf: journal) { bytes.append(Data(count: random.int(1...400))); try? bytes.write(to: journal) }
            case "snapshot flip": flip(snapshot)
            case "snapshot gone": try? fm.removeItem(at: snapshot)
            case "journal gone": try? fm.removeItem(at: journal)
            case "catalog gone": try? fm.removeItem(at: root.appendingPathComponent(VaultCatalog.fileName))
            case "both lists damaged": flip(snapshot); flip(root.appendingPathComponent(VaultLedger.previousName))
            default: break
            }
            let reopened = VaultStore(root: root, keys: keys)
            guard await ok("round \(round) opens after '\(damage)'", { try await reopened.unlock(passcode: "2468") }) != nil else { continue }
            var readable = Set<Data>()
            for item in await records(reopened).values where !item.folder {
                if let data = await contents(reopened, item.id) { readable.insert(data) }
            }
            let lost = kept.values.filter { !readable.contains($0) }.count
            expect(lost == 0, "round \(round) after '\(damage)': \(lost) of \(kept.count) kept files unreadable")
            expect(deleted.allSatisfy { !readable.contains($0) }, "round \(round) after '\(damage)': a deleted file came back")
            await reopened.lock()
            try? fm.removeItem(at: root.deletingLastPathComponent())
        }
        print("CRASH_FUZZ rounds=\(rounds) damage=\(counts.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
    }

    // MARK: Compaction timing

    /// Changes never rewrite the snapshot; locking does, and nothing is lost.
    static func compactionChecks(_ base: URL) async {
        let keys = MemoryDeviceKeyStore()
        let root = base.appendingPathComponent("Index", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let store = VaultStore(root: root, keys: keys)
        guard await ok("setup", { try await store.setup(passcode: "2468") }) != nil else { return }
        VaultLedger.compactionFloor = 1
        defer { VaultLedger.compactionFloor = 4 * 1_048_576 }
        let snapshot = root.appendingPathComponent(VaultLedger.snapshotName)
        let before = try? Data(contentsOf: snapshot)
        for index in 0..<40 { _ = await ok("folder \(index)") { try await store.createFolder(name: "F\(index)", parent: nil) } }
        expect((try? Data(contentsOf: snapshot)) == before, "changes leave the snapshot alone")
        let expected = await records(store)
        await store.lock()
        expect((try? Data(contentsOf: snapshot)) != before, "locking compacts")
        let journal = (try? Data(contentsOf: root.appendingPathComponent(VaultLedger.journalName)))?.count
        expect(journal == VaultLedger.headerLength, "journal empty after compaction: \(journal ?? -1)")
        _ = await ok("reopen") { try await store.unlock(passcode: "2468") }
        expect(await records(store) == expected, "records survive compaction at lock")
        await store.lock()
        print("COMPACTION done")
    }

    static func largeSnapshotChecks(_ base: URL) async {
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let key = SymmetricKey(size: .bits256)
            let items = (0..<30_000).map { index -> LibraryItem in
                var item = LibraryItem(name: "row-\(index)-" + String(repeating: "a", count: index % 190), folder: index % 3 == 0)
                if index % 7 == 0 { item.added = nil; item.created = nil }
                if !item.folder && index % 9 == 0 { item.contentID = UUID() }
                if index % 11 == 0 { item.trashed = Date(timeIntervalSinceReferenceDate: Double(index)) }
                return item
            }
            let ledger = try VaultLedger.create(in: base, master: key, items: items)
            let reader = try CryptoReader(url: ledger.snapshotURL, master: key, domain: VaultLedger.domain)
            defer { reader.revoke(); ledger.close() }
            let reference = InventoryCodec.encodeSnapshot(items, count: items.count)
            let bytes = try reader.all()
            var decoded: [LibraryItem] = []
            try InventoryCodec.decodeSnapshot(reader, maximum: VaultLedger.maximumSnapshot) { decoded.append($0) }
            expect(reference == bytes && decoded == items, "streamed snapshot matches canonical record encoding")
            // One damaged megabyte costs the records in it and the two it cuts, wherever it is.
            let original = try Data(contentsOf: ledger.snapshotURL), record = CryptoReader.chunkSize + 28
            for chunk in 0..<Int(CryptoReader.records(reader.size)) {
                var damaged = original
                damaged[64 + chunk * record + 100] ^= 0x04
                let copy = base.appendingPathComponent("damaged-\(chunk).dat")
                try damaged.write(to: copy)
                let broken = try CryptoReader(url: copy, master: key, domain: VaultLedger.domain)
                defer { broken.revoke() }
                let kept = try InventoryCodec.survivors(broken, maximum: VaultLedger.maximumSnapshot)
                let known = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                let share = Double(CryptoReader.chunkSize) / Double(reference.count) * Double(items.count)
                expect(kept.allSatisfy { known[$0.id] == $0 }, "chunk \(chunk): survivors are genuine")
                expect(Double(kept.count) > Double(items.count) - share * 1.25, "chunk \(chunk): \(kept.count) of \(items.count) records survive")
            }
            print("STREAMED_SNAPSHOT records=\(items.count) bytes=\(reference.count) chunk=\(CryptoReader.chunkSize)")
        } catch { expect(false, "streamed snapshot: \(error)") }
    }
}
