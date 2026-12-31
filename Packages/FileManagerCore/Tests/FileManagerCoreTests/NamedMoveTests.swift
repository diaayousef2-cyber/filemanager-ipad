import XCTest
import Foundation
@testable import FileManagerCore

final class NamedMoveTests: XCTestCase {
    func testKeepBothUndoRestoresOriginalNameWithoutOverwritingReoccupiedHome() throws {
        let home = LibraryItem(name: "Home", folder: true)
        let away = LibraryItem(name: "Away", folder: true)
        let original = LibraryItem(parent: home.id, name: "clip.mov")
        let neighbor = LibraryItem(parent: away.id, name: "clip.mov")
        for occupied in [false, true] {
            let inventory = try Inventory([home, away, original, neighbor], strictNames: true)
            func apply(_ moves: [VaultNamedMove]) throws -> [FileManagerCore.LibraryItem] {
                let plan = try VaultNamedMove.planned(moves, in: inventory)
                let change = InventoryChange(upserts: plan.edits)
                try inventory.check(change); inventory.apply(change)
                return plan.results
            }
            let move = VaultNamedMove(id: original.id, expected: .init(original), parent: away.id, name: original.name)
            let received = try XCTUnwrap(apply([move]).first)
            XCTAssertEqual(received.name, "clip (1).mov")
            var extra: FileManagerCore.LibraryItem?
            if occupied {
                let userFile = LibraryItem(parent: home.id, name: "clip.mov")
                let change = InventoryChange(upserts: [userFile]); try inventory.check(change); inventory.apply(change); extra = userFile
            }
            let undo = move.reversed(after: received)
            let restored = try XCTUnwrap(apply([undo]).first)
            XCTAssertEqual(restored.parent, home.id)
            XCTAssertEqual(restored.name, occupied ? "clip (1).mov" : "clip.mov")
            let redo = undo.reversed(after: restored)
            XCTAssertEqual(try apply([redo]).first?.name, "clip (1).mov")
            XCTAssertEqual(inventory[neighbor.id]?.name, "clip.mov")
            if let extra { XCTAssertEqual(inventory[extra.id]?.name, "clip.mov") }
            XCTAssertNil(inventory.consistencyProblem())
        }
    }

    func testBatchNameSwapAndStaleWitnessFailureAreAllOrNothing() throws {
        let a = LibraryItem(name: "A"), b = LibraryItem(name: "B"), c = LibraryItem(name: "C", folder: true)
        let inventory = try Inventory([a,b,c], strictNames: true)
        let first = VaultNamedMove(id: a.id, expected: .init(a), parent: nil, name: b.name)
        let second = VaultNamedMove(id: b.id, expected: .init(b), parent: nil, name: a.name)
        var changed = b; changed.contentID = UUID()
        let stale = VaultNamedMove(id: b.id, expected: .init(changed), parent: nil, name: a.name)
        XCTAssertThrowsError(try VaultNamedMove.planned([first,stale], in: inventory))
        XCTAssertEqual(inventory[a.id]?.name, "A"); XCTAssertEqual(inventory[b.id]?.name, "B")
        let plan = try VaultNamedMove.planned([first,second], in: inventory)
        let swap = InventoryChange(upserts: plan.edits); try inventory.check(swap); inventory.apply(swap)
        XCTAssertEqual(inventory[a.id]?.name, "B"); XCTAssertEqual(inventory[b.id]?.name, "A")
        let loop = try VaultNamedMove.planned([.init(id: c.id, expected: .init(c), parent: c.id, name: c.name)], in: inventory)
        XCTAssertThrowsError(try inventory.check(.init(upserts: loop.edits)))
        XCTAssertThrowsError(try VaultNamedMove.planned([first,first], in: inventory))
    }

    func testExactRenameRespectsStaleIdentityAndNameConflictWithoutInventingSuffixes() throws {
        let a = LibraryItem(name: "A"), b = LibraryItem(name: "B"), c = LibraryItem(name: "C")
        let inventory = try Inventory([a,b,c], strictNames: true)
        let first = VaultNamedMove(id: a.id, expected: .init(a), parent: nil, name: b.name)
        let second = VaultNamedMove(id: b.id, expected: .init(b), parent: nil, name: a.name)
        let occupied = VaultNamedMove(id: a.id, expected: .init(a), parent: nil, name: "c")
        XCTAssertThrowsError(try VaultNamedMove.planned([occupied], in: inventory, exactNames: true))
        XCTAssertThrowsError(try VaultNamedMove.planned([first], in: inventory, exactNames: true))
        let swap = try VaultNamedMove.planned([first, second], in: inventory, exactNames: true)
        let change = InventoryChange(upserts: swap.edits); try inventory.check(change); inventory.apply(change)
        XCTAssertEqual(inventory[a.id]?.name, "B")
        XCTAssertEqual(inventory[b.id]?.name, "A")
        XCTAssertThrowsError(try VaultNamedMove.planned([first, second], in: inventory, exactNames: true))
        let undo = Swift.zip([first, second], swap.results).map { $0.0.reversed(after: $0.1) }
        let back = try VaultNamedMove.planned(undo, in: inventory, exactNames: true)
        let returned = InventoryChange(upserts: back.edits); try inventory.check(returned); inventory.apply(returned)
        XCTAssertEqual(inventory[a.id]?.name, "A"); XCTAssertEqual(inventory[b.id]?.name, "B")
        XCTAssertEqual(inventory[c.id]?.name, "C")
        XCTAssertNil(inventory.consistencyProblem())
    }
}
