// Bringing an earlier backup up to date, and opening a library again, stopped at every step.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension VaultChecks {
    /// What restoring `backup` in place of a library gives, or nil when it is refused.
    private static func restored(_ backup: URL, in scratch: URL, passcodes: [String]) async throws -> Picture? {
        try? FileManager.default.removeItem(at: scratch)
        for passcode in passcodes {
            let live = VaultStore(root: scratch.appendingPathComponent("Live", isDirectory: true), keys: MemoryDeviceKeyStore())
            do {
                // As strictly as for replacing a library: every file and record sound, nothing left out.
                let report = try await live.restoreCopy(from: backup, passcode: passcode, strict: true) { _, _ in }
                expect(!report.incomplete, "the restored backup is complete")
                let picture = try await Picture.of(live)
                await live.lock()
                return picture
            } catch FMError.wrongPasscode { continue }
        }
        return nil
    }

    /// The backup of yesterday is brought up to date and stopped at every step. It must at any moment restore in full, as
    /// it was or as the library is now, and the next update must end as an undisturbed one does.
    static func backupStepChecks(_ base: URL, endings: [StorageSimulator.Ending], seed: UInt64) async {
        let fm = FileManager.default, started = Date()
        var random = Random(state: seed), runs = 0
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let patient = try await makePatient(base.appendingPathComponent("patient", isDirectory: true)), scratch = base.appendingPathComponent("scratch", isDirectory: true)
            let drive = patient.base.appendingPathComponent("Drive", isDirectory: true)
            try fm.createDirectory(at: drive, withIntermediateDirectories: true)
            let first = try await patient.open(), before = try await Picture.of(first)
            func save(_ title: String, _ store: VaultStore) async throws {
                var entry = ReadingEntry(id: UUID(uuidString: "33333333-0000-4000-8000-000000000001")!, address: "https://example.com/", title: title); entry.kind = .article
                let packet = try ReadingPacket(entry: entry, body: Data(("<p>" + title + "</p>").utf8), text: title,
                                               pictures: [("image/png", Data(title.utf8))], thumbnail: nil)
                try await store.publishReading(packet, session: store.metadataSession())
            }
            try await save("Old page", first)
            _ = try await first.backup(into: drive)
            // A day later: new files, an edited one, some gone, a page saved again, another passcode.
            _ = try await first.importData(Data((0..<(1_048_576 + 33)).map { UInt8(truncatingIfNeeded: $0 &* 13) }), name: "new.bin", parent: nil)
            try await first.saveText(patient.id("a.txt"), text: "edited since")
            try await first.deletePermanently([patient.id("gone.bin"), patient.id("b.jpg")])
            try await first.savePlaylists([FileAlbum(name: "Album", entries: [PlaylistReference(item: patient.id("a.txt"))])])
            try await save("New page", first)
            try await first.setSecondPasscode("8024")
            try await first.changePasscode(current: "2468", new: "1357")
            let after = try await Picture.of(first)
            await first.lock()
            // One file of the backup went bad on the drive: same length, same date.
            guard let folder = try fm.contentsOfDirectory(atPath: drive.path).first(where: { $0.hasPrefix(VaultStore.backupTitle) }) else { throw FMError.invalidData }
            func index(_ patient: Patient) throws -> URL {
                let drive = patient.base.appendingPathComponent("Drive", isDirectory: true)
                let names = try fm.contentsOfDirectory(atPath: drive.path).filter { $0.hasPrefix(VaultStore.backupTitle) }
                expect(names.count == 1, "one backup, not \(names.count)")
                return drive.appendingPathComponent(names.first ?? folder, isDirectory: true).appendingPathComponent("Index", isDirectory: true)
            }
            func update(_ store: VaultStore, _ patient: Patient) async throws -> BackupReport {
                guard let found = try await store.backupToUpdate(in: patient.base.appendingPathComponent("Drive", isDirectory: true)) else { throw FMError.invalidPath }
                return try await store.updateBackup(found)
            }
            func files(_ index: URL) throws -> [String: Data] {
                var result: [String: Data] = [:]
                guard let walk = fm.enumerator(atPath: index.path) else { return [:] }
                for case let path as String in walk where walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular { result[PublicPath.enumerated(path)] = try Data(contentsOf: index.appendingPathComponent(path)) }
                return result
            }
            func pageTitle(_ index: URL) throws -> String {
                let master = patient.master, folders = VaultStore.readingFolders(in: index) { master }
                let id = UUID(uuidString: "33333333-0000-4000-8000-000000000001")!
                let title = String(decoding: try folders.file(id, ReadingPacket.textFile), as: UTF8.self)
                let entry = try JSONDecoder().decode(ReadingEntry.self, from: folders.file(id, ReadingPacket.entryFile))
                guard entry.title == title, try folders.file(id, ReadingPacket.bodyFile) == Data(("<p>" + title + "</p>").utf8),
                      try folders.file(id, ReadingPacket.pictureFile(0)) == Data(title.utf8) else { throw FMError.conflict }
                return title
            }

            let calm = try patient.copy(to: base.appendingPathComponent("calm", isDirectory: true)), store = try await calm.open()
            let counted = try await store.backupToUpdate(in: calm.base.appendingPathComponent("Drive", isDirectory: true))
            expect(counted?.added == 2 && counted?.removed == 2, "two to add and two to remove, not \(counted?.added ?? -1) and \(counted?.removed ?? -1)")
            let watcher = StorageSimulator(at: -1, ending: .watch, saved: base.appendingPathComponent("saved"), seed: 0)
            watcher.install()
            let report = try await update(store, calm)
            StorageSimulator.remove()
            for violation in watcher.violations { expect(false, "update: " + violation) }
            expect(report.updated == 2 && report.damaged.isEmpty, "two files are written, not \(report.updated ?? -1)")
            let whole = try files(index(calm)), names = Set(whole.keys)
            expect(!names.contains { $0.contains(VaultStore.updateFolder) || $0.hasSuffix(VaultLedger.previousName) }, "nothing of the update is left: \(names.sorted())")
            expect(try pageTitle(index(calm)) == "New page", "the page as it was saved last")
            let shown = try await restored(index(calm), in: scratch, passcodes: ["1357"])
            expect(shown == after, "the updated backup restores as the library is")
            let again = try await update(store, calm)
            expect(again.updated == 0, "a second update writes no file, not \(again.updated ?? -1)")
            // Damage on the drive that neither size nor date shows is found and mended from the library.
            let storage = after.records[try calm.id("c.mov")]!.storageID, blob = try index(calm).appendingPathComponent(storage.uuidString.lowercased() + ".dat"), date = try fm.attributesOfItem(atPath: blob.path)[.modificationDate] as? Date
            var bytes = try Data(contentsOf: blob); bytes[bytes.count - 40] ^= 1; try bytes.write(to: blob)
            if let date { try fm.setAttributes([.modificationDate: date], ofItemAtPath: blob.path) }
            let mended = try await update(store, calm)
            expect(mended.updated == 1, "the damaged file is written again")
            expect(try await restored(index(calm), in: scratch, passcodes: ["1357"]) == after, "the mended backup restores")
            await store.lock()
            try fm.removeItem(at: calm.base)

            for ending in endings {
                for step in 0..<watcher.steps {
                    runs += 1
                    let label = "update a backup, \(ending.rawValue) at step \(step) of \(watcher.steps)", folder = base.appendingPathComponent("run", isDirectory: true)
                    do {
                    try? fm.removeItem(at: folder)
                    let ill = try patient.copy(to: folder), store = try await ill.open(), box = TaskBox()
                    let simulator = StorageSimulator(at: step, ending: ending, saved: folder.appendingPathComponent("saved"), seed: random.next()) {
                        if ending == .cancel { box.cancel() } else { Task.detached { await store.lock() } }
                    }
                    simulator.install()
                    let task = Task { _ = try await update(store, ill) }
                    box.set(task)
                    var failure: Error?
                    do { try await task.value } catch { failure = error }
                    if ending == .kill || ending == .power { await store.lock() }
                    if ending == .power { simulator.losePower() }
                    StorageSimulator.remove()
                    await store.lock()
                    let half = await ok(label + ": the backup restores") { try await restored(index(ill), in: scratch, passcodes: ["1357", "2468"]) }
                    if let half { expect(half == before || half == after, label + ": it is neither the old nor the new one") }
                    if failure == nil { expect(half == after, label + ": finished") }
                    _ = await ok(label + ": the page is there") { try pageTitle(index(ill)) }
                    // The next update ends as if nothing had happened.
                    let next = try await ill.open()
                    _ = await ok(label + ": updates again") { try await update(next, ill) }
                    await next.lock()
                    let end = try files(index(ill))
                    expect(Set(end.keys) == names, label + ": \(Set(end.keys).symmetricDifference(names).sorted())")
                    for (name, data) in whole where name.hasSuffix(".dat") && UUID(uuidString: String(name.dropLast(4))) != nil { expect(end[name] == data, label + ": \(name) differs") }
                    expect(try pageTitle(index(ill)) == "New page", label + ": the new page")
                    // Its files are the same as those of the undisturbed one: restoring it now and then is enough.
                    if step % 8 == 0 { expect(try await restored(index(ill), in: scratch, passcodes: ["1357"]) == after, label + ": the finished backup restores") }
                    let own = try await ill.open()
                    expect(try await Picture.of(own) == after, label + ": the library itself is unchanged")
                    await own.lock()
                    } catch { expect(false, label + ": \(error)") }
                }
            }
        } catch { expect(false, "backup step checks: \(error)") }
        StorageSimulator.remove()
        print("BACKUP_STEP_CHECKS runs=\(runs)" + String(format: " %.1f s", Date().timeIntervalSince(started)))
    }

    /// A move that stopped halfway is given up, and the giving up is stopped too, at every step. No file may be missing
    /// from both sides, and given up once more nothing of the move is left.
    static func cancelStepChecks(_ base: URL, seed: UInt64) async {
        let fm = FileManager.default, started = Date()
        var random = Random(state: seed), runs = 0
        func outside(_ patient: Patient) -> [Data] {
            var found: [Data] = []
            guard let walk = fm.enumerator(atPath: patient.documents.path) else { return [] }
            for case let path as String in walk where walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular { found.append((try? Data(contentsOf: patient.documents.appendingPathComponent(path))) ?? Data()) }
            return found
        }
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let patient = try await makePatient(base.appendingPathComponent("patient", isDirectory: true)), first = try await patient.open()
            let wanted = Array(try await Picture.of(first).data.values) + outside(patient)
            await first.lock()
            for (inward, point) in [(true, "chunk"), (true, "commit"), (true, "committed"), (true, "removeSource"), (false, "chunk"), (false, "publishing"), (false, "rename"), (false, "removeVault"), (false, "done")] {
                let torn = try patient.copy(to: base.appendingPathComponent("torn", isDirectory: true)), store = try await torn.open()
                let id = inward ? try await store.planIntoVault(["one.txt", "Album"], publicRoot: torn.documents, parent: torn.id("folder"), copy: false, destination: "Folder")
                    : try await store.planIntoPublic([torn.id("folder"), torn.id("a.txt")], folder: "Album", copy: false, destination: "Album")
                struct Stop: Error {}
                do { _ = try await store.runCrossing(id, publicRoot: torn.documents, progress: { _ in }) { if $0 == point { throw Stop() } } } catch is Stop {}
                await store.lock()
                func giveUp(_ store: VaultStore, _ patient: Patient) async throws {
                    for crossing in await store.crossings() { try await store.cancelCrossing(crossing.id, publicRoot: patient.documents) }
                }
                let calm = try torn.copy(to: base.appendingPathComponent("calm", isDirectory: true)), quiet = try await calm.open()
                let watcher = StorageSimulator(at: -1, ending: .watch, saved: base.appendingPathComponent("saved"), seed: 0)
                watcher.install()
                try await giveUp(quiet, calm)
                StorageSimulator.remove()
                await quiet.lock()
                try fm.removeItem(at: calm.base)
                for ending in [StorageSimulator.Ending.kill, .power, .fullDisk] {
                    for step in 0..<watcher.steps {
                        runs += 1
                        let label = "give up a move \(inward ? "in" : "out") stopped at \(point), \(ending.rawValue) at step \(step) of \(watcher.steps)"
                        do {
                            let ill = try torn.copy(to: base.appendingPathComponent("run", isDirectory: true)), store = try await ill.open()
                            defer { try? fm.removeItem(at: ill.base) }
                            let simulator = StorageSimulator(at: step, ending: ending, saved: ill.base.appendingPathComponent("saved"), seed: random.next())
                            simulator.install()
                            try? await giveUp(store, ill)
                            await store.lock()
                            if ending == .power { simulator.losePower() }
                            StorageSimulator.remove()
                            let next = try await ill.open()
                            for round in ["then", "given up again"] {
                                let left = Array(try await Picture.of(next).data.values) + outside(ill)
                                for data in wanted where !left.contains(data) { expect(false, label + ", \(round): a file of \(data.count) bytes is gone") }
                                if round == "then" { _ = await ok(label + ": is given up") { try await giveUp(next, ill) } }
                            }
                            let lost = try await next.unreferencedData(), open = await next.crossings()
                            expect(lost.files == 0 && open.isEmpty, label + ": \(lost.files) files without a record, \(open.count) moves left")
                            await next.lock()
                        } catch { expect(false, label + ": \(error)") }
                    }
                }
                try fm.removeItem(at: torn.base)
            }
        } catch { expect(false, "give up checks: \(error)") }
        StorageSimulator.remove()
        print("CANCEL_STEP_CHECKS runs=\(runs)" + String(format: " %.1f s", Date().timeIntervalSince(started)))
    }

    /// Opening after an interruption repairs, and that repair can be interrupted as well: at every step, then opened again.
    static func reopeningChecks(_ base: URL, seed: UInt64) async {
        let fm = FileManager.default, started = Date()
        var random = Random(state: seed), runs = 0
        func shape(_ picture: Picture) -> [String] { picture.records.values.map { item in "\(item.name) \(item.trashed != nil) " + Checksum.sha256(picture.data[item.storageID] ?? Data()).prefix(6).base64EncodedString() }.sorted() }
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let patient = try await makePatient(base.appendingPathComponent("patient", isDirectory: true))
            for name in ["edit note", "delete for good", "copy", "empty trash"] {
                guard let operation = operations.first(where: { $0.name == name }) else { expect(false, "no operation " + name); continue }
                // As many first interruptions as there are steps, a few of each tried here.
                for _ in 0..<6 {
                    let torn = try patient.copy(to: base.appendingPathComponent("torn", isDirectory: true)), store = try await torn.open()
                    let first = StorageSimulator(at: random.int(3...14), ending: .kill, saved: base.appendingPathComponent("saved"), seed: random.next())
                    first.install()
                    try? await operation.run(store, torn)
                    await store.lock()
                    StorageSimulator.remove()
                    let damage = random.chance(40)
                    if damage { // Beside it, the last record of the journal went bad.
                        let journal = torn.root.appendingPathComponent(VaultLedger.journalName)
                        var bytes = try Data(contentsOf: journal); if bytes.count > 60 { bytes[bytes.count - 9] ^= 1; try bytes.write(to: journal) }
                    }
                    let calm = try torn.copy(to: base.appendingPathComponent("calm", isDirectory: true))
                    let watcher = StorageSimulator(at: -1, ending: .watch, saved: base.appendingPathComponent("saved"), seed: 0)
                    watcher.install()
                    let opened = try await calm.open()
                    StorageSimulator.remove()
                    let found = try await Picture.of(opened), wanted = shape(found)
                    // What has no record gets one as soon as there is room for it.
                    let recorded = found.records.values.filter { !$0.folder && !$0.name.hasPrefix("Recovered") }.count
                    await opened.lock()
                    try fm.removeItem(at: calm.base)
                    for ending in [StorageSimulator.Ending.kill, .power, .fullDisk] {
                        for step in 0..<watcher.steps {
                            runs += 1
                            let label = "opening after \(name)\(damage ? " with damage" : ""), \(ending.rawValue) at step \(step) of \(watcher.steps)"
                            let ill = try torn.copy(to: base.appendingPathComponent("run", isDirectory: true))
                            defer { try? fm.removeItem(at: ill.base) }
                            let simulator = StorageSimulator(at: step, ending: ending, saved: ill.base.appendingPathComponent("saved"), seed: random.next())
                            simulator.install()
                            if let half = try? await ill.open() {
                                if ending == .fullDisk, let shown = await ok(label + ": reads on a full disk", { try await Picture.of(half) }) {
                                    expect(shown.data.count >= recorded, label + ": \(shown.data.count) files are shown on a full disk, of \(wanted)")
                                }
                                await half.lock()
                            }
                            if ending == .power { simulator.losePower() }
                            StorageSimulator.remove()
                            guard let last = await ok(label + ": opens", { try await ill.open() }) else { continue }
                            let seen = shape(try await Picture.of(last))
                            expect(seen == wanted, label + ": \(Set(seen).symmetricDifference(wanted).sorted())")
                            let lost = try await last.unreferencedData()
                            expect(lost.files == 0, label + ": \(lost.files) files without a record")
                            await last.lock()
                        }
                    }
                    try fm.removeItem(at: torn.base)
                }
            }
        } catch { expect(false, "reopening checks: \(error)") }
        StorageSimulator.remove()
        print("REOPENING_CHECKS runs=\(runs)" + String(format: " %.1f s", Date().timeIntervalSince(started)))
    }
}
