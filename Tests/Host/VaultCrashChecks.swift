// The end of the process, a power cut, a full disk, a cancellation and a lock at every single step a
// change makes on the storage (`StorageFaults`). Whatever the moment, the library opens again, holds
// the state before the change or after it, and every file in it reads.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct ProcessEnd: Error {}

/// Watches the storage steps of one change and interrupts it at the chosen one.
///
/// After a power cut only what was flushed is certain: the last renames and removals whose folder was
/// not synchronized yet may be undone, newest first, and bytes not synchronized may be missing or zero.
final class StorageSimulator: @unchecked Sendable {
    enum Ending: String, CaseIterable { case watch, kill, power, fullDisk, cancel, lock }
    private enum Change { case renamed(from: URL, to: URL, replaced: URL?), exchanged(URL, URL), removed(URL, saved: URL?) }

    private let mutex = NSRecursiveLock()
    private let at: Int, ending: Ending, saved: URL
    private let interrupt: @Sendable () -> Void
    private(set) var steps = 0
    /// Files written or appended to, and flushes; the other steps are renames and removals.
    private(set) var writes = 0, flushes = 0
    private(set) var ended = false
    private(set) var violations: [String] = []
    private var current: StorageStep?, currentSaved: URL?
    private var unsynced: [(folder: String, change: Change)] = []
    private var dirty: [String: UInt64] = [:]
    /// Files written since they were last flushed (for a full disk).
    private var waiting = Set<String>()
    var random: Random

    init(at: Int, ending: Ending, saved: URL, seed: UInt64, interrupt: @escaping @Sendable () -> Void = {}) {
        self.at = at; self.ending = ending; self.saved = saved; self.interrupt = interrupt; random = Random(state: seed)
        try? FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
    }
    func install() { StorageFaults.hook = { [self] in try pass($0) } }
    static func remove() { StorageFaults.hook = nil }

    private static func size(_ url: URL) -> UInt64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value
    }
    private static let staging = FileManager.default.temporaryDirectory.appendingPathComponent("FileManagerTransactions").path
    private func temporary(_ url: URL) -> Bool { url.path.hasPrefix(Self.staging) }
    private func keepCopy(_ url: URL) -> URL? {
        guard ending == .power, !temporary(url), FileManager.default.fileExists(atPath: url.path) else { return nil }
        let copy = saved.appendingPathComponent(UUID().uuidString)
        return (try? FileManager.default.copyItem(at: url, to: copy)) != nil ? copy : nil
    }

    /// The step before this one has been carried out.
    private func complete() {
        guard let step = current else { return }
        current = nil
        let fm = FileManager.default
        switch step {
        case .write(let url): if Self.size(url) != nil { dirty[url.path] = 0 }
        case .append, .truncate: break
        case .synchronize(let url): dirty[url.path] = nil
        case .synchronizeDirectory(let url): unsynced.removeAll { $0.folder == url.path }
        case .rename(let from, let to):
            guard fm.fileExists(atPath: to.path), !fm.fileExists(atPath: from.path) else { return }
            if let bytes = dirty.removeValue(forKey: from.path) {
                dirty[to.path] = bytes
                if !temporary(to) { violations.append("\(to.lastPathComponent) got its name before its bytes were flushed") }
            }
            unsynced.append((to.deletingLastPathComponent().path, .renamed(from: from, to: to, replaced: currentSaved)))
        case .exchange(let one, let two): unsynced.append((two.deletingLastPathComponent().path, .exchanged(one, two)))
        case .remove(let url): if !fm.fileExists(atPath: url.path) { dirty[url.path] = nil; unsynced.append((url.deletingLastPathComponent().path, .removed(url, saved: currentSaved))) }
        }
    }
    private func pass(_ step: StorageStep) throws {
        mutex.lock(); defer { mutex.unlock() }
        if ended { throw ProcessEnd() }
        complete()
        let here = steps
        steps += 1
        switch step { case .write, .append: writes += 1; case .synchronize, .synchronizeDirectory: flushes += 1; default: break }
        switch ending {
        case .kill, .power: if here == at { ended = true; throw ProcessEnd() }
        case .fullDisk:
            // Bytes that were never accepted need no space; what is cut away needs none either.
            switch step {
            case .write(let url), .append(let url): if here >= at { throw CocoaError(.fileWriteOutOfSpace) }; waiting.insert(url.path)
            case .synchronize(let url): if here >= at, waiting.contains(url.path) { throw CocoaError(.fileWriteOutOfSpace) }; waiting.remove(url.path)
            case .truncate(let url): waiting.remove(url.path)
            default: break
            }
        case .cancel, .lock: if here == at { interrupt() }
        case .watch: break
        }
        current = step; currentSaved = nil
        switch step {
        case .append(let url), .truncate(let url): if dirty[url.path] == nil { dirty[url.path] = Self.size(url) ?? 0 }
        case .rename(_, let to): currentSaved = keepCopy(to)
        case .remove(let url): currentSaved = keepCopy(url)
        default: break
        }
    }
    /// What a power cut leaves: some of the newest unflushed changes never happened.
    func losePower() {
        mutex.lock(); defer { mutex.unlock() }
        let fm = FileManager.default
        for path in dirty.keys {
            let url = URL(fileURLWithPath: path)
            guard !temporary(url), let size = Self.size(url), let handle = try? FileHandle(forUpdating: url) else { continue }
            let synced = min(size, dirty[path] ?? 0), kept = synced + UInt64(random.int(0...Int(size - synced)))
            try? handle.truncate(atOffset: kept)
            if random.chance(40) { try? handle.truncate(atOffset: size) } // Allocated, never written: zeros.
            try? handle.close()
        }
        let cut = random.int(0...unsynced.count)
        for entry in unsynced[cut...].reversed() {
            switch entry.change {
            case .renamed(let from, let to, let replaced):
                if temporary(from) || !fm.fileExists(atPath: from.deletingLastPathComponent().path) { try? fm.removeItem(at: to) } else { try? fm.moveItem(at: to, to: from) }
                if let replaced { try? fm.copyItem(at: replaced, to: to) }
            case .exchanged(let one, let two): _ = try? FileSystemSupport.exchange(one, two)
            case .removed(let url, let saved): if let saved, fm.fileExists(atPath: url.deletingLastPathComponent().path) { try? fm.copyItem(at: saved, to: url) }
            }
        }
        unsynced = []; dirty = [:]
    }
}

extension VaultChecks {
    /// The records of a library and the contents of its files, by the ID of their data.
    struct Picture: Equatable {
        var records: [UUID: LibraryItem] = [:]
        var data: [UUID: Data] = [:]
        static func of(_ store: VaultStore) async throws -> Picture {
            var picture = Picture()
            for item in try await store.records() {
                picture.records[item.id] = item
                guard !item.folder else { continue }
                let reader = try await store.reader(for: item.id)
                picture.data[item.storageID] = try reader.all()
                await store.release(reader)
            }
            return picture
        }
    }
    /// A library to break: its folder, its keys, and what its operations need.
    struct Patient {
        let base: URL
        var root: URL { base.appendingPathComponent("Library", isDirectory: true) }
        var documents: URL { base.appendingPathComponent("Documents", isDirectory: true) }
        var support: URL { base.appendingPathComponent("Support", isDirectory: true) }
        let master: SymmetricKey, second: SymmetricKey
        var ids: [String: UUID]
        func open() async throws -> VaultStore {
            let store = VaultStore(root: root, keys: MemoryDeviceKeyStore(), transferRoot: support)
            let copies = try VaultCatalog.copies(root)
            try await store.openMain(master: master, catalog: copies[0], copies: copies)
            return store
        }
        func id(_ name: String) throws -> UUID { guard let id = ids[name] else { throw FMError.invalidPath }; return id }
        func copy(to base: URL) throws -> Patient {
            try FileManager.default.copyItem(at: self.base, to: base)
            return Patient(base: base, master: master, second: second, ids: ids)
        }
    }
    struct Operation {
        let name: String
        /// One record in the journal: the state is the one before or the one after, nothing between.
        var atomic = true
        /// Names that exist only while it runs, when it takes several changes.
        var interim = Set<String>()
        /// The library is closed when it ends.
        var closes = false
        let run: @Sendable (VaultStore, Patient) async throws -> Void
    }

    static func makePatient(_ base: URL) async throws -> Patient {
        let fm = FileManager.default
        let root = base.appendingPathComponent("Library", isDirectory: true), documents = base.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: documents.appendingPathComponent("Album/Inner"), withIntermediateDirectories: true)
        let store = VaultStore(root: root, keys: MemoryDeviceKeyStore(), transferRoot: base.appendingPathComponent("Support", isDirectory: true))
        try await store.setup(passcode: "2468")
        var ids: [String: UUID] = [:]
        let folder = try await store.createFolder(name: "Folder", parent: nil); ids["folder"] = folder.id
        for (name, size, parent) in [("a.txt", 40, nil), ("b.jpg", 5_000, folder.id), ("c.mov", 1_048_576 + 77, folder.id), ("old.txt", 30, nil), ("gone.bin", 900, nil)] as [(String, Int, UUID?)] {
            ids[name] = try await store.importData(Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ name.utf8.count) }), name: name, parent: parent).id
        }
        VaultLedger.compactionFloor = 1
        await store.lock()
        VaultLedger.compactionFloor = 4 * 1_048_576
        try await store.unlock(passcode: "2468")
        try await store.moveToTrash([ids["old.txt"]!, ids["gone.bin"]!])
        try await store.saveResumeBook(ResumeBook())
        await store.lock()
        guard let catalog = try VaultCatalog.copies(root).first, let master = catalog.open("2468"), let spare = try catalog.openSpare(using: master) else { throw FMError.invalidData }
        for (path, size) in [("one.txt", 60), ("Album/two.bin", 1_048_576 + 9), ("Album/Inner/three.txt", 7)] {
            try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ path.utf8.count) }).write(to: documents.appendingPathComponent(path))
        }
        return Patient(base: base, master: master, second: spare.master, ids: ids)
    }

    static let operations: [Operation] = [
        Operation(name: "create folder") { store, _ in _ = try await store.createFolder(name: "New", parent: nil) },
        Operation(name: "import data") { store, p in _ = try await store.importData(Data("fresh".utf8), name: "fresh.txt", parent: p.id("folder")) },
        Operation(name: "import files", atomic: false) { store, p in
            let result = try await store.importFiles(["one.txt", "Album/two.bin", "Album/Inner/three.txt"].map { p.documents.appendingPathComponent($0) }, parent: nil)
            if let failure = result.failures.first { throw FMError.unsupported(failure.message) }
        },
        Operation(name: "edit note") { store, p in try await store.saveText(p.id("a.txt"), text: "a new text") },
        Operation(name: "rename") { store, p in try await store.rename([p.id("a.txt"): "b", p.id("b.jpg"): "c.jpg"]) },
        Operation(name: "trash") { store, p in try await store.moveToTrash([p.id("folder"), p.id("a.txt")]) },
        Operation(name: "restore from trash") { store, p in try await store.restoreFromTrash([p.id("old.txt")]) },
        Operation(name: "delete for good") { store, p in try await store.deletePermanently([p.id("folder"), p.id("gone.bin")]) },
        Operation(name: "copy") { store, p in _ = try await store.transfer([p.id("folder"), p.id("a.txt")], to: nil, copy: true) },
        Operation(name: "replace", atomic: false, interim: ["a (2).txt"]) { store, p in
            let made = try await store.importData(Data("replacement".utf8), name: "a (2).txt", parent: nil), session = try await store.metadataSession()
            try await store.commitImportReplacement(candidate: made.id, replacing: p.id("a.txt"), named: "a.txt", parent: nil, session: session)
        },
        Operation(name: "documents", atomic: false) { store, p in
            try await store.savePlaylists([FileAlbum(name: "Album", entries: [PlaylistReference(item: p.id("a.txt"))])])
            try await store.saveFolderOrders(["": [p.id("a.txt").uuidString]])
        },
        Operation(name: "change passcode") { store, _ in try await store.changePasscode(current: "2468", new: "1357") },
        Operation(name: "second passcode") { store, _ in try await store.setSecondPasscode("8024") },
        Operation(name: "erase second library") { store, _ in try await store.removeSecondPasscode(erasingContents: true) },
        Operation(name: "move with names") { store, p in
            let session = try await store.metadataSession(), records = try await store.records()
            let moves = try ["b.jpg", "c.mov"].map { name -> VaultNamedMove in
                guard let item = records.first(where: { $0.id == p.ids[name] }) else { throw FMError.invalidPath }
                return VaultNamedMove(id: item.id, expected: .init(item), parent: nil, name: name == "b.jpg" ? "a.txt" : "c.mov")
            }
            _ = try await store.moveWithNames(moves, session: session)
        },
        Operation(name: "empty trash") { store, _ in try await store.emptyTrash() },
        Operation(name: "duplicate a folder") { store, p in _ = try await store.duplicate([p.id("folder")]) },
        Operation(name: "describe") { store, p in
            let session = try await store.metadataSession()
            try await store.setAnnotation(p.id("a.txt"), value: ItemAnnotation(note: "a note"), session: session)
        },
        Operation(name: "save a page", atomic: false) { store, _ in
            let session = try await store.metadataSession()
            var entry = ReadingEntry(address: "https://example.com/", title: "Page")
            entry.kind = .article
            let packet = try ReadingPacket(entry: entry, body: Data("<p>x</p>".utf8), text: "x", pictures: [], thumbnail: nil)
            try await store.publishReading(packet, session: session)
        },
        Operation(name: "lock and compact", closes: true) { store, p in
            // Long names, so that the journal outgrows half the snapshot and locking compacts.
            try await store.rename([p.id("a.txt"): String(repeating: "x", count: 250), p.id("b.jpg"): String(repeating: "y", count: 250), p.id("c.mov"): String(repeating: "z", count: 250)])
            VaultLedger.compactionFloor = 1
            await store.lock()
            VaultLedger.compactionFloor = 4 * 1_048_576
        },
        Operation(name: "private download") { store, p in
            let id = try p.id("download"), data = Data((0..<(1_048_576 + 500)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            let writer = try CryptoBlobWriter(url: await store.incomingLocation(id, suffix: "dat"), keys: await store.blobKeys(id), size: UInt64(data.count), create: true)
            try writer.write(chunk: 1, data.suffix(500)); try writer.write(chunk: 0, data.prefix(1_048_576))
            try writer.synchronize(); writer.revoke()
            try await store.saveTransferState(id, Data("state".utf8))
            _ = try await store.adoptBlob(id, name: "film.mp4", parent: nil)
            try await store.discardTransfer(id)
        },
    ]

    /// Every step of every operation, each with a fresh copy of the library.
    static func stepChecks(_ base: URL, endings: [StorageSimulator.Ending], seed: UInt64) async {
        let fm = FileManager.default
        var random = Random(state: seed), runs = 0
        let started = Date()
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            var patient = try await makePatient(base.appendingPathComponent("patient", isDirectory: true))
            patient.ids["download"] = UUID()
            let opened = try await patient.open(), before = try await Picture.of(opened)
            await opened.lock()
            for operation in operations {
                // Once without interruption, to know the steps and the result.
                let calm = try patient.copy(to: base.appendingPathComponent("calm", isDirectory: true))
                let watcher = StorageSimulator(at: -1, ending: .watch, saved: base.appendingPathComponent("saved"), seed: 0)
                let store = try await calm.open()
                watcher.install()
                do { try await operation.run(store, calm) } catch { expect(false, "\(operation.name): \(error)") }
                StorageSimulator.remove()
                for violation in watcher.violations { expect(false, operation.name + ": " + violation) }
                if endings.first == .kill { print("COST \(operation.name): \(watcher.writes) writes, \(watcher.flushes) flushes, \(watcher.steps) steps") }
                if operation.closes { await store.lock() }
                let again = operation.closes ? try await calm.open() : store
                let after = try await Picture.of(again)
                await again.lock()
                try fm.removeItem(at: calm.base)
                for ending in endings {
                    for step in 0..<watcher.steps {
                        runs += 1
                        await interrupted(operation, at: step, of: watcher.steps, ending: ending, patient: patient, before: before, after: after,
                                          folder: base.appendingPathComponent("run", isDirectory: true), seed: random.next())
                    }
                }
            }
        } catch { expect(false, "step checks: \(error)") }
        StorageSimulator.remove()
        print("STEP_CHECKS \(endings.map(\.rawValue).joined(separator: "+")) runs=\(runs)" + String(format: " %.1f s", Date().timeIntervalSince(started)))
    }

    /// Moves between the public area and the library, stopped at every step, then finished as the person
    /// would: open again, resume. No file is ever missing from both sides, and in the end each is where
    /// it was sent, once.
    static func crossingStepChecks(_ base: URL, endings: [StorageSimulator.Ending], seed: UInt64) async {
        let fm = FileManager.default, started = Date()
        var random = Random(state: seed), runs = 0, emptyFolders = 0
        func files(_ patient: Patient) -> [String: Data] {
            var found: [String: Data] = [:]
            guard let walk = fm.enumerator(atPath: patient.documents.path) else { return [:] }
            for case let path as String in walk where walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                found[PublicPath.enumerated(path)] = try? Data(contentsOf: patient.documents.appendingPathComponent(path))
            }
            return found
        }
        func row(_ item: LibraryItem, in picture: Picture) -> String {
            "\(item.folder ? "folder" : "file") \(item.name) \(item.trashed != nil) " + Checksum.sha256(picture.data[item.storageID] ?? Data()).prefix(6).base64EncodedString()
        }
        func shape(_ picture: Picture) -> [String] { picture.records.values.map { row($0, in: picture) }.sorted() }
        let moves: [Operation] = [
            Operation(name: "move in", atomic: false) { store, p in
                let id = try await store.planIntoVault(["one.txt", "Album"], publicRoot: p.documents, parent: p.id("folder"), copy: false, destination: "Folder")
                _ = try await store.runCrossing(id, publicRoot: p.documents)
            },
            Operation(name: "move out", atomic: false) { store, p in
                let id = try await store.planIntoPublic([p.id("folder"), p.id("a.txt")], folder: "Album", copy: false, destination: "Album")
                _ = try await store.runCrossing(id, publicRoot: p.documents)
            },
        ]
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let patient = try await makePatient(base.appendingPathComponent("patient", isDirectory: true))
            let opened = try await patient.open(), before = try await Picture.of(opened), outside = files(patient)
            await opened.lock()
            for move in moves {
                let calm = try patient.copy(to: base.appendingPathComponent("calm", isDirectory: true)), store = try await calm.open()
                let watcher = StorageSimulator(at: -1, ending: .watch, saved: base.appendingPathComponent("saved"), seed: 0)
                watcher.install()
                do { try await move.run(store, calm) } catch { expect(false, "\(move.name): \(error)") }
                StorageSimulator.remove()
                for violation in watcher.violations { expect(false, move.name + ": " + violation) }
                let after = try await Picture.of(store), moved = files(calm)
                await store.lock()
                try fm.removeItem(at: calm.base)
                for ending in endings {
                    for step in 0..<watcher.steps {
                        runs += 1
                        let label = "\(move.name), \(ending.rawValue) at step \(step) of \(watcher.steps)", folder = base.appendingPathComponent("run", isDirectory: true)
                        try? fm.removeItem(at: folder)
                        let ill = try patient.copy(to: folder), store = try await ill.open(), box = TaskBox()
                        let simulator = StorageSimulator(at: step, ending: ending, saved: folder.appendingPathComponent("saved"), seed: random.next()) {
                            if ending == .cancel { box.cancel() } else { Task.detached { await store.lock() } }
                        }
                        simulator.install()
                        let task = Task { try await move.run(store, ill) }
                        box.set(task)
                        var failure: Error?
                        do { try await task.value } catch { failure = error }
                        if ending == .kill || ending == .power { await store.lock() }
                        if ending == .power { simulator.losePower() }
                        StorageSimulator.remove()
                        await store.lock()
                        let next = try await ill.open(), repair = await next.takeRepairNotice(), half = try await Picture.of(next), left = files(ill)
                        let parts = (fm.enumerator(at: ill.support, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "part" }.compactMap { try? Data(contentsOf: $0) }
                        for data in Array(before.data.values) + Array(outside.values) where !half.data.values.contains(data) && !left.values.contains(data) {
                            expect(false, label + ": a file of \(data.count) bytes is gone" + (parts.contains(data) ? " (its decrypted part exists)" : ""))
                        }
                        // The transfer is offered again, unless it had not begun or had ended.
                        for transfer in await next.crossings() { _ = await ok(label + ": resumes") { try await next.runCrossing(transfer.id, publicRoot: ill.documents) } }
                        let end = try await Picture.of(next), there = files(ill)
                        if shape(end) != shape(before) || failure == nil {
                            // An empty folder stays when the end came between making its public one and noting which it is.
                            let expected = shape(after), actual = shape(end)
                            var kept = actual
                            // Consume each expected occurrence once. Missing rows are never excused as leftovers.
                            let hasExpected = expected.allSatisfy { row in
                                guard let index = kept.firstIndex(of: row) else { return false }
                                kept.remove(at: index)
                                return true
                            }
                            let folders = Set(before.records.values.filter { $0.folder && $0.trashed == nil }.map { row($0, in: before) })
                            let excused = hasExpected && failure != nil && ending != .fullDisk && kept.allSatisfy(folders.contains)
                            if excused, !kept.isEmpty { emptyFolders += 1 }
                            // A cut in the middle of the last record: what it had set aside comes back into "Recovered Files", and the library says so.
                            let own = Set(before.data.values), recovered = Set(end.records.values.filter { $0.folder && $0.name == "Recovered Files" }.map(\.id))
                            let extras = end.records.values.filter { recovered.contains($0.id) || $0.parent.map(recovered.contains) == true }
                            let rescued = hasExpected && ending == .power && repair != nil && !recovered.isEmpty
                                && kept == extras.map { row($0, in: end) }.sorted()
                                && extras.allSatisfy { $0.folder || end.data[$0.storageID].map(own.contains) == true }
                            if rescued { print("TRANSFER_RESCUED \(label): \(String(describing: repair))") }
                            expect(actual == expected || excused || rescued, label + ": the library ends as it should; expected \(expected), found \(actual)")
                            // After a power cut a removed original may be back, as another file than the planned one: it stays.
                            let extra = there.filter { moved[$0.key] != $0.value }
                            expect(moved.allSatisfy { there[$0.key] == $0.value } && (extra.isEmpty || ending == .power && extra.allSatisfy { outside[$0.key] == $0.value }),
                                   label + ": the documents end as they should: \(Set(there.keys).symmetricDifference(moved.keys))")
                        } else { expect(there == outside, label + ": nothing began: \(Set(there.keys).symmetricDifference(outside.keys))") }
                        let lost = try await next.unreferencedData()
                        expect(lost.files == 0, label + ": \(lost.files) files without a record")
                        await next.lock()
                    }
                }
            }
        } catch { expect(false, "transfer step checks: \(error)") }
        StorageSimulator.remove()
        print("TRANSFER_STEP_CHECKS \(endings.map(\.rawValue).joined(separator: "+")) runs=\(runs) keptEmptyFolders=\(emptyFolders)" + String(format: " %.1f s", Date().timeIntervalSince(started)))
    }

    private static func interrupted(_ operation: Operation, at step: Int, of steps: Int, ending: StorageSimulator.Ending, patient: Patient,
                                    before: Picture, after: Picture, folder: URL, seed: UInt64) async {
        let fm = FileManager.default, label = "\(operation.name), \(ending.rawValue) at step \(step) of \(steps)"
        defer { StorageSimulator.remove(); try? fm.removeItem(at: folder) }
        do {
            try? fm.removeItem(at: folder)
            let ill = try patient.copy(to: folder), store = try await ill.open()
            let box = TaskBox()
            let simulator = StorageSimulator(at: step, ending: ending, saved: folder.appendingPathComponent("saved"), seed: seed) {
                if ending == .cancel { box.cancel() } else { Task.detached { await store.lock() } }
            }
            simulator.install()
            let task = Task { try await operation.run(store, ill) }
            box.set(task)
            var failure: Error?
            do { try await task.value } catch { failure = error }
            for violation in simulator.violations { expect(false, label + ": " + violation) }
            let stopped = ending == .kill || ending == .power
            if stopped {
                expect(simulator.ended || failure == nil, label + ": \(String(describing: failure))")
                await store.lock() // Nothing it does reaches the storage any more.
                if ending == .power { simulator.losePower() }
                StorageSimulator.remove()
            } else {
                StorageSimulator.remove()
                if ending == .lock || operation.closes { await store.lock() }
                else {
                    // The library stays usable, and holds one state or the other.
                    let now = try await Picture.of(store)
                    judge(now, before, after, finished: failure == nil, atomic: operation.atomic, interim: operation.interim, rescued: false, label: label + " (still open)")
                    _ = await ok(label + ": changes go on") { try await store.createFolder(name: "And then", parent: nil) }
                    try? await store.deletePermanently([store.records().first { $0.name == "And then" }?.id ?? UUID()])
                    await store.lock()
                }
            }
            // The next start.
            let reopened = try await ill.open()
            let now = try await Picture.of(reopened), repair = await reopened.takeRepairNotice()
            if !stopped { expect(repair == nil, label + ": nothing to repair, got \(String(describing: repair))") }
            judge(now, before, after, finished: failure == nil, atomic: operation.atomic, interim: operation.interim, rescued: true, label: label)
            let lost = try await reopened.unreferencedData()
            expect(lost.files == 0, label + ": \(lost.files) files without a record")
            await reopened.lock()
            let libraries = try fm.contentsOfDirectory(atPath: ill.root.path).filter { UUID(uuidString: $0) != nil }
            expect(libraries.count == 1 || ending == .fullDisk, label + ": \(libraries.count) second libraries")
            let left = try fm.contentsOfDirectory(atPath: ill.root.path).filter { $0.hasSuffix(".deleted") || $0 == VaultLedger.recoveryMarker || $0 == VaultLedger.repairMarker }
            expect(left.isEmpty, label + ": \(left) left behind")
            let settled = try await ill.open(), last = try await Picture.of(settled), more = await settled.takeRepairNotice()
            expect(last == now && more == nil, label + ": a second start finds the same library")
            await settled.lock()
            // Both libraries still open with one of their passcodes.
            if operation.name.contains("passcode") {
                let copies = try VaultCatalog.copies(ill.root)
                expect(["2468", "1357"].contains { digits in copies.contains { $0.open(digits) != nil } }, label + ": a passcode opens the library")
            }
            if let spare = copiesOfSpare(ill) {
                let second = VaultStore(root: spare.directory(in: ill.root), keys: MemoryDeviceKeyStore())
                _ = await ok(label + ": the second library opens") { try await second.openMain(master: spare.master, catalog: VaultCatalog.read(spare.directory(in: ill.root))) }
                await second.lock()
            } else { expect(false, label + ": the second library is known") }
        } catch { expect(false, label + ": \(error)") }
    }
    private static func copiesOfSpare(_ patient: Patient) -> SpareLibrary? {
        (try? VaultCatalog.copies(patient.root))?.lazy.compactMap { try? $0.openSpare(using: patient.master) }.first
    }
    /// `now` is the state before the change or after it. Files whose record was lost may have come back
    /// in "Recovered Files", but only files of this very change.
    private static func judge(_ now: Picture, _ before: Picture, _ after: Picture, finished: Bool, atomic: Bool, interim: Set<String>, rescued: Bool, label: String) {
        var records = now.records
        if rescued {
            let folders = Set(records.values.filter { $0.name == "Recovered Files" && $0.folder && before.records[$0.id] == nil }.map(\.id))
            for item in records.values where item.parent.map(folders.contains) == true {
                let data = now.data[item.storageID] ?? Data()
                func copies(_ picture: Picture) -> Int { picture.records.values.filter { picture.data[$0.storageID] == data }.count }
                expect(copies(now) <= max(copies(before), copies(after)), label + ": \(item.name) was recovered but not lost")
                records[item.id] = nil
            }
            for id in folders { records[id] = nil }
        }
        /// New items get new identities and dates in every run: compare what a person sees.
        func shape(_ records: [UUID: LibraryItem], _ data: [UUID: Data]) -> [String] {
            func path(_ item: LibraryItem) -> String { (item.parent.flatMap { records[$0] }.map(path) ?? "") + "/" + item.name }
            return records.values.map { path($0) + ($0.trashed == nil ? "" : " (deleted)") + " " + Checksum.sha256(data[$0.storageID] ?? Data()).prefix(6).base64EncodedString() + " \($0.size)" }.sorted()
        }
        for item in records.values where interim.contains(item.name) && !finished { records[item.id] = nil }
        let seen = shape(records, now.data), old = shape(before.records, before.data), new = shape(after.records, after.data)
        if finished { expect(seen == new, label + ": finished, but \(difference(seen, new))") }
        else if atomic { expect(seen == old || seen == new, label + ": neither before nor after: \(difference(seen, old))") }
        else { expect(Set(old).intersection(new).isSubset(of: seen) && Set(seen).isSubset(of: Set(old).union(new)), label + ": \(difference(seen, old))") }
    }
    private static func difference(_ seen: [String], _ wanted: [String]) -> String {
        (Set(wanted).subtracting(seen).sorted().map { "-" + $0 } + Set(seen).subtracting(wanted).sorted().map { "+" + $0 }).prefix(6).joined(separator: ", ")
    }
}

final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?, wanted = false
    func set(_ task: Task<Void, Error>) { lock.withLock { self.task = task; if wanted { task.cancel() } } }
    func cancel() { lock.withLock { wanted = true; task?.cancel() } }
}
