// Host checks for the private library, compiled together with the real vault sources by
// scripts/host-swift-check.py (same module, so internal types are reachable) against
// swift-crypto. Arguments: seed (hex) and fuzz case count.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Deterministic generator (SplitMix64) so every failure can be replayed from its seed.
struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func pick<T>(_ values: [T]) -> T { values[int(0...values.count - 1)] }
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
}

nonisolated(unsafe) var failures = 0
func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition {
        failures += 1
        if failures <= 40 { print("FAIL: " + message()) }
    }
}
func expectError(_ message: String, _ matches: (Error) -> Bool = { _ in true }, _ body: () async throws -> Void) async {
    do { try await body(); expect(false, message + ": no error") }
    catch { expect(matches(error), message + ": unexpected \(error)") }
}
func valid(_ name: String) -> Bool { (try? PathPolicy.filename(name)) != nil }
func ok<T>(_ message: String, _ body: () async throws -> T) async -> T? {
    do { return try await body() } catch { expect(false, message + ": \(error)"); return nil }
}

@main
struct VaultChecks {
    static func main() async { exit(await run()) }

    // Unwind cleanup defers before terminating the process.
    private static func run() async -> Int32 {
        let arguments = CommandLine.arguments
        let seed = arguments.count > 1 ? UInt64(arguments[1].dropFirst(2), radix: 16) ?? 1 : 0x5EED_2026_1205
        let cases = arguments.count > 2 ? Int(arguments[2]) ?? 50_000 : 50_000
        print("VAULT_CHECKS seed=0x" + String(seed, radix: 16) + " cases=\(cases)")
        let started = Date()
        albumFuzz(seed: seed, steps: cases)
        passcodeChecks()
        fileSnifferChecks(seed: seed, cases: max(2_000, cases / 2))
        attemptChecks(seed: seed &+ 1)
        codecChecks(seed: seed &+ 2, cases: max(1_000, cases / 10))
        inventoryFuzz(seed: seed &+ 3, steps: max(2_000, cases / 5))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VaultChecks-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        await interopChecks(base.appendingPathComponent("interop"))
        await vaultFlows(base.appendingPathComponent("flows"))
        await recoveryGuardChecks(base.appendingPathComponent("session-guards"))
        await exportSessionChecks(base.appendingPathComponent("export-session"))
        spoolRecoveryChecks(base.appendingPathComponent("spool-crash"), seed: seed)
        await journalCrashChecks(base.appendingPathComponent("journal"))
        await safetyChecks(base.appendingPathComponent("safety"))
        await crashFuzz(base.appendingPathComponent("crash"), seed: seed &+ 5, rounds: max(16, cases / 1_500))
        await compactionChecks(base.appendingPathComponent("compaction"))
        await largeSnapshotChecks(base.appendingPathComponent("streamed-snapshot"))
        await thumbnailStoreChecks(base.appendingPathComponent("thumbnails"), seed: seed &+ 7, steps: max(400, cases / 50))
        await storeFuzz(base.appendingPathComponent("fuzz"), seed: seed &+ 4, steps: max(400, cases / 100))
        do { try await CrossingFuzz.sourceIntegrity(base: base.appendingPathComponent("source-integrity")) } catch { expect(false, "public source integrity: " + String(describing: error)) }
        do { try await CrossingFuzz.metadataIntegrity(base: base.appendingPathComponent("metadata-integrity")) } catch { expect(false, "public metadata integrity: " + String(describing: error)) }
        do { try await CrossingFuzz.destinationIntegrity(base: base.appendingPathComponent("destination-integrity")) } catch { expect(false, "public destination integrity: " + String(describing: error)) }
        for problem in await CrossingFuzz.run(base: base.appendingPathComponent("crossings"), seed: seed &+ 6, rounds: max(24, cases / 800)) { expect(false, problem) }
        scaleChecks()
        print(String(format: "VAULT_CHECKS time %.1f s", Date().timeIntervalSince(started)))
        print(failures == 0 ? "VAULT_CHECKS passed" : "VAULT_CHECKS failed: \(failures) problem(s)")
        return failures == 0 ? 0 : 1
    }

    static func albumFuzz(seed: UInt64, steps: Int) {
        var state = seed, album = FileAlbum(name: "Fuzz"), expected: [PlaylistReference] = []
        let refs = (0..<128).map { PlaylistReference(path: "Documents/item-\($0).txt") }
        for i in 0..<steps {
            state = state &* 6364136223846793005 &+ 1
            let ref = refs[Int((state >> 32) % UInt64(refs.count))]
            switch state % 6 {
            case 0: album.add([ref, ref]); if !expected.contains(ref) { expected.append(ref) }
            case 1: album.remove([ref]); expected.removeAll { $0 == ref }
            case 2: if expected.contains(ref) { album.setStyle(AlbumShortcutStyle(source: ref, alias: "Item \(i)")) }
            case 3:
                if let target = expected.last, target != ref, expected.contains(ref) {
                    album.reorder([ref], before: target)
                    expected.removeAll { $0 == ref }
                    expected.insert(ref, at: expected.firstIndex(of: target)!)
                }
            case 4:
                let moving = Set(expected.enumerated().filter { $0.offset % 7 == 1 }.map { $0.element })
                album.reorder(moving, before: nil)
                expected = expected.filter { !moving.contains($0) } + expected.filter { moving.contains($0) }
            default: if let old = expected.first {
                album.relink(old, to: ref)
                if old != ref { if expected.contains(ref) { expected.removeFirst() } else { expected[0] = ref } }
            }
            }
            expect(album.entries == expected, "album ordering and deduplication at \(i)")
            expect((try? FileAlbum.validate([album], privateMode: false)) != nil, "valid album after transition \(i)")
        }
        let a = PlaylistReference(path: "A.txt"), b = PlaylistReference(path: "B.txt")
        var swapped = FileAlbum(name: "Swap", entries: [a, b])
        swapped.setStyle(AlbumShortcutStyle(source: a, alias: "first"))
        swapped.setStyle(AlbumShortcutStyle(source: b, alias: "second"))
        let moved = FileAlbum.relocated([swapped], using: PublicPathMap([("A.txt", "B.txt"), ("B.txt", "A.txt")]))?.first
        expect(moved?.entries == [b, a], "simultaneous swaps retain both shortcuts")
        expect(moved?.style(for: b)?.alias == "first" && moved?.style(for: a)?.alias == "second", "swap retains independent styles")
        print("ALBUM_FUZZ \(steps) transitions")
    }

    // MARK: Passcode, recovery key, attempts

    static func passcodeChecks() {
        expect(Passcode.normalize("1234") == "1234", "4 digits")
        expect(Passcode.normalize("123456") == "123456", "6 digits")
        expect(Passcode.normalize("123") == nil, "3 digits rejected")
        expect(Passcode.normalize("0739164208573186") == "0739164208573186", "16 digits preserved")
        expect(Passcode.normalize("12345678901234567") == nil, "17 digits rejected")
        expect(Passcode.normalize("12a4") == nil, "letters rejected")
        expect(Passcode.normalize("１２３４") == nil, "full-width digits rejected")
        expect(Passcode.normalize("١٢٣٤") == nil, "Arabic-Indic digits rejected")
        expect(Passcode.normalize(" 1234") == nil, "spaces rejected")
        expect(Passcode.normalize("1\u{301}234") == nil, "combining marks rejected")
        for weak in ["0000", "1234", "4321", "1212", "123123", "2580", "696969", "987654"] { expect(Passcode.isEasyToGuess(weak), weak + " is easy to guess") }
        for fine in ["2468", "1357", "8204", "530917", "97531", "1213", "121312", "1221"] { expect(!Passcode.isEasyToGuess(fine), fine + " is not flagged") }
    }
    static func fileSnifferChecks(seed: UInt64, cases: Int) {
        let mp4: [UInt8] = [0, 0, 0, 0x18]
        let samples: [([UInt8], String)] = [
            ([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10], "jpg"), ([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0], "png"), (Array("GIF89a..".utf8), "gif"),
            (Array("%PDF-1.7\n".utf8), "pdf"), (mp4 + Array("ftypheic0000".utf8), "heic"), (mp4 + Array("ftypqt  0000".utf8), "mov"),
            (mp4 + Array("ftypisom0000".utf8), "mp4"), (mp4 + Array("ftypM4A 0000".utf8), "m4a"), (Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBPVP8 ".utf8), "webp"),
            (Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAVEfmt ".utf8), "wav"), ([0x50, 0x4B, 3, 4, 20, 0], "zip"), (Array("Rar!\u{1A}\u{07}".utf8), "rar"),
            (Array("ID3\u{03}".utf8), "mp3"), (Array("fLaC".utf8), "flac"), ([0x1A, 0x45, 0xDF, 0xA3, 0x9F], "mkv"),
            (Array("hello world\n".utf8), "txt"), (Array("hé".utf8).dropLast(1).map { $0 }, "txt"), ([0, 1, 2, 3, 0xFE], "bin"), ([], "bin"),
            (Array("BMpretty plain text that starts with BM".utf8), "txt"),
        ]
        for (bytes, expected) in samples { expect(FileSniffer.fileExtension(for: Data(bytes)) == expected, "sniff \(expected): got \(FileSniffer.fileExtension(for: Data(bytes)))") }
        var random = Random(state: seed)
        for _ in 0..<cases {
            let bytes = (0..<random.int(0...700)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let ext = FileSniffer.fileExtension(for: Data(bytes))
            expect(!ext.isEmpty && ext.count <= 5 && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }, "sniff result \(ext)")
            expect(valid("Recovered File." + ext), "recovered names are valid")
        }
        print("FILE_SNIFFER cases=\(cases)")
    }
    static func attemptChecks(seed: UInt64) {
        var previous = 0.0
        for count in 0...40 {
            let delay = UnlockAttempts.delay(afterFailures: count)
            expect(delay >= previous, "delay is monotone at \(count)"); previous = delay
        }
        expect(UnlockAttempts.delay(afterFailures: 5) == 0 && UnlockAttempts.delay(afterFailures: 6) == 60 && UnlockAttempts.delay(afterFailures: 9) == 3600, "schedule")
        var extreme = UnlockAttempts(failures: Int.max)
        extreme.recordFailure(now: 100)
        expect(extreme.failures == 1_000 && extreme.remaining(now: 100) == 3_600, "corrupt extreme value remains bounded")
        expect(UnlockAttempts.delay(afterFailures: Int.min) == 0, "corrupt negative value cannot overflow")
        var random = Random(state: seed)
        for _ in 0..<20_000 {
            var attempts = UnlockAttempts()
            let now = Double(random.int(1_000_000...2_000_000_000))
            for _ in 0..<random.int(1...14) { attempts.recordFailure(now: now) }
            let remainingNow = attempts.remaining(now: now)
            expect(remainingNow == UnlockAttempts.delay(afterFailures: attempts.failures), "fresh lock equals the delay")
            // Moving the clock backward never shortens or endlessly extends the lock.
            let back = now - Double(random.int(1...100_000_000))
            let remainingBack = attempts.remaining(now: back)
            expect(remainingBack >= remainingNow && remainingBack <= UnlockAttempts.delay(afterFailures: attempts.failures), "clock rollback: \(remainingBack) vs \(remainingNow)")
            expect(attempts.remaining(now: .nan) == UnlockAttempts.delay(afterFailures: attempts.failures), "non-finite clock keeps the full delay")
        }
        var counted = UnlockAttempts()
        for _ in 0..<12 { counted.recordFailure(now: 1) }
        expect(counted.lastFailure == 1, "time of the last failure recorded")
    }

    // MARK: Codec

    static func randomItem(_ random: inout Random, parent: UUID?, folder: Bool) -> LibraryItem {
        var item = LibraryItem(parent: parent, name: random.pick(["a", "B", "Café", "e\u{301}", "日本.txt", "x.JPG", "photo (2).heic", String(repeating: "n", count: 255)]), folder: folder,
                               size: folder ? 0 : Int64(random.int(0...Int(Int32.max))) * Int64(random.int(1...512)))
        item.modified = Date(timeIntervalSinceReferenceDate: Double(random.int(-1_000_000_000...1_000_000_000)) + 0.25)
        if !folder && random.chance(30) { item.contentID = UUID() }
        if random.chance(20) {
            let start = Double(random.int(0...100_000)) / 8
            item.thumbnail = random.chance(50) ? .still(at: start) : ThumbnailChoice(mode: .live, start: start, end: start + Double(random.int(1...400)) / 8, frames: random.int(2...60),
                                                                                       crop: random.chance(50) ? nil : ThumbnailCrop(x: 0.25, y: 0, width: 0.5, height: 1))
        }
        if random.chance(20) { item.trashed = Date(timeIntervalSinceReferenceDate: Double(random.int(0...900_000_000))) }
        return item
    }
    static func codecChecks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        // A thumbnail that does not decode costs only the thumbnail, never the record or the library.
        var poster = LibraryItem(name: "clip.mp4", size: 10); poster.thumbnail = .still(at: 3)
        var damaged = [UInt8](InventoryCodec.encodeSnapshot([poster], count: 1))
        damaged[damaged.count - 16 - 37] = 9  // the choice's version byte (the dates follow it)
        let opened = try? InventoryCodec.decodeSnapshot(Data(damaged))
        expect(opened?.count == 1 && opened?.first?.thumbnail == nil && opened?.first?.name == "clip.mp4", "a damaged thumbnail leaves the record readable")
        // 0x40 once marked a color tag list in the same place: such records stay refused, never repaired.
        var tagged = [UInt8](InventoryCodec.encodeSnapshot([LibraryItem(name: "tagged.txt", size: 1)], count: 1))
        tagged[16] |= 0x40
        tagged.insert(contentsOf: [1, 3] + Array("red".utf8), at: tagged.count - 16)
        var refusal: Error?
        do { _ = try InventoryCodec.decodeSnapshot(Data(tagged)) } catch { refusal = error }
        if case FMError.unsupported? = refusal {} else { expect(false, "a legacy color tag list is refused as unsupported: \(String(describing: refusal))") }
        var legacy = [UInt8](InventoryCodec.encodeSnapshot([LibraryItem(name: "old.mp4", size: 10)], count: 1))
        // Hand-made record with the old 0x10 poster time: flags at 16, size and modified follow the ID.
        let flagsAt = 16
        legacy[flagsAt] |= 0x10
        legacy.insert(contentsOf: withUnsafeBytes(of: (2.5).bitPattern.littleEndian, Array.init), at: flagsAt + 1 + 16 + 8 + 8)
        let old = try? InventoryCodec.decodeSnapshot(Data(legacy))
        expect(old?.first?.thumbnail == ThumbnailChoice(mode: .still, revision: ThumbnailChoice.legacy, start: 2.5), "an old poster time reads as a still")
        var accepted = 0
        for _ in 0..<cases / 10 {
            let items = (0..<random.int(0...40)).map { _ in randomItem(&random, parent: random.chance(50) ? UUID() : nil, folder: random.chance(30)) }
            let snapshot = InventoryCodec.encodeSnapshot(items, count: items.count)
            expect((try? InventoryCodec.decodeSnapshot(snapshot)) == items, "snapshot round trip")
            let change = InventoryChange(upserts: items, removals: (0..<random.int(0...5)).map { _ in UUID() })
            expect((try? InventoryCodec.decodeChange(InventoryCodec.encodeChange(change))) == change, "change round trip")
            // Mutations never crash; accepted results re-encode to themselves.
            for _ in 0..<10 {
                var bytes = [UInt8](snapshot)
                switch random.int(0...3) {
                case 0: if !bytes.isEmpty { bytes[random.int(0...bytes.count - 1)] ^= UInt8(1 << random.int(0...7)) }
                case 1: bytes.removeLast(min(bytes.count, random.int(1...20)))
                case 2: bytes += (0..<random.int(1...20)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                default: bytes = (0..<random.int(0...200)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
                }
                if let decoded = try? InventoryCodec.decodeSnapshot(Data(bytes)) {
                    accepted += 1
                    let again = InventoryCodec.encodeSnapshot(decoded, count: decoded.count)
                    // Not always byte for byte: an old bare poster time (0x10) is written back as a
                    // thumbnail choice (0x40), and a thumbnail that no longer decodes is dropped.
                    expect((try? InventoryCodec.decodeSnapshot(again)) == decoded, "accepted mutation re-encodes stably")
                    expect(decoded.allSatisfy { !$0.name.isEmpty && $0.name.utf8.count <= 255 && (0...(Int64(1) << 40)).contains($0.size) }, "decoded fields stay in bounds")
                }
                _ = try? InventoryCodec.decodeChange(Data(bytes))
            }
        }
        // A huge declared count must not allocate before failing.
        var writer = ByteWriter(capacity: 16); writer.bytes(InventoryCodec.snapshotMagic); writer.u32(1); writer.u64(UInt64.max)
        expect((try? InventoryCodec.decodeSnapshot(writer.data)) == nil, "absurd count rejected")
        print("CODEC_FUZZ cases=\(cases) acceptedMutations=\(accepted)")
    }

    // MARK: Inventory differential fuzz

    /// Independent, deliberately naive statement of the invariants.
    static func referenceValid(_ items: [UUID: LibraryItem]) -> Bool {
        var storages = Set<UUID>(), names = Set<String>()
        for item in items.values {
            guard (try? PathPolicy.filename(item.name)) != nil, item.size >= 0, item.size <= 1 << 40, item.parent != item.id else { return false }
            if item.folder && item.contentID != nil { return false }
            if !item.folder, !storages.insert(item.storageID).inserted { return false }
            if item.trashed == nil, !names.insert((item.parent?.uuidString ?? "-") + "/" + FileNaming.key(item.name)).inserted { return false }
            var cursor = item.parent, depth = 0, seen: Set<UUID> = [item.id]
            while let current = cursor {
                guard let parent = items[current], parent.folder, seen.insert(current).inserted else { return false }
                depth += 1
                guard depth <= 128 else { return false }
                cursor = parent.parent
            }
        }
        return true
    }
    static func referenceHidden(_ items: [UUID: LibraryItem], _ id: UUID) -> Bool {
        var cursor: UUID? = id
        while let current = cursor, let item = items[current] { if item.trashed != nil { return true }; cursor = item.parent }
        return false
    }
    static func inventoryFuzz(seed: UInt64, steps: Int) {
        var random = Random(state: seed)
        let inventory = Inventory()
        var model: [UUID: LibraryItem] = [:]
        var accepted = 0, rejected = 0, mismatches = 0
        let names = ["a", "A", "b", "Café", "cafe\u{301}", "notes.txt", "NOTES.TXT", "x"]
        func anyID() -> UUID? { model.isEmpty ? nil : model.keys.randomElement(using: &random) }
        func anyFolder() -> UUID? { let folders = model.values.filter(\.folder); return folders.isEmpty || random.chance(15) ? nil : folders.randomElement(using: &random)?.id }
        for step in 0..<steps {
            var change = InventoryChange()
            switch random.int(0...10) {
            case 0, 1:
                for _ in 0..<random.int(1...4) {
                    var item = LibraryItem(parent: anyFolder(), name: random.pick(names), folder: random.chance(40))
                    if random.chance(10) { item.trashed = Date() }
                    if !item.folder, random.chance(5), let other = model.values.first(where: { !$0.folder }) { item.contentID = other.storageID }
                    change.upserts.append(item)
                }
                // Nested new folders, sometimes past the depth limit.
                if random.chance(3) {
                    var parent = anyFolder()
                    for _ in 0..<random.int(100...140) {
                        let folder = LibraryItem(parent: parent, name: "deep", folder: true)
                        change.upserts.append(folder); parent = folder.id
                    }
                }
            case 2:
                for _ in 0..<random.int(1...3) { if let id = anyID(), var item = model[id] { item.name = random.pick(names); change.upserts.append(item) } }
            case 3, 4:
                for _ in 0..<random.int(1...3) { if let id = anyID(), var item = model[id] { item.parent = anyFolder(); change.upserts.append(item) } }
            case 5:
                if let id = anyID(), var item = model[id] { item.trashed = item.trashed == nil ? Date() : nil; change.upserts.append(item) }
            case 6:
                if let id = anyID() {
                    var doomed = [id]
                    if random.chance(85) {
                        var queue = [id]
                        while let current = queue.popLast() {
                            for child in model.values where child.parent == current { doomed.append(child.id); queue.append(child.id) }
                        }
                    }
                    change.removals = doomed
                }
            case 7:
                // Two items swap names in one folder.
                let siblings = Dictionary(grouping: model.values.filter { $0.trashed == nil }, by: \.parent).values.filter { $0.count >= 2 }
                if let group = siblings.randomElement(using: &random) {
                    var first = group[0], second = group[1]
                    swap(&first.name, &second.name)
                    change.upserts = [first, second]
                }
            case 8:
                if let id = anyID(), var item = model[id], !item.folder { item.contentID = random.chance(50) ? UUID() : model.values.first { !$0.folder && $0.id != id }?.storageID; change.upserts.append(item) }
            case 9:
                // Metadata-only changes must not perturb any structural index.
                if let id = anyID(), var item = model[id] {
                    item.annotation = ItemAnnotation(note: "description \(step)")
                    change.upserts.append(item)
                }
            default:
                // Deliberately malformed changes.
                if let id = anyID(), let item = model[id] {
                    if random.chance(50) { change.upserts = [item, item] } else { change.upserts = [item]; change.removals = [id] }
                } else { change.removals = [UUID()] }
            }
            if change.isEmpty { continue }
            // Expected verdict from the reference.
            var next = model
            var structural = Set(change.upserts.map(\.id)).count == change.upserts.count && Set(change.removals).count == change.removals.count
            for id in change.removals {
                if next.removeValue(forKey: id) == nil || change.upserts.contains(where: { $0.id == id }) { structural = false }
            }
            for item in change.upserts { if let old = model[item.id], old.folder != item.folder { structural = false }; next[item.id] = item }
            let expected = structural && referenceValid(next)
            var actual = true
            do { try inventory.check(change) } catch { actual = false }
            if actual != expected {
                mismatches += 1
                expect(false, "step \(step): check accepted=\(actual), reference=\(expected), change \(change.upserts.count)↑ \(change.removals.count)↓")
                if mismatches > 5 { break }
                continue
            }
            guard actual else { rejected += 1; continue }
            accepted += 1
            inventory.apply(change); model = next
            if model.count < 400 || step % 25 == 0 {
                if let problem = inventory.consistencyProblem() { expect(false, "step \(step): \(problem)"); break }
                expect(inventory.items == model, "step \(step): records differ")
                for item in model.values.prefix(50) { expect(inventory.isHidden(item.id) == referenceHidden(model, item.id), "step \(step): hidden flag of \(item.name)") }
            }
            if model.count > 600 {
                // Keep the model small: remove a random subtree.
                if let id = model.values.first(where: { $0.parent == nil })?.id {
                    var doomed = [id], queue = [id]
                    while let current = queue.popLast() { for child in model.values where child.parent == current { doomed.append(child.id); queue.append(child.id) } }
                    let trim = InventoryChange(removals: doomed)
                    if (try? inventory.check(trim)) != nil { inventory.apply(trim); for id in doomed { model.removeValue(forKey: id) } }
                }
            }
        }
        print("INVENTORY_FUZZ steps=\(steps) accepted=\(accepted) rejected=\(rejected) final=\(model.count)")
    }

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
            await expectError("old content cannot expose encrypted replacement", { ($0 as? FMError) == .conflict }) {
                _ = try await store.encryptedFileURL(for: editable.id, session: old, expectedStorage: editable.storageID)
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
        await expectError("name clash", { ($0 as? FMError) == .conflict }) { try await store.createFolder(name: "trips", parent: nil) }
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
        expect(rebuild?.rebuilt == true && rebuild?.recoveredFiles == 3, "rebuilt and recovered: \(String(describing: rebuild))")
        let rebuilt = (try? await second.allFiles()) ?? []
        let byName = Dictionary(rebuilt.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        expect(byName["top.txt"]?.parent == nil, "a file named in the journal returns to the top level: \(rebuilt.map(\.name))")
        expect(byName["inside.txt"] != nil && byName["Recovered File.txt"] != nil, "every file is back: \(rebuilt.map(\.name))")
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
        // Damage in the middle: the library opens in the last consistent state and says so.
        var damaged = original
        damaged[offsets[3] + 20] ^= 0x01
        try? damaged.write(to: journal)
        let middle = await reopen("middle damage")
        expect(middle?.records == states[3] && middle?.damaged == true, "middle damage stops at the last good record")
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
        _ = await ok("more changes") { try await compacting.createFolder(name: "Later", parent: nil) }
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
            let decoded = try InventoryCodec.decodeSnapshot(reader, maximum: VaultLedger.maximumSnapshot)
            expect(reference == bytes && decoded == items, "streamed snapshot matches canonical record encoding")
            print("STREAMED_SNAPSHOT records=\(items.count) bytes=\(reference.count) chunk=\(CryptoReader.chunkSize)")
        } catch { expect(false, "streamed snapshot: \(error)") }
    }

    // MARK: Store fuzz

    static func storeFuzz(_ base: URL, seed: UInt64, steps: Int) async {
        var random = Random(state: seed)
        let keys = MemoryDeviceKeyStore()
        let root = base.appendingPathComponent("Index", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let store = VaultStore(root: root, keys: keys)
        guard await ok("setup", { try await store.setup(passcode: "2468") }) != nil else { return }
        let names = ["a.txt", "A.TXT", "b", "Café", "café", "photo.jpg", "x (1).txt"]
        var errors = 0, reloads = 0
        var contentsByID: [UUID: Data] = [:]
        for step in 0..<steps {
            let all = Array(await records(store).values)
            let live = all.filter { $0.trashed == nil }
            let folders = live.filter(\.folder)
            func folder() -> UUID? { folders.isEmpty || random.chance(30) ? nil : folders.randomElement(using: &random)?.id }
            func some(_ list: [LibraryItem]) -> [UUID] { list.isEmpty ? [] : (0..<random.int(1...3)).compactMap { _ in list.randomElement(using: &random)?.id } }
            do {
                switch random.int(0...11) {
                case 0: _ = try await store.createFolder(name: random.pick(names), parent: folder(), uniquing: random.chance(50))
                case 1, 2:
                    let data = Data((0..<random.int(0...3000)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
                    let item = try await store.importData(data, name: random.pick(names), parent: folder(), uniquing: true)
                    contentsByID[item.id] = data
                case 3: if let id = some(live).first { try await store.rename(id, name: random.pick(names)) }
                case 4: _ = try await store.transfer(some(live), to: folder(), copy: false)
                case 5:
                    let copies = try await store.transfer(some(live), to: folder(), copy: true)
                    _ = copies
                case 6: try await store.moveToTrash(some(live))
                case 7: _ = try await store.restoreFromTrash(some(all.filter { $0.trashed != nil }))
                case 8: try await store.deletePermanently(some(all))
                case 9: _ = try await store.duplicate(some(live))
                case 10: if let id = some(live.filter { !$0.folder }).first { let start = Double(random.int(0...600)) / 4
                    let choice: ThumbnailChoice? = random.chance(20) ? nil : (random.chance(50) ? .still(at: start)
                        : ThumbnailChoice(mode: .live, start: start, end: start + Double(random.int(1...40)) / 4, frames: random.int(2...60), crop: ThumbnailCrop(x: 0, y: 0.2, width: 1, height: 0.5)))
                    try await store.setThumbnail(id, choice: choice) }
                default:
                    let before = await records(store)
                    await store.lock()
                    try await store.unlock(passcode: "2468")
                    reloads += 1
                    expect(await records(store) == before, "step \(step): reload changed the records")
                }
            } catch { errors += 1 }
            if step % 50 == 0 {
                // Every recorded file still decrypts to what was written.
                let current = await records(store)
                for (id, data) in contentsByID {
                    guard current[id] != nil else { contentsByID.removeValue(forKey: id); continue }
                    expect(await contents(store, id) == data, "step \(step): content of \(id)")
                }
                let orphans = try? await store.unreferencedData()
                expect(orphans?.files == 0, "step \(step): \(orphans?.files ?? -1) unreferenced blobs")
            }
        }
        await store.lock()
        print("STORE_FUZZ steps=\(steps) refused=\(errors) reloads=\(reloads)")
    }

    // MARK: Scale

    static func scaleChecks() {
        // Just under the 2,000,000-item limit, so one more item still fits.
        let folders = 2_000, perFolder = 998
        var items: [LibraryItem] = []; items.reserveCapacity(folders * (perFolder + 1))
        for f in 0..<folders {
            let folder = LibraryItem(name: "Folder \(f)", folder: true)
            items.append(folder)
            for i in 0..<perFolder { var file = LibraryItem(parent: folder.id, name: "IMG_\(i).HEIC", size: 3_000_000); file.thumbnail = i % 97 == 0 ? .still(at: 1) : nil; items.append(file) }
        }
        var clock = Date()
        func lap() -> Double { let now = Date(); defer { clock = now }; return now.timeIntervalSince(clock) }
        let encoded = InventoryCodec.encodeSnapshot(items, count: items.count)
        let encodeTime = lap()
        let decoded = try? InventoryCodec.decodeSnapshot(encoded)
        let decodeTime = lap()
        expect(decoded?.count == items.count, "2M decode")
        guard let inventory = try? Inventory(items, strictNames: false) else { expect(false, "2M inventory loads"); return }
        let loadTime = lap()
        // One poster change, one rename and one import in a folder with 999 siblings.
        var item = items[5]; item.thumbnail = .still(at: 2)
        let target = items[1]
        var renamed = target; renamed.name = "Renamed.HEIC"
        let added = LibraryItem(parent: items[0].id, name: "img_2.heic")   // clashes with IMG_2.HEIC (case-insensitive)
        let addedOK = LibraryItem(parent: items[0].id, name: "IMG_NEW.HEIC")
        _ = lap()
        do {
            try inventory.check(InventoryChange(upserts: [item])); inventory.apply(InventoryChange(upserts: [item]))
            try inventory.check(InventoryChange(upserts: [renamed])); inventory.apply(InventoryChange(upserts: [renamed]))
            expect((try? inventory.check(InventoryChange(upserts: [added]))) == nil, "clash detected at scale")
            try inventory.check(InventoryChange(upserts: [addedOK])); inventory.apply(InventoryChange(upserts: [addedOK]))
        } catch { expect(false, "changes at scale: \(error)") }
        let changeTime = lap()
        // Trash and restore a whole folder of 999 files.
        var folder = items[0]; folder.trashed = Date()
        try? inventory.check(InventoryChange(upserts: [folder])); inventory.apply(InventoryChange(upserts: [folder]))
        folder.trashed = nil
        try? inventory.check(InventoryChange(upserts: [folder])); inventory.apply(InventoryChange(upserts: [folder]))
        let trashTime = lap()
        expect(inventory.visibleCounts[items[0].id] == perFolder + 1, "counts after trash and restore")
        let change = InventoryCodec.encodeChange(InventoryChange(upserts: [item]))
        print(String(format: "SCALE items=%d snapshot=%.1f MB encode=%.2f s decode=%.2f s load=%.2f s 3 changes=%.1f ms trash+restore 1k=%.1f ms record=%d B",
                     items.count, Double(encoded.count) / 1_048_576, encodeTime, decodeTime, loadTime, changeTime * 1000, trashTime * 1000, change.count))
        expect(changeTime < 0.5, "single changes stay fast at 2M items (\(changeTime) s)")
    }
}

// MARK: Thumbnail cache

extension VaultChecks {
    /// The rendered-thumbnail cache: slots hold one variant, private ones are sealed under names
    /// that say nothing, another library cannot read them, forgetting and sweeping remove exactly
    /// what they should, clearing keeps the choices (they live in the records), and the trim keeps
    /// the cache under its limit. Then random writes, reads and forgets against a model.
    static func thumbnailStoreChecks(_ base: URL, seed: UInt64, steps: Int) async {
        let store = VaultStore(root: base.appendingPathComponent("Index", isDirectory: true), keys: MemoryDeviceKeyStore())
        guard await ok("thumbnail library setup", { try await store.setup(passcode: "1357") }) != nil,
              let sealer = await ok("thumbnail sealer", { try await store.thumbnailSealer() }) else { return }
        let cache = ThumbnailStore(root: base.appendingPathComponent("Thumbnails", isDirectory: true), limit: 1 << 40)
        let sealed = ThumbnailSpace.sealed(sealer), shared = ThumbnailSpace.shared
        let secret = Data("frame-bytes-of-a-private-video".utf8)
        let key = ThumbnailSlot(item: "7F1C4B4E-0000-0000-0000-000000000001", slot: "s512", variant: "variant-of-a-private-video")
        cache.write([secret, Data([1, 2, 3])], key: key, in: sealed)
        expect(cache.read(key, in: sealed) == [secret, Data([1, 2, 3])], "a sealed slot reads back")
        var other = key; other.variant = "v2"
        expect(cache.read(other, in: sealed) == nil, "another variant misses")
        let files = FileManager.default.enumerator(at: cache.root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        expect(files.allSatisfy { !$0.path.contains(key.item) && !$0.path.contains("s512") }, "private names say nothing: \(files.map(\.lastPathComponent))")
        for file in files where file.pathExtension == "thumb" {
            let raw = (try? Data(contentsOf: file)) ?? Data()
            expect(raw.range(of: secret) == nil && raw.range(of: Data(key.variant.utf8)) == nil, "private thumbnails are ciphertext")
        }
        // A file moved to another slot does not open there (the name is authenticated).
        let moved = cache.file(sealed, ThumbnailSlot(item: key.item, slot: "l256", variant: key.variant))
        try? FileManager.default.copyItem(at: cache.file(sealed, key), to: moved)
        expect(cache.read(ThumbnailSlot(item: key.item, slot: "l256", variant: key.variant), in: sealed) == nil, "a sealed file only opens in its own slot")
        _ = await ok("second library for thumbnails") { try await store.setSecondPasscode("2468") }
        await store.lock()
        if let second = await ok("second sealer", { try await store.unlock(passcode: "2468"); return try await store.thumbnailSealer() }) {
            expect(cache.read(key, in: .sealed(second)) == nil, "another library cannot read the thumbnails")
            expect(ThumbnailSpace.sealed(second).directory != sealed.directory, "libraries keep separate folders")
        }
        cache.write([Data("public".utf8)], key: key, in: shared)
        cache.forget(item: key.item, in: sealed)
        expect(cache.read(key, in: sealed) == nil && cache.read(key, in: shared) == [Data("public".utf8)], "forget removes one library's item only")
        cache.write([secret], key: key, in: sealed)
        var kept = key; kept.item = "kept"
        cache.write([secret], key: kept, in: sealed)
        cache.sweep(keeping: ["kept"], in: sealed)
        expect(cache.read(key, in: sealed) == nil && cache.read(kept, in: sealed) == [secret] && cache.read(key, in: shared) != nil, "sweep removes deleted items")
        // Trimming: the oldest files go first, down to three quarters of the limit.
        let now = Date()
        let plan = ThumbnailStore.trimmed([("a", 40, now.addingTimeInterval(-30)), ("b", 40, now.addingTimeInterval(-10)), ("c", 40, now)], limit: 100)
        expect(plan == ["a", "b"], "trim drops the oldest: \(plan)")
        expect(ThumbnailStore.trimmed([("a", 50, now), ("b", 50, now)], limit: 100).isEmpty, "within the limit nothing goes")
        expect(cache.size() > 0, "size counts the files")
        cache.clear()
        expect(cache.size() == 0 && cache.read(kept, in: sealed) == nil, "clear empties the cache")
        // Model-based fuzz.
        var random = Random(state: seed)
        var model: [String: (variant: String, parts: [Data])] = [:]
        let items = (0..<12).map { "item-\($0)" }, slots = ["s128", "s512", "l256"]
        for step in 0..<steps {
            let item = random.pick(items), slot = random.pick(slots)
            let name = (random.chance(50) ? "s|" : "p|") + item + "|" + slot
            let spaceOf: ThumbnailSpace = name.hasPrefix("s|") ? sealed : shared
            let variant = "v\(random.int(0...3))"
            switch random.int(0...9) {
            case 0...4:
                let parts = (0..<random.int(1...4)).map { _ in Data((0..<random.int(0...64)).map { _ in UInt8(random.int(0...255)) }) }
                cache.write(parts, key: ThumbnailSlot(item: item, slot: slot, variant: variant), in: spaceOf)
                model[name] = (variant, parts)
            case 5:
                cache.forget(item: item, in: spaceOf)
                for slot in slots { model[(name.hasPrefix("s|") ? "s|" : "p|") + item + "|" + slot] = nil }
            default:
                let read = cache.read(ThumbnailSlot(item: item, slot: slot, variant: variant), in: spaceOf)
                let expected = model[name].flatMap { $0.variant == variant ? $0.parts : nil }
                expect(read == expected, "thumbnail fuzz step \(step): \(name) \(variant)")
            }
        }
        cache.clear()
        print("THUMBNAIL_STORE done")
    }
}
