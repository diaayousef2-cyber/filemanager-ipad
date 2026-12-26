import Foundation
import XCTest
@testable import FileManagerCore

final class SparseTrashTests: XCTestCase {
    func testIndexMatchesDirectTombstonesThroughMixedForestMutations() throws {
        var seed: UInt64 = 0xDE1E7ED
        func next(_ n: Int) -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1; return Int((seed >> 32) % UInt64(n)) }
        var rows: [FileManagerCore.LibraryItem] = [], folders: [UUID] = []
        for i in 0..<72 {
            let parent = !folders.isEmpty && next(5) != 0 ? folders[next(folders.count)] : nil
            var row = FileManagerCore.LibraryItem(parent: parent, name: "entry-\(i)", folder: i < 12)
            if next(4) == 0 { row.trashed = .distantPast }
            rows.append(row)
            if row.folder { folders.append(row.id) }
        }
        let inventory = try Inventory(rows, strictNames: true)
        func checkOracle() {
            let direct = Set(rows.lazy.filter { $0.trashed != nil }.map(\.id))
            XCTAssertEqual(inventory.directlyTrashed, direct)
        }
        checkOracle()
        for i in 0..<700 {
            let index = next(rows.count)
            var item = rows[index]
            switch next(5) {
            case 0 where !item.folder:
                let old = item
                item = .init(parent: old.parent, name: "replacement-\(i)")
                if next(2) == 0 { item.trashed = .distantPast }
                let change = InventoryChange(upserts: [item], removals: [old.id])
                try inventory.check(change); inventory.apply(change); rows[index] = item
            default:
                switch next(4) {
                case 0: item.modified = Date(timeIntervalSinceReferenceDate: Double(i))
                case 1: item.name = "renamed-\(i)"
                case 2 where !item.folder: item.parent = next(2) == 0 ? nil : folders[next(folders.count)]
                default: item.trashed = item.trashed == nil ? .distantPast : nil
                }
                let change = InventoryChange(upserts: [item])
                try inventory.check(change); inventory.apply(change); rows[index] = item
            }
            checkOracle()
        }
        XCTAssertNil(inventory.consistencyProblem())
    }

    func testPrivateBadgeNestedRestoreRelaunchAndRetention() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let parent = try await vault.createFolder(name: "folder", parent: nil, session: session)
        let child = try await vault.createText(name: "child", text: "kept until explicit purge", parent: parent.id, session: session)
        let sibling = try await vault.createText(name: "sibling", text: "only hidden by parent", parent: parent.id, session: session)
        try await vault.moveToTrash([child.id], session: session)
        try await vault.moveToTrash([parent.id], session: session)
        let count = try await vault.trashedCount(), deleted = try await vault.trashedItems()
        XCTAssertEqual(count, 2); XCTAssertEqual(Set(deleted.map(\.id)), [child.id, parent.id])
        await vault.lock()
        let reopened = try await vault.unlockSession(passcode: "2468")
        let kept = try await vault.purgeTrash(olderThan: .distantPast)
        XCTAssertEqual(kept, 0)
        _ = try await vault.restoreFromTrash([parent.id], session: reopened)
        let remaining = try await vault.trashedItems(), visible = try await vault.list(parent: parent.id)
        XCTAssertEqual(remaining.map(\.id), [child.id]); XCTAssertEqual(visible.map(\.id), [sibling.id])
        let purged = try await vault.purgeTrash(olderThan: .distantFuture)
        let none = try await vault.trashedCount(), survivor = try await vault.item(sibling.id)
        XCTAssertEqual(purged, 1); XCTAssertEqual(none, 0); XCTAssertEqual(survivor.id, sibling.id)
        try await vault.emptyTrash(session: reopened)
        await vault.lock()
    }
}
