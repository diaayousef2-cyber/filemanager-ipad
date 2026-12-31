// Rules, codecs and the in-memory inventory against naive models.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension VaultChecks {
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
                                                                                       crop: random.chance(50) ? nil : ThumbnailCrop(x: 0.25, y: 0, width: 0.5, height: 1), motion: LiveMotion(backAndForth: random.chance(50), speed: random.pick(LiveMotion.Speed.allCases)))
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

    // MARK: Repair

    /// Records from different moments, or pure nonsense, always make a valid inventory, and every
    /// file keeps exactly one record. Sound records stay exactly as they were.
    static func repairFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed), adjusted = 0
        for round in 0..<cases {
            var records: [UUID: LibraryItem] = [:], ids: [UUID] = []
            let names = ["a", "A", "Caf\u{E9}", "cafe\u{301}", "x.txt", "Recovered Folder"]
            for _ in 0..<random.int(0...30) {
                var item = LibraryItem(parent: random.chance(60) ? ids.randomElement(using: &random) : nil, name: random.pick(names), folder: random.chance(50))
                if random.chance(15) { item.trashed = Date(timeIntervalSinceReferenceDate: 1) }
                records[item.id] = item; ids.append(item.id)
            }
            let sound = (try? Inventory(records: records, strictNames: true)) != nil
            if sound {
                expect((try? Inventory.repaired(records)) == records, "round \(round): sound records are left alone")
            }
            for _ in 0..<random.int(1...6) {
                guard let id = ids.randomElement(using: &random), var item = records[id] else { continue }
                switch random.int(0...8) {
                case 0: records[id] = nil; continue
                case 1: item.parent = ids.randomElement(using: &random)
                case 2: item.parent = UUID()
                case 3: item.name = random.pick(["", "..", "a/b", "bad\u{7}name", String(repeating: "\u{E9}", count: 300), "end. "])
                case 4: item.size = random.pick([-5, 1 << 50])
                case 5: item.modified = Date(timeIntervalSinceReferenceDate: .nan)
                case 6: item.contentID = random.chance(50) ? ids.randomElement(using: &random) : UUID()
                case 7: item.trashed = Date(timeIntervalSinceReferenceDate: .infinity)
                default: // A long chain, sometimes closed into a ring.
                    var parent: UUID? = id
                    for _ in 0..<random.int(1...150) { let folder = LibraryItem(parent: parent, name: "deep", folder: true); records[folder.id] = folder; parent = folder.id }
                    if random.chance(50) { item.parent = parent }
                }
                records[id] = item
            }
            guard let repaired = try? Inventory.repaired(records) else { expect(false, "round \(round): repair refused"); continue }
            if repaired != records { adjusted += 1 }
            expect((try? Inventory(records: repaired, strictNames: true)) != nil, "round \(round): the repair is a valid inventory")
            let before = Set(records.values.filter { !$0.folder }.map(\.storageID)), after = repaired.values.filter { !$0.folder }.map(\.storageID)
            expect(after.count == before.count && Set(after) == before, "round \(round): every file keeps one record")
            expect(repaired.values.allSatisfy { records[$0.id] != nil || $0.name.hasPrefix("Recovered Folder") }, "round \(round): only missing folders are added")
        }
        print("REPAIR_FUZZ cases=\(cases) adjusted=\(adjusted)")
    }

    // MARK: Names and search

    /// The fast paths for plain text agree with the system's rules.
    static func matcherChecks(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let alphabet = Array("abAB12 .-_()[]{}zZ@`~^").map(String.init), accents = ["\u{E9}", "e\u{301}", "\u{DF}", "\u{130}", "\u{1F600}", "\u{732B}"]
        func text(_ limit: Int) -> String { (0..<random.int(0...limit)).map { _ in random.chance(4) ? random.pick(accents) : random.pick(alphabet) }.joined() }
        let neutral = Locale(identifier: "en_US_POSIX")
        for _ in 0..<cases {
            let name = text(24), query = random.chance(40) ? String(name.dropFirst(random.int(0...6)).prefix(random.int(1...5))) : text(3)
            let matcher = TextMatcher(query), trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            expect(matcher.isEmpty == trimmed.isEmpty, "emptiness of \(query)")
            expect(matcher.matches(name) == (!trimmed.isEmpty && name.localizedStandardContains(trimmed)), "search '\(query)' in '\(name)'")
            expect(FileNaming.key(name) == name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: neutral), "key of '\(name)'")
        }
        for size in [0, 1, 1_048_575, 1_048_576, 1_048_577, 5 << 20, (5 << 20) + 9, 1 << 40] as [UInt64] {
            expect(CryptoReader.plainSize(ofEncrypted: CryptoReader.encryptedLength(size)) == size, "plain size of \(size)")
        }
        print("NAMES_AND_SEARCH cases=\(cases)")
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
        do {
            let trash = InventoryChange(upserts: [folder]); try inventory.check(trash); inventory.apply(trash)
            folder.trashed = nil
            let restore = InventoryChange(upserts: [folder]); try inventory.check(restore); inventory.apply(restore)
        } catch { expect(false, "folder Trash/Restore at scale: \(error)"); return }
        let trashTime = lap()
        expect(inventory.visibleCounts[items[0].id] == perFolder + 1, "counts after trash and restore")
        let change = InventoryCodec.encodeChange(InventoryChange(upserts: [item]))
        print(String(format: "SCALE items=%d snapshot=%.1f MB encode=%.2f s decode=%.2f s load=%.2f s 3 changes=%.1f ms trash+restore 1k=%.1f ms record=%d B",
                     items.count, Double(encoded.count) / 1_048_576, encodeTime, decodeTime, loadTime, changeTime * 1000, trashTime * 1000, change.count))
        expect(changeTime < 0.5, "single changes stay fast at 2M items (\(changeTime) s)")
    }
}
