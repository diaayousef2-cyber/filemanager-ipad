import XCTest
@testable import FileManagerCore

final class PublicReplacementTests: XCTestCase {
    func testPublicDirectoryReplacementPreservesBytesAndMetadataIdentityInTrash() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let dst = try await store.createFolder("Folder", in: "Documents")
        let src = try await store.createFolder("Folder", in: "Pictures")
        let destURL = try store.fileURL(dst), sourceURL = try store.fileURL(src)
        try Data([17]).write(to: destURL.appendingPathComponent("old"))
        try Data([34]).write(to: sourceURL.appendingPathComponent("new"))
        let old = try XCTUnwrap(PublicFileIdentity.read(destURL))
        let replaced = try await store.replaceFile(sourceURL, at: dst, expected: old)
        let id = try XCTUnwrap(replaced), trash = try store.trashedURL(id)
        XCTAssertEqual(PublicFileIdentity.read(trash), old)
        XCTAssertEqual(try Data(contentsOf: trash.appendingPathComponent("old")), Data([17]))
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("new")), Data([34]))
        XCTAssertEqual(try Data(contentsOf: sourceURL.appendingPathComponent("new")), Data([34]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("old").path))
    }
}
