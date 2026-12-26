import Foundation
import XCTest
@testable import FileManagerCore

final class TrashOwnershipTests: XCTestCase {
    func testReceiptLookalikesRoundTripAndRestoreNeverErasesAnExtraDocument() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Public"), trash = base.appendingPathComponent("Trash")
        let store = PublicStore(root: root, trash: trash)
        try await store.prepare()
        for name in [".record", ".RECORD", ".fm-trash-payload", ".user-note"] {
            let path = "Documents/" + name, original = Data(("owner:" + name).utf8)
            try original.write(to: store.fileURL(path))
            let ids = try await store.moveToTrash([path])
            let id = try XCTUnwrap(ids.first)
            let payload = try store.trashedURL(id), other = payload.deletingLastPathComponent().appendingPathComponent("Added later.txt")
            try Data([8, 7]).write(to: other)
            let entry = try store.trashEntry(id).entry
            XCTAssertEqual(entry.name, name)
            let restored = try await store.restoreFromTrash([id])
            XCTAssertEqual(restored, [path])
            XCTAssertEqual(try Data(contentsOf: store.fileURL(path)), original)
            XCTAssertEqual(try Data(contentsOf: other), Data([8, 7]))
            try fm.removeItem(at: store.fileURL(path))
        }
    }
    func testReplaceHiddenReceiptNameKeepsOldBytesAvailableInTrash() async throws {
        let fm = FileManager.default, base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let path = "Documents/.record", target = try store.fileURL(path), external = base.appendingPathComponent("replacement")
        try Data([1]).write(to: target); try Data([2]).write(to: external)
        let old = try XCTUnwrap(PublicFileIdentity.read(target))
        let result = try await store.replacePublication(external, at: path, expected: old)
        let id = try XCTUnwrap(result?.displacedTrash)
        XCTAssertEqual(try Data(contentsOf: store.trashedURL(id)), Data([1]))
        XCTAssertEqual(try store.trashEntry(id).entry.name, ".record")
        XCTAssertEqual(try Data(contentsOf: target), Data([2]))
    }
}
