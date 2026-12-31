// Random changes against what was written, and the thumbnail cache.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension VaultChecks {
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
