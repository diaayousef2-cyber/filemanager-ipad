import CryptoKit
import Foundation
import XCTest
@testable import FileManagerCore

final class LedgerSnapshotFastPathTests: XCTestCase {
    private func byID(_ items: [FileManagerCore.LibraryItem]) -> [UUID: FileManagerCore.LibraryItem] { Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }) }
    func testCleanJournalReusesOrderedSnapshotAndDoesNotRewriteIt() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let items = (0..<1024).map { FileManagerCore.LibraryItem(name: "item-\($0)") }
        let created = try VaultLedger.create(in: root, master: key, items: items)
        let snapshot = try FileSystemSupport.Stamp(created.snapshotURL), journal = try FileSystemSupport.Stamp(created.journalURL)
        XCTAssertEqual(journal.length, UInt64(VaultLedger.headerLength))
        for _ in 0..<2 {
            let clean = try VaultLedger.load(from: root, master: key)
            XCTAssertEqual(clean.items, byID(items))
            XCTAssertFalse(clean.damaged || clean.rebuilt || clean.repaired)
            XCTAssertTrue(clean.hints.isEmpty)
            XCTAssertNoThrow(try clean.ledger.checkFiles())
            XCTAssertEqual(clean.ledger.records, 0)
            XCTAssertEqual(try FileSystemSupport.Stamp(created.snapshotURL), snapshot)
            XCTAssertEqual(try FileSystemSupport.Stamp(created.journalURL), journal)
        }
        let reopened = try VaultLedger.load(from: root, master: key)
        var edited = items[17]; edited.name = "renamed"
        try reopened.ledger.append(.init(upserts: [edited], removals: [items[1].id]))
        let withEdit = try VaultLedger.load(from: root, master: key)
        XCTAssertEqual(withEdit.ledger.records, 1)
        XCTAssertEqual(withEdit.items[edited.id], edited)
        XCTAssertNil(withEdit.items[items[1].id])
        XCTAssertFalse(withEdit.damaged || withEdit.rebuilt || withEdit.repaired)
    }

    func testWrongJournalIDAndCrashTailAreNeverConsideredClean() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let items = [FileManagerCore.LibraryItem(name: "kept")]
        let created = try VaultLedger.create(in: root, master: key, items: items)
        let header = try Data(contentsOf: created.journalURL)
        for bytes in [header + Data([1, 2]), VaultLedger.journalHeader(UUID())] {
            try bytes.write(to: created.journalURL)
            let read = try VaultLedger.load(from: root, master: key)
            XCTAssertEqual(read.items, byID(items))
            XCTAssertTrue(read.repaired)
            XCTAssertEqual(try Data(contentsOf: created.journalURL), bytes)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), [VaultLedger.snapshotName, VaultLedger.journalName].sorted())
        }
    }
}
