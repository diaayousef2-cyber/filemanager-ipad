// Timings of the private library at the size it is designed for. Not a check: run it with
// `python scripts/host-swift-check.py --only vault --bench` before and after a performance change.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum VaultBench {
    /// The best of `repeats` runs, in milliseconds.
    @discardableResult
    static func time(_ label: String, repeats: Int = 3, bytes: Int = 0, _ body: () async throws -> Void) async -> Double {
        var best = Double.infinity
        for _ in 0..<repeats {
            let start = DispatchTime.now().uptimeNanoseconds
            do { try await body() } catch { print("BENCH \(label): \(error)"); return .nan }
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        let rate = bytes > 0 ? String(format: "  %.0f MB/s", Double(bytes) / 1_048_576 / (best / 1000)) : ""
        print("BENCH " + label.padding(toLength: 46, withPad: " ", startingAt: 0) + String(format: "%9.2f ms", best) + rate)
        return best
    }

    /// `count` records: folders of 100 files, one folder with a tenth of everything, a few notes and posters.
    static func library(_ count: Int) -> [LibraryItem] {
        var items: [LibraryItem] = []; items.reserveCapacity(count)
        let big = LibraryItem(name: "Everything", folder: true)
        items.append(big)
        var folder = big.id
        for index in 1..<count {
            if index % 100 == 0 {
                let made = LibraryItem(name: "Folder \(index)", folder: true)
                items.append(made); folder = made.id; continue
            }
            var file = LibraryItem(parent: index % 10 == 1 ? big.id : folder, name: index % 50 == 7 ? "Fête \(index).jpg" : "IMG_\(index).HEIC", size: 3_000_000)
            if index % 97 == 0 { file.thumbnail = .still(at: 1) }
            if index % 211 == 0 { file.annotation = ItemAnnotation(note: "A note about number \(index)") }
            if index % 500 == 3 { file.trashed = Date() }
            items.append(file)
        }
        return items
    }

    static func run(_ base: URL) async {
        let fm = FileManager.default, count = 200_000
        print("BENCH LibraryItem is \(MemoryLayout<LibraryItem>.stride) bytes")
        do {
            // Inventory: unlock, list, search, change, compact.
            let root = base.appendingPathComponent("Library", isDirectory: true)
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            let store = VaultStore(root: root, keys: MemoryDeviceKeyStore())
            try await store.setup(passcode: "2468")
            await store.lock()
            guard let master = try VaultCatalog.read(root).open("2468") else { return }
            await time("two passcode derivations (unlock)") { try await store.unlock(passcode: "2468") }
            let items = library(count), big = items[0].id
            var ledger = try VaultLedger.create(in: root, master: master, items: items, replacing: true)
            await time("write a snapshot of 200k") { ledger = try VaultLedger.create(in: root, master: master, items: items, replacing: true) }
            await time("load 200k, empty journal") { _ = try VaultLedger.load(from: root, master: master) }
            await time("index 200k") { _ = try Inventory(items, strictNames: false) }
            for index in 0..<5_000 { var item = items[index * 7 + 1]; item.name = "Renamed \(index)"; try ledger.append(InventoryChange(upserts: [item])) }
            ledger.close()
            await time("load 200k, 5,000 changes") { _ = try VaultLedger.load(from: root, master: master) }
            await time("unlock 200k", repeats: 2) { try await store.unlock(passcode: "2468") }
            await time("first change in a folder of 20k", repeats: 1) { _ = try await store.createFolder(name: "New", parent: big) }
            var serial = 0
            await time("100 folders created there") { for _ in 0..<100 { serial += 1; _ = try await store.createFolder(name: "New \(serial)", parent: big) } }
            await time("list a folder of 20k") { _ = try await store.list(parent: big) }
            await time("all files") { _ = try await store.allFiles() }
            await time("search, plain text") { _ = try await store.search("img_19999") }
            await time("search, no match") { _ = try await store.search("nothing like this") }
            await time("search, accents") { _ = try await store.search("fêTe 1999") }
            let ids = try await store.allFiles().map(\.id)
            await time("locations of every file") { _ = try await store.locations(for: ids) }
            await time("trash and restore a folder of 20k") { try await store.moveToTrash([big]); _ = try await store.restoreFromTrash([big]) }
            await time("lock (compacts if due)", repeats: 1) { await store.lock() }

            // File data.
            let files = base.appendingPathComponent("Files", isDirectory: true)
            try fm.createDirectory(at: files, withIntermediateDirectories: true)
            let size = 384 * 1_048_576
            let block = Data((0..<CryptoReader.chunkSize).map { UInt8(truncatingIfNeeded: ($0 &* 73) ^ ($0 >> 8)) })
            let plain = files.appendingPathComponent("plain.bin"), key = SymmetricKey(size: .bits256), id = UUID()
            _ = fm.createFile(atPath: plain.path, contents: nil)
            let writer = try FileHandle(forWritingTo: plain)
            for _ in 0..<(size / block.count) { try writer.write(contentsOf: block) }
            try writer.close()
            let sealed = files.appendingPathComponent("sealed.dat")
            await time("encrypt a 384 MB file", bytes: size) { try? fm.removeItem(at: sealed); try CryptoReader.write(from: plain, to: sealed, master: key, id: id) }
            await time("decrypt in order", bytes: size) {
                let reader = try CryptoReader(url: sealed, master: key, expectedID: id)
                var offset: UInt64 = 0
                while offset < reader.size { offset += UInt64(try reader.read(offset: offset, count: CryptoReader.chunkSize).count) }
                reader.revoke()
            }
            await time("decrypt into a file", bytes: size) {
                let output = files.appendingPathComponent("opened.bin"); try? fm.removeItem(at: output)
                let reader = try CryptoReader(url: sealed, master: key, expectedID: id)
                try reader.decrypt(to: output); reader.revoke()
            }
            await time("decrypt 48 MB into memory", bytes: 48 * 1_048_576) {
                let part = files.appendingPathComponent("part.dat")
                if !fm.fileExists(atPath: part.path) { try CryptoReader.write(length: 48 * 1_048_576, to: part, master: key, id: id) { _, count in Data(block.prefix(count)) } }
                let reader = try CryptoReader(url: part, master: key); _ = try reader.all(); reader.revoke()
            }
            await time("1,000 random 32 KB reads") {
                let reader = try CryptoReader(url: sealed, master: key, expectedID: id)
                var random = Random(state: 7)
                for _ in 0..<1_000 { _ = try reader.read(offset: UInt64(random.int(0...size - 32_768)), count: 32_768) }
                reader.revoke()
            }
            await time("verified copy (backup)", bytes: size) {
                let copy = files.appendingPathComponent("copy.dat"); try? fm.removeItem(at: copy)
                try CryptoReader.verifiedCopy(from: sealed, to: copy, master: key, id: id)
            }

            // Imports and crossings through the store.
            let vault = VaultStore(root: base.appendingPathComponent("Small", isDirectory: true), keys: MemoryDeviceKeyStore())
            try await vault.setup(passcode: "2468")
            let sources = try (0..<400).map { index -> URL in
                let url = files.appendingPathComponent("small-\(index).bin"); try block.prefix(120_000).write(to: url); return url
            }
            var imported: [LibraryItem] = []
            await time("import 400 files of 120 KB", repeats: 1) { imported = try await vault.importFiles(sources, parent: nil).items }
            let drive = base.appendingPathComponent("Drive", isDirectory: true)
            try fm.createDirectory(at: drive, withIntermediateDirectories: true)
            await time("back up 400 files", repeats: 1) { _ = try await vault.backup(into: drive) }
            _ = try await vault.importData(Data(block.prefix(120_000)), name: "one more.bin", parent: nil)
            await time("bring that backup up to date (1 new file)", repeats: 1) {
                guard let earlier = try await vault.backupToUpdate(in: drive) else { throw FMError.invalidData }
                _ = try await vault.updateBackup(earlier)
            }
            await time("check every file", repeats: 1) { _ = try await vault.verifyFiles() }
            await time("copy them", repeats: 1) { _ = try await vault.duplicate(imported.map(\.id)) }
            await time("delete them for good", repeats: 1) { try await vault.deletePermanently(imported.map(\.id)) }
            let publicRoot = base.appendingPathComponent("Public", isDirectory: true)
            try fm.createDirectory(at: publicRoot, withIntermediateDirectories: true)
            try fm.copyItem(at: plain, to: publicRoot.appendingPathComponent("movie.bin"))
            await time("move 384 MB into the library", repeats: 1, bytes: size) {
                let crossing = try await vault.planIntoVault(["movie.bin"], publicRoot: publicRoot, parent: nil, copy: false, destination: "")
                imported = []
                for id in try await vault.runCrossing(crossing, publicRoot: publicRoot).vaultItems { imported.append(try await vault.item(id)) }
            }
            await time("move it back", repeats: 1, bytes: size) {
                let crossing = try await vault.planIntoPublic(imported.map(\.id), folder: "", copy: false, destination: "")
                _ = try await vault.runCrossing(crossing, publicRoot: publicRoot)
            }
            await vault.lock()
        } catch { print("BENCH failed: \(error)") }
    }
}
