import XCTest
import Foundation
@testable import FileManagerCore

final class ItemAnnotationTests: XCTestCase {
    func testIndependentEditsAndRealmValidation() throws {
        let loop = ABLoop(start: 1, end: 2)
        let note = ItemAnnotationPatch.note("searchable description").applying(to: nil)
        let combined = try XCTUnwrap(ItemAnnotationPatch.alwaysLoop(loop).applying(to: note))
        XCTAssertEqual(combined.note, "searchable description")
        XCTAssertEqual(combined.alwaysLoop, loop)
        XCTAssertEqual(try ItemAnnotation.decode(combined.encoded(privateMode: true, kind: .video), privateMode: true), combined)
        XCTAssertThrowsError(try combined.validate(privateMode: true, kind: .folder))
        XCTAssertFalse(ABLoop(start: .infinity, end: 3).persistable)
        XCTAssertFalse(ABLoop(start: 1, end: 1.1).persistable)
        XCTAssertNil(ItemAnnotationPatch.note(nil).applying(to: note))
        let privateCover = AlbumCover(source: .init(item: UUID()))
        let publicCover = AlbumCover(source: .init(path: "Photos/photo.jpg"))
        XCTAssertThrowsError(try ItemAnnotation(folderArtwork: privateCover).validate(privateMode: false, kind: .folder))
        XCTAssertThrowsError(try ItemAnnotation(folderArtwork: publicCover).validate(privateMode: true, kind: .folder))
        try ItemAnnotation(folderArtwork: privateCover).validate(privateMode: true, kind: .folder)
        XCTAssertThrowsError(try ItemAnnotation(note: String(repeating: "🗂", count: 1025)).validate(privateMode: true))
    }

    func testAlbumLoopIsIndependentOfOriginal() throws {
        let ref = PlaylistReference(item: UUID())
        var album = FileAlbum(name: "Clips")
        album.add([ref])
        var presentation = AlbumShortcutStyle(source: ref)
        presentation.alwaysLoop = ABLoop(start: 1, end: 3)
        album.setStyle(presentation)
        XCTAssertEqual(album.style(for: ref)?.alwaysLoop, presentation.alwaysLoop)
        let decoded = try JSONDecoder().decode(FileAlbum.self, from: JSONEncoder().encode(album))
        XCTAssertEqual(decoded.style(for: ref)?.alwaysLoop, presentation.alwaysLoop)
        presentation.alwaysLoop = nil; album.setStyle(presentation)
        XCTAssertNil(album.style(for: ref))
    }

    func testEncryptedNotesSurviveLockAndSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let file = try await vault.createText(name: "unrelated.txt", text: "original", parent: nil)
        let token = try await vault.metadataSession()
        try await vault.updateAnnotation(file.id, patch: .note("nineteen pineapples"), session: token)
        let matches = try await vault.search("pineapples")
        XCTAssertEqual(matches.map(\.id), [file.id])
        let ciphertext = try Data(contentsOf: root.appendingPathComponent("annotations.dat"))
        XCTAssertNil(ciphertext.range(of: Data("nineteen pineapples".utf8)))
        await vault.lock()
        try await vault.unlock(passcode: "2468")
        let loaded = try await vault.itemAnnotations(for: [file.id])
        XCTAssertEqual(loaded[file.id]?.note, "nineteen pineapples")
        do {
            try await vault.updateAnnotation(file.id, patch: .note(nil), session: token)
            XCTFail("Accepted a stale session token")
        } catch {}
        let fresh = try await vault.metadataSession()
        try await vault.updateAnnotation(file.id, patch: .note(nil), session: fresh)
        let cleared = try await vault.itemAnnotations(for: [file.id])
        XCTAssertTrue(cleared.isEmpty)
        await vault.lock()
    }
}
