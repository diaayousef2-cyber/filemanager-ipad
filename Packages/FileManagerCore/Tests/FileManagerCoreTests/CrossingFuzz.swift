// Kill-and-resume fuzzing of crossings between the public area and the private library.
// Shared by the package tests (CrossingTests) and the Windows host checks (VaultChecks, which
// compile this file into the same module as the vault sources).
import Foundation
#if canImport(FileManagerCore)
@testable import FileManagerCore
#endif

/// The simulated end of the process at a chosen step.
struct SimulatedCrash: Error {}

/// Throws at the `limit`-th step of a crossing, then never again.
final class CrashSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private let pause: Bool
    private(set) var points: [String: Int] = [:]
    /// With `pause`, the step is a Pause (the task is cancelled) instead of the end of the process.
    init(after limit: Int, pause: Bool = false) { remaining = limit; self.pause = pause }
    func hit(_ point: String) throws {
        let crash: Bool = lock.withLock {
            points[point, default: 0] += 1
            remaining -= 1
            return remaining == 0
        }
        if crash { if pause { throw CancellationError() } else { throw SimulatedCrash() } }
    }
}

/// Deterministic generator (SplitMix64), so every failure replays from its seed.
struct CrossingRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
    mutating func bytes(_ count: Int) -> Data {
        var data = Data(capacity: count)
        while data.count < count { var word = next(); withUnsafeBytes(of: &word) { data.append(contentsOf: $0.prefix(count - data.count)) } }
        return data
    }
}

enum CrossingFuzz {
    /// One file of a transferred tree: its path below the top-level item ("*" stands for the
    /// top-level name, which may change when the destination already uses it) and its contents.
    struct File: Hashable {
        var inner: String
        var data: Data
    }

    /// Each observed original is evidence for one expected original, not every identical one.
    static func unmatched(_ required: [File], in observed: [File]) -> [File] {
        var available: [File: Int] = [:]
        for file in observed { available[file, default: 0] += 1 }
        return required.filter { file in
            guard let n = available[file], n > 0 else { return true }
            available[file] = n - 1
            return false
        }
    }

    /// Runs `rounds` random crossings, each killed at random steps and resumed (or cancelled), and
    /// returns every problem found. Nothing may be lost, duplicated or left behind.
    static func run(base: URL, seed: UInt64, rounds: Int) async -> [String] {
        var problems: [String] = []
        var random = CrossingRandom(state: seed)
        let savedCheckpoint = VaultStore.checkpointChunks
        defer { VaultStore.checkpointChunks = savedCheckpoint }
        var crashes = 0, cancels = 0, tampered = 0
        for round in 0..<rounds {
            VaultStore.checkpointChunks = random.pick([1, 2, 64])
            let root = base.appendingPathComponent("round-\(round)", isDirectory: true)
            do {
                let outcome = try await oneRound(root, random: &random, label: "round \(round) seed 0x" + String(seed, radix: 16))
                problems += outcome.problems; crashes += outcome.crashes; cancels += outcome.cancelled ? 1 : 0; tampered += outcome.tampered
            } catch { problems.append("round \(round): \(error)") }
            try? FileManager.default.removeItem(at: root)
        }
        if crashes == 0, rounds >= 8 { problems.append("no crash was ever simulated") }
        print("CROSSING_FUZZ rounds=\(rounds) crashes=\(crashes) cancels=\(cancels) tampered=\(tampered) problems=\(problems.count)")
        return problems
    }

    /// A benign display fallback must never permit retiring an item whose
    /// only persistent metadata could not be authenticated or decoded.
    static func metadataIntegrity(base: URL) async throws {
        let fm = FileManager.default
        let publicRoot = base.appendingPathComponent("Public")
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: base.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        for beforePlan in [true, false] {
            let name = beforePlan ? "malformed-before.txt" : "malformed-after.txt"
            let source = publicRoot.appendingPathComponent(name)
            let content = Data("keep this file".utf8)
            try content.write(to: source)
            if beforePlan { try ItemAttributes.set(ItemAttributes.annotation, Data([0xFF, 0xFE]), at: source.path) }
            let id = try await vault.planIntoVault([name], publicRoot: publicRoot, parent: nil, copy: false, destination: "Private")
            if !beforePlan { try ItemAttributes.set(ItemAttributes.annotation, Data([0xFF, 0xFE]), at: source.path) }
            let result = try await vault.runCrossing(id, publicRoot: publicRoot)
            guard !result.failures.isEmpty, try Data(contentsOf: source) == content,
                  result.vaultItems.count == 1 else { throw FMError.invalidData }
        }
        let folder = publicRoot.appendingPathComponent("Artwork")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let old = folder.appendingPathComponent("cover.jpg"), renamed = folder.appendingPathComponent("renamed.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: old)
        guard let identity = PublicFileIdentity.read(old) else { throw FMError.invalidData }
        let cover = AlbumCover(source: PlaylistReference(path: "Artwork/cover.jpg", identity: identity))
        let annotation = ItemAnnotation(note: "folder note", folderArtwork: cover)
        try ItemAttributes.set(ItemAttributes.annotation, annotation.encoded(privateMode: false, kind: .folder), at: folder.path)
        try fm.moveItem(at: old, to: renamed)
        let transfer = try await vault.planIntoVault(["Artwork"], publicRoot: publicRoot, parent: nil, copy: true, destination: "Private")
        let result = try await vault.runCrossing(transfer, publicRoot: publicRoot)
        guard let id = result.vaultItems.first, result.failures.isEmpty,
              let media = try await vault.list(parent: id).first else { throw FMError.invalidData }
        let imported = try await vault.item(id)
        guard imported.annotation?.folderArtwork?.source.item == media.id, media.name == "renamed.jpg" else { throw FMError.invalidData }
        await vault.lock()
    }

    /// Deterministic regressions for an external edit that preserves both length
    /// and modification date, during a resume and after the copy is committed.
    static func sourceIntegrity(base: URL) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("Private"), publicRoot = base.appendingPathComponent("Public")
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let oldCheckpoint = VaultStore.checkpointChunks
        VaultStore.checkpointChunks = 1
        defer { VaultStore.checkpointChunks = oldCheckpoint }
        let original = Data(repeating: 0x43, count: 2 * CryptoReader.chunkSize + 7)
        var changed = original; changed[0] = 0x99
        for afterCommit in [false, true] {
            let name = afterCommit ? "committed.bin" : "paused.bin"
            let path = publicRoot.appendingPathComponent(name)
            try original.write(to: path)
            let date = try FileSystemSupport.Stamp(path).modified
            let plannedIdentity = PublicFileIdentity.read(path)
            let id = try await vault.planIntoVault([name], publicRoot: publicRoot, parent: nil, copy: false, destination: "Private")
            let counter = CrashSwitch(after: 2)
            do {
                _ = try await vault.runCrossing(id, publicRoot: publicRoot, progress: { _ in }) { point in
                    if afterCommit { if point == "committed" { throw SimulatedCrash() } }
                    else if point == "chunk" { try counter.hit(point) }
                }
                throw FMError.invalidData
            } catch is SimulatedCrash {}
            let handle = try FileHandle(forWritingTo: path)
            try handle.seek(toOffset: 0); try handle.write(contentsOf: Data([0x99])); try handle.close()
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
            let observedIdentity = PublicFileIdentity.read(path)
            let changedIdentity = plannedIdentity != nil && plannedIdentity != observedIdentity
            let result = try await vault.runCrossing(id, publicRoot: publicRoot)
            #if !canImport(Darwin)
            // Some non-Apple Foundation/filesystem combinations report ctime
            // as creationDate. This changes the identity on an in-place edit.
            // Refusal is the correct safe result in that case, not a lost file.
            // On iPad/APFS the original identity stays stable and the stricter
            // resume/byte-comparison assertions below must still pass.
            if !afterCommit, changedIdentity {
                guard result.vaultItems.isEmpty, result.failures.count == 1, try Data(contentsOf: path) == changed else {
                    throw FMError.unsupported("Changed host identity must refuse the crossing and retain the new original.")
                }
                print("PUBLIC_SOURCE_INTEGRITY host identity changed: refusal preserved original")
                continue
            }
            #endif
            guard let item = result.vaultItems.first else { throw FMError.unsupported("Source integrity: no committed item (afterCommit=\(afterCommit), changedIdentity=\(changedIdentity), failures=\(result.failures.count)).") }
            let reader = try await vault.reader(for: item)
            let actual = try reader.all(); await vault.release(reader)
            if afterCommit {
                guard actual == original, !result.failures.isEmpty, try Data(contentsOf: path) == changed else { throw FMError.unsupported("Committed source integrity: original copy or modified public source was not preserved.") }
            } else {
                guard actual == changed, !fm.fileExists(atPath: path.path) else { throw FMError.unsupported("Paused source integrity: resumed bytes or public source retirement differed.") }
            }
        }
        await vault.lock()
        print("PUBLIC_SOURCE_INTEGRITY passed (same-size same-date resume and retirement)")
    }

    /// A full-size but changed decrypted part must fail Copy as well as Move.
    /// The failure remains recorded after the next crash, not reclassified done.
    static func destinationIntegrity(base: URL) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("Private"), publicRoot = base.appendingPathComponent("Public")
        let transfers = base.appendingPathComponent("Transfers")
        try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore(), transferRoot: transfers)
        try await vault.setup(passcode: "2468")
        let bytes = Data(repeating: 0x72, count: CryptoReader.chunkSize + 17)
        for copy in [true, false] {
            let name = copy ? "copy.bin" : "move.bin"
            let item = try await vault.importData(bytes, name: name, parent: nil)
            let crossing = try await vault.planIntoPublic([item.id], folder: "", copy: copy, destination: "Public")
            do {
                _ = try await vault.runCrossing(crossing, publicRoot: publicRoot, progress: { _ in }) {
                    if $0 == "rename" { throw SimulatedCrash() }
                }
                throw FMError.invalidData
            } catch is SimulatedCrash {}
            guard let partial = fm.enumerator(at: transfers, includingPropertiesForKeys: nil)?.compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == "0.part" }) else { throw FMError.invalidData }
            let stamp = try FileSystemSupport.Stamp(partial)
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seek(toOffset: 0); try handle.write(contentsOf: Data([0x11])); try handle.close()
            try fm.setAttributes([.modificationDate: stamp.modified], ofItemAtPath: partial.path)
            do {
                _ = try await vault.runCrossing(crossing, publicRoot: publicRoot, progress: { _ in }) {
                    if $0 == "finish" { throw SimulatedCrash() }
                }
                throw FMError.invalidData
            } catch is SimulatedCrash {}
            let result = try await vault.runCrossing(crossing, publicRoot: publicRoot)
            guard result.failures.count == 1, result.publicPaths.isEmpty else { throw FMError.invalidData }
            let reader = try await vault.reader(for: item.id)
            let original = try reader.all(); await vault.release(reader)
            guard original == bytes else { throw FMError.invalidData }
        }
        // An external replacement with identical bytes is still a different
        // original. It must not be moved simply because its path matches.
        let file = publicRoot.appendingPathComponent("replacement.bin")
        try bytes.write(to: file)
        if let oldIdentity = PublicFileIdentity.read(file) {
            let crossing = try await vault.planIntoVault(["replacement.bin"], publicRoot: publicRoot, parent: nil, copy: false, destination: "Private")
            let saved = publicRoot.appendingPathComponent("original.bin")
            try fm.moveItem(at: file, to: saved)
            try bytes.write(to: file)
            guard PublicFileIdentity.read(file) != oldIdentity else { throw FMError.invalidData }
            let result = try await vault.runCrossing(crossing, publicRoot: publicRoot)
            guard result.failures.count == 1, result.vaultItems.isEmpty,
                  try Data(contentsOf: file) == bytes, try Data(contentsOf: saved) == bytes else { throw FMError.invalidData }
        }
        await vault.lock()
        print("PUBLIC_DESTINATION_INTEGRITY passed (copy/move digest failure survives second crash)")
    }

    private static func oneRound(_ root: URL, random: inout CrossingRandom, label: String) async throws -> (problems: [String], crashes: Int, cancelled: Bool, tampered: Int) {
        let fm = FileManager.default
        var problems: [String] = []
        func check(_ condition: Bool, _ message: @autoclosure () -> String) { if !condition { problems.append(label + ": " + message()) } }
        let index = root.appendingPathComponent("Support/Index", isDirectory: true)
        let publicRoot = root.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: publicRoot.appendingPathComponent("Source"), withIntermediateDirectories: true)
        let keys = MemoryDeviceKeyStore()
        var store = VaultStore(root: index, keys: keys)
        try await store.setup(passcode: "2468")

        let intoVault = random.chance(50), copy = random.chance(40)
        var expected: [File] = [], topNames: [String] = []
        // Something already in the destination, sometimes under the name of an arriving item.
        let blocker = random.bytes(random.int(0...300))
        var destinationFolder: UUID?
        let destinationPath = "Dest"
        try fm.createDirectory(at: publicRoot.appendingPathComponent(destinationPath), withIntermediateDirectories: true)
        destinationFolder = try await store.createFolder(name: "Dest", parent: nil).id

        func sizes() -> Int {
            switch random.int(0...9) {
            case 0: return 0
            case 1, 2: return random.int(1_048_570...3 * 1_048_576 + 17)
            default: return random.int(1...5_000)
            }
        }
        let topCount = random.int(1...3)
        var sourceIDs: [UUID] = [], sourcePaths: [String] = []
        /// Every source file, for interference from outside: its public path or private record.
        var handles: [(file: File, path: String?, id: UUID?)] = []
        for top in 0..<topCount {
            let name = top == 0 ? "Item" : "Item \(top)" + (random.chance(50) ? ".bin" : "")
            topNames.append(name)
            let folder = random.chance(60)
            if intoVault {
                let path = "Source/" + name
                sourcePaths.append(path)
                if folder {
                    try fm.createDirectory(at: publicRoot.appendingPathComponent(path), withIntermediateDirectories: true)
                    for child in 0..<random.int(0...5) {
                        let nested = random.chance(30) ? "Sub \(child % 2)/" : ""
                        if !nested.isEmpty { try fm.createDirectory(at: publicRoot.appendingPathComponent(path + "/" + nested), withIntermediateDirectories: true) }
                        let data = random.bytes(sizes())
                        try data.write(to: publicRoot.appendingPathComponent(path + "/" + nested + "file \(child).dat"))
                        expected.append(File(inner: "*/" + nested + "file \(child).dat", data: data))
                        handles.append((expected.last!, path + "/" + nested + "file \(child).dat", nil))
                    }
                    if random.chance(30) { try Data([1]).write(to: publicRoot.appendingPathComponent(path + "/.DS_Store")) }
                } else {
                    try fm.createDirectory(at: publicRoot.appendingPathComponent("Source"), withIntermediateDirectories: true)
                    let data = random.bytes(sizes())
                    try data.write(to: publicRoot.appendingPathComponent(path))
                    expected.append(File(inner: "*", data: data))
                    handles.append((expected.last!, path, nil))
                }
            } else {
                if folder {
                    let made = try await store.createFolder(name: name, parent: nil)
                    sourceIDs.append(made.id)
                    var subs: [Int: UUID] = [:]
                    for child in 0..<random.int(0...5) {
                        var parent = made.id, nested = ""
                        if random.chance(30) {
                            let key = child % 2
                            if subs[key] == nil { subs[key] = try await store.createFolder(name: "Sub \(key)", parent: made.id).id }
                            parent = subs[key]!; nested = "Sub \(key)/"
                        }
                        let data = random.bytes(sizes())
                        let made = try await store.importStream(length: Int64(data.count), name: "file \(child).dat", parent: parent, source: CrossingSource(data))
                        expected.append(File(inner: "*/" + nested + "file \(child).dat", data: data))
                        handles.append((expected.last!, nil, made.id))
                    }
                } else {
                    let data = random.bytes(sizes())
                    sourceIDs.append(try await store.importStream(length: Int64(data.count), name: name, parent: nil, source: CrossingSource(data)).id)
                    expected.append(File(inner: "*", data: data))
                    handles.append((expected.last!, nil, sourceIDs.last!))
                }
            }
        }
        if random.chance(50) {
            if intoVault { _ = try await store.importData(blocker, name: topNames[0], parent: destinationFolder) }
            else { try blocker.write(to: publicRoot.appendingPathComponent(destinationPath + "/" + topNames[0])) }
        }
        let before = try await snapshot(store, publicRoot: publicRoot, destination: destinationFolder, destinationPath: destinationPath)

        let id = intoVault
            ? try await store.planIntoVault(sourcePaths, publicRoot: publicRoot, parent: destinationFolder, copy: copy, destination: "Dest")
            : try await store.planIntoPublic(sourceIDs, folder: destinationPath, copy: copy, destination: "Dest")

        var crashes = 0, pauses = 0, finished = false, cancelled = false
        /// Sources deleted or edited from outside between attempts (originals), and edited contents.
        var touched: [File] = [], edits: [File] = []
        for attempt in 0..<8 {
            let limit = random.chance(70) ? random.int(1...20) : random.int(1...160)
            let fault: CrashSwitch? = attempt < 7 && random.chance(85) ? CrashSwitch(after: limit, pause: random.chance(25)) : nil
            do {
                var hook: CrossingFault?
                if let fault { hook = { @Sendable point in try fault.hit(point) } }
                _ = try await store.runCrossing(id, publicRoot: publicRoot, progress: { _ in }, fault: hook)
                finished = true; break
            } catch CrossingRecoveryError.incompleteOriginal where !touched.isEmpty && !intoVault {
                // The original was deleted for good while half of it was copied: the crossing stays until the person cancels it.
                let pending = await store.crossings()
                check(pending.map(\.id) == [id], "a crossing without its original stays listed")
                try await store.cancelCrossing(id, publicRoot: publicRoot)
                cancelled = true; break
            } catch is CancellationError {
                // Paused: the same library resumes it; it is offered while paused.
                pauses += 1
                let pending = await store.crossings()
                check(pending.map(\.id) == [id], "a paused crossing stays listed")
            } catch is SimulatedCrash {
                crashes += 1
                // The process ends: the library never locks cleanly. Garbage may follow the log.
                await store.lock()
                try Data().write(to: index.appendingPathComponent(VaultStore.sessionMarker))
                let log = index.appendingPathComponent(VaultStore.crossingsName + "/" + id.uuidString.lowercased() + "/" + CrossingJournal.logName)
                if random.chance(30), let handle = try? FileHandle(forWritingTo: log) {
                    _ = try? handle.seekToEnd(); try? handle.write(contentsOf: random.bytes(random.int(1...90))); try? handle.close()
                }
                store = VaultStore(root: index, keys: keys)
                try await store.unlock(passcode: "2468")
                let pending = await store.crossings()
                check(pending.map(\.id) == [id] || pending.isEmpty, "after a crash the crossing is offered again (\(pending.count))")
                if pending.isEmpty { finished = true; break }
                // Someone deletes or edits a source meanwhile (a computer, the Files app, the person).
                if random.chance(25), let handle = handles.randomElement(using: &random), !touched.contains(handle.file) {
                    if let path = handle.path, fm.fileExists(atPath: publicRoot.appendingPathComponent(path).path) {
                        touched.append(handle.file)
                        if random.chance(50) { try fm.removeItem(at: publicRoot.appendingPathComponent(path)) }
                        else {
                            let edited = handle.file.data + random.bytes(random.int(1...40))
                            try edited.write(to: publicRoot.appendingPathComponent(path))
                            edits.append(File(inner: handle.file.inner, data: edited))
                        }
                    } else if let id = handle.id, (try? await store.item(id)) != nil {
                        touched.append(handle.file)
                        try await store.deletePermanently([id])
                    }
                }
                if random.chance(12) {
                    try await store.cancelCrossing(id, publicRoot: publicRoot)
                    cancelled = true; break
                }
            }
        }
        check(finished || cancelled, "the crossing ended")
        let after = try await snapshot(store, publicRoot: publicRoot, destination: destinationFolder, destinationPath: destinationPath)
        let pending = await store.crossings()
        check(pending.isEmpty, "no crossing is left over")
        check(!fm.fileExists(atPath: index.appendingPathComponent(VaultStore.crossingsName + "/" + id.uuidString.lowercased()).path), "the journal is gone")
        let orphans = try await store.unreferencedData()
        check(orphans.files == 0, "no encrypted data without a record (\(orphans.files))")
        let rootItems = try await store.list(parent: nil)
        check(rootItems.allSatisfy { $0.name != "Recovered Files" }, "nothing was rescued as a lost file")
        // What was in the destination before is untouched.
        check(unmatched(before.destination, in: after.destination).isEmpty, "existing destination items stay")

        let arrived = unmatched(after.destination, in: before.destination)
        let stayed = after.source
        // Files nobody touched from outside must behave exactly; touched ones may be gone or edited.
        var strict = expected
        for file in touched { if let index = strict.firstIndex(of: file) { strict.remove(at: index) } }
        var allowed = Set(expected + edits)
        // Its private original was deleted for good meanwhile: cancelling keeps the only copy beside the destination (`keepDrafts`).
        if cancelled, !intoVault { allowed.formUnion(touched.map { File(inner: "*", data: $0.data) }) }
        check(arrived.count <= expected.count, "no duplicates arrive (\(arrived.count) for \(expected.count))")
        for file in arrived { check(allowed.contains(file), "\(file.inner) (\(file.data.count) B) arrived with contents that never existed") }
        if cancelled {
            // Every file survives somewhere: in its place, or arrived.
            for file in unmatched(strict, in: arrived + stayed) {
                check(false, "\(file.inner) (\(file.data.count) B) did not survive a cancel")
            }
        } else if finished {
            let missing = unmatched(strict, in: arrived)
            check(missing.isEmpty, "arrived \(arrived.count) files, expected \(expected.count): " + describe(arrived, expected))
            if touched.isEmpty {
                check(arrived.count == expected.count && missing.isEmpty, "exactly the sources arrive: " + describe(arrived, expected))
                if copy { check(stayed.count == before.source.count && unmatched(before.source, in: stayed).isEmpty, "a copy leaves its sources") }
                else { check(stayed.isEmpty, "a move takes its sources away (\(stayed.count) left)") }
            } else if !copy {
                for file in stayed { check(edits.contains(file), "a move leaves only edited originals behind (\(file.inner))") }
            }
        }
        await store.lock()
        return (problems, crashes, cancelled, touched.count)
    }

    private static func describe(_ arrived: [File], _ expected: [File]) -> String {
        let missing = unmatched(expected, in: arrived).map { "-\($0.inner)(\($0.data.count))" }
        let extra = unmatched(arrived, in: expected).map { "+\($0.inner)(\($0.data.count))" }
        return (missing + extra).prefix(8).joined(separator: " ")
    }

    struct Snapshot { var source: [File]; var destination: [File] }
    /// The files of the transferred tree on both sides. Destination items count as arrived when
    /// their top-level item is not one that existed before.
    static func snapshot(_ store: VaultStore, publicRoot: URL, destination: UUID?, destinationPath: String) async throws -> Snapshot {
        var source: [File] = [], target: [File] = []
        let records = try await store.records().filter { $0.trashed == nil }
        var byParent: [UUID?: [LibraryItem]] = [:]
        for item in records { byParent[item.parent, default: []].append(item) }
        func vaultFiles(under item: LibraryItem, inner: String) async throws -> [File] {
            if !item.folder {
                let reader = try await store.reader(for: item.id)
                let data: Data
                do { data = try reader.all() } catch { await store.release(reader); throw error }
                await store.release(reader)
                return [File(inner: inner, data: data)]
            }
            var result: [File] = []
            for child in byParent[item.id] ?? [] { result += try await vaultFiles(under: child, inner: inner + "/" + child.name) }
            return result
        }
        func publicFiles(_ url: URL, inner: String) throws -> [File] {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { throw CocoaError(.fileReadNoSuchFile) }
            if !directory.boolValue { return [File(inner: inner, data: try Data(contentsOf: url))] }
            var result: [File] = []
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() where !name.hasPrefix(".") {
                result += try publicFiles(url.appendingPathComponent(name), inner: inner + "/" + name)
            }
            return result
        }
        // Public: the Source folder and the destination folder.
        let sourceURL = publicRoot.appendingPathComponent("Source")
        for name in try FileManager.default.contentsOfDirectory(atPath: sourceURL.path).sorted() where !name.hasPrefix(".") {
            source += try publicFiles(sourceURL.appendingPathComponent(name), inner: "*")
        }
        let publicDestination = publicRoot.appendingPathComponent(destinationPath)
        var publicArrivals: [File] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: publicDestination.path).sorted() where !name.hasPrefix(".") {
            publicArrivals += try publicFiles(publicDestination.appendingPathComponent(name), inner: "*")
        }
        // Private: top-level items other than Dest are sources; Dest holds the arrivals.
        var vaultSources: [File] = [], vaultArrivals: [File] = []
        for item in byParent[nil] ?? [] where item.id != destination { vaultSources += try await vaultFiles(under: item, inner: "*") }
        for item in byParent[destination] ?? [] { vaultArrivals += try await vaultFiles(under: item, inner: "*") }
        // Which side is the source depends on the direction; both are reported and the caller
        // compares the ones that matter (the other side is empty or unchanged).
        source = source + vaultSources
        target = publicArrivals + vaultArrivals
        return Snapshot(source: source, destination: target)
    }
}

/// Bytes in order, for `importStream`.
final class CrossingSource: MediaByteSource {
    private let data: Data
    private var offset = 0
    init(_ data: Data) { self.data = data }
    func read(_ count: Int) throws -> Data {
        let end = min(data.count, offset + count)
        defer { offset = end }
        return data.subdata(in: offset..<end)
    }
}

extension CrossingRandom {
    mutating func pick<T>(_ values: [T]) -> T { values[int(0...values.count - 1)] }
}
