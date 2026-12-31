import Foundation
import XCTest
@testable import FileManagerCore

final class PublicPublicationTests: XCTestCase {
    func testMoveCopyAndSwapReturnThePublishedIdentityForFilesAndDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicStore(root: root.appendingPathComponent("Public"), trash: root.appendingPathComponent("Trash"))
        try await store.prepare()
        for directory in [false, true] {
            let name = directory ? "Folder" : "File.txt"
            let path: String
            if directory { path = try await store.createFolder(name, in: "Documents") }
            else { path = try await store.save(Data([17]), named: name, in: "Documents") }
            let before = try XCTUnwrap(PublicFileIdentity.read(store.fileURL(path)))
            let copy = try await store.transferPublication(path, to: "Projects", copy: true, expectedIdentity: before)
            XCTAssertEqual(PublicFileIdentity.read(try store.fileURL(copy.path)), copy.identity)
            XCTAssertNotEqual(copy.identity, before); XCTAssertNil(copy.displacedTrash)
            let moved = try await store.transferPublication(path, to: "Pictures", copy: false, expectedIdentity: before)
            XCTAssertEqual(moved.identity, before)
            let exchanged = try await store.replacePublication(store.fileURL(moved.path), at: copy.path, expected: copy.identity, sourceIdentity: moved.identity, moving: true)
            let swap = try XCTUnwrap(exchanged), retired = try XCTUnwrap(swap.displacedTrash)
            XCTAssertEqual(swap.path, copy.path); XCTAssertEqual(swap.identity, before)
            XCTAssertEqual(PublicFileIdentity.read(try store.fileURL(swap.path)), before)
            XCTAssertEqual(PublicFileIdentity.read(try store.trashedURL(retired)), copy.identity)
        }
    }
}
