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
        let replaced = try await store.replacePublication(sourceURL, at: dst, expected: old)?.displacedTrash
        let id = try XCTUnwrap(replaced), trash = try store.trashedURL(id)
        XCTAssertEqual(PublicFileIdentity.read(trash), old)
        XCTAssertEqual(try Data(contentsOf: trash.appendingPathComponent("old")), Data([17]))
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("new")), Data([34]))
        XCTAssertEqual(try Data(contentsOf: sourceURL.appendingPathComponent("new")), Data([34]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("old").path))
    }

    func testOwnedImportAndReplaceMoveExactPayloadButExternalSourceIsCopied() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let owned = base.appendingPathComponent("owned.bin"), external = base.appendingPathComponent("provider.bin")
        try Data([11]).write(to: owned); try Data([44]).write(to: external)
        let id = try XCTUnwrap(PublicFileIdentity.read(owned)), externalID = try XCTUnwrap(PublicFileIdentity.read(external))
        let path = try await store.importFile(owned, in: "Pictures", consumingCopy: id)
        XCTAssertEqual(PublicFileIdentity.read(try store.fileURL(path)), id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        let copied = try await store.importFile(external, in: "Pictures")
        XCTAssertEqual(PublicFileIdentity.read(external), externalID)
        XCTAssertNotEqual(PublicFileIdentity.read(try store.fileURL(copied)), externalID)
        try Data([22]).write(to: owned)
        let replacement = try XCTUnwrap(PublicFileIdentity.read(owned))
        let retired = try await store.replacePublication(owned, at: path, expected: id, consumingCopy: replacement)?.displacedTrash
        let trashURL = try store.trashedURL(XCTUnwrap(retired))
        XCTAssertEqual(PublicFileIdentity.read(trashURL), id)
        XCTAssertEqual(PublicFileIdentity.read(try store.fileURL(path)), replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        do { _ = try await store.importFile(try store.fileURL(path), in: "", consumingCopy: replacement); XCTFail("Live original was consumable") }
        catch { XCTAssertEqual(error as? FMError, .invalidPath) }
        XCTAssertEqual(try Data(contentsOf: store.fileURL(path)), Data([22]))
    }

    func testFolderReplacementCoverReferencesCopiedOriginalNotItsSource() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PublicStore(root: base.appendingPathComponent("Public"), trash: base.appendingPathComponent("Trash"))
        try await store.prepare()
        let src = try await store.createFolder("From", in: "Pictures"), dest = try await store.createFolder("To", in: "Documents")
        let image = try await store.save(Data([55]), named: "art.jpg", in: src)
        let oldCoverID = try XCTUnwrap(PublicFileIdentity.read(store.fileURL(image)))
        let cover = AlbumCover(source: .init(path: image, identity: oldCoverID), thumbnail: .still(at: 0))
        try await store.setAnnotation(src, value: ItemAnnotation(note: "keep me", folderArtwork: cover))
        let source = try store.fileURL(src), destination = try store.fileURL(dest)
        let previous = try XCTUnwrap(PublicFileIdentity.read(destination))
        _ = try await store.replacePublication(source, at: dest, expected: previous)?.displacedTrash
        XCTAssertEqual(PublicStore.annotation(at: source)?.folderArtwork, cover)
        let target = dest + "/art.jpg", newID = try XCTUnwrap(PublicFileIdentity.read(store.fileURL(target)))
        XCTAssertNotEqual(oldCoverID, newID)
        let note = try XCTUnwrap(PublicStore.annotation(at: destination))
        XCTAssertEqual(note.note, "keep me")
        XCTAssertEqual(note.folderArtwork?.source, .init(path: target, identity: newID))
        XCTAssertEqual(note.folderArtwork?.thumbnail, cover.thumbnail)
    }
}
