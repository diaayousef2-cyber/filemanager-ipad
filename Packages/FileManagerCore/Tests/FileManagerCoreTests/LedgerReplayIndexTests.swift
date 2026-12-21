import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import FileManagerCore

final class LedgerReplayIndexTests: XCTestCase {
    private func fixture(_ body: (URL, SymmetricKey) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root, SymmetricKey(size: .bits256))
    }

    func testSeededMixedBatchesAgreeWithMapAndNeverRewriteReadOnlySources() throws {
        try fixture { root, key in
            var pool = (0..<384).map { FileManagerCore.LibraryItem(name: "file-\($0).png", size: Int64($0)) }
            let base = Array(pool.prefix(192))
            let ledger = try VaultLedger.create(in: root, master: key, items: base)
            var expected = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0) })
            var state: UInt64 = 0x57A7_1D5
            func random(_ count: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return Int((state >> 32) % UInt64(count))
            }
            for turn in 1...32 {
                var change = InventoryChange()
                for _ in 0..<48 {
                    let i = random(pool.count), id = pool[i].id
                    if random(4) == 0, expected[id] != nil {
                        change.removals.append(id)
                    } else {
                        // Duplicate upserts are last-write-wins. Delete then
                        // reinsert an identity in a batch is supported too.
                        pool[i].name = "edit-\(turn)-\(random(400)).png"
                        pool[i].size += 1
                        change.upserts.append(pool[i])
                    }
                }
                if let first = change.removals.first { change.removals.append(first) }
                for id in change.removals { expected.removeValue(forKey: id) }
                for row in change.upserts { expected[row.id] = row }
                try ledger.append(change)
                guard turn % 8 == 0 else { continue }
                let snapshot = try FileSystemSupport.Stamp(ledger.snapshotURL), journal = try FileSystemSupport.Stamp(ledger.journalURL)
                let loaded = try VaultLedger.load(from: root, master: key, readOnly: true)
                XCTAssertFalse(loaded.damaged || loaded.rebuilt || loaded.repaired)
                XCTAssertEqual(loaded.ledger.records, UInt64(turn))
                XCTAssertEqual(loaded.items.count, expected.count)
                XCTAssertEqual(Dictionary(loaded.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), expected)
                XCTAssertEqual(try FileSystemSupport.Stamp(ledger.snapshotURL), snapshot)
                XCTAssertEqual(try FileSystemSupport.Stamp(ledger.journalURL), journal)
            }
        }
    }

    func testInvalidRemovalBatchCannotPublishItsPrefixOrItsUpserts() throws {
        try fixture { root, key in
            let a = FileManagerCore.LibraryItem(name: "a"), b = FileManagerCore.LibraryItem(name: "b"), c = FileManagerCore.LibraryItem(name: "c")
            let ledger = try VaultLedger.create(in: root, master: key, items: [a, b])
            try ledger.append(.init(upserts: [c]))
            try ledger.append(.init(upserts: [.init(name: "unapplied")], removals: [a.id, UUID()]))
            let snapshot = try FileSystemSupport.Stamp(ledger.snapshotURL), journal = try FileSystemSupport.Stamp(ledger.journalURL)
            let read = try VaultLedger.load(from: root, master: key, readOnly: true)
            XCTAssertTrue(read.damaged)
            XCTAssertEqual(read.ledger.records, 1)
            XCTAssertEqual(Set(read.items), [a, b, c])
            XCTAssertEqual(try FileSystemSupport.Stamp(ledger.snapshotURL), snapshot)
            XCTAssertEqual(try FileSystemSupport.Stamp(ledger.journalURL), journal)
        }
    }

    func testLaterJournalRemovalAlsoDropsItemFromSurvivingPreviousSnapshot() throws {
        try fixture { root, key in
            let kept = FileManagerCore.LibraryItem(name: "keep"), dropped = FileManagerCore.LibraryItem(name: "drop")
            let ledger = try VaultLedger.create(in: root, master: key, items: [kept, dropped])
            try ledger.compact([kept, dropped], count: 2)
            var hint = kept; hint.name = "newer name"
            try ledger.append(.init(upserts: [hint], removals: [dropped.id]))
            // Only the earlier snapshot survived; its generation is older
            // than the useful naming and deletion records in the journal.
            try FileManager.default.removeItem(at: ledger.snapshotURL)
            let read = try VaultLedger.load(from: root, master: key, readOnly: true)
            XCTAssertTrue(read.rebuilt)
            XCTAssertEqual(read.items, [kept])
            XCTAssertEqual(read.hints[kept.storageID], hint)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.snapshotURL.path))
        }
    }
}
