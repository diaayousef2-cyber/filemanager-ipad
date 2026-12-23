import XCTest
import Foundation
import CryptoKit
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

    func testStreamingInventoryDecodesAnnotationsAcrossChunkBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let items = (0..<310).map { index -> FileManagerCore.LibraryItem in
            var item = FileManagerCore.LibraryItem(name: "file-\(index).txt")
            item.annotation = ItemAnnotation(note: String(repeating: "x", count: 4096))
            return item
        }
        let ledger = try VaultLedger.create(in: root, master: key, items: items)
        let reader = try CryptoReader(url: ledger.snapshotURL, master: key, domain: VaultLedger.domain)
        defer { reader.revoke() }
        XCTAssertGreaterThan(reader.size, UInt64(CryptoReader.chunkSize))
        let canonical = InventoryCodec.encodeSnapshot(items, count: items.count)
        XCTAssertEqual(try reader.all(), canonical)
        var decoded: [FileManagerCore.LibraryItem] = []
        try InventoryCodec.decodeSnapshot(reader, maximum: VaultLedger.maximumSnapshot) { decoded.append($0) }
        XCTAssertEqual(decoded, items)
    }

    func testCrossingRetainsDescriptionLoopAndFolderArtwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let publicRoot = root.appendingPathComponent("Public")
        let publicStore = PublicStore(root: publicRoot, trash: root.appendingPathComponent("Trash"))
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore(), transferRoot: root.appendingPathComponent("Transfers"))
        try await vault.setup(passcode: "2468")
        try await publicStore.prepare()
        _ = try await publicStore.createFolder("Example", in: "")
        let clip = try await publicStore.save(Data("synthetic video".utf8), named: "clip.mp4", in: "Example")
        let original = ItemAnnotation(note: "description", alwaysLoop: ABLoop(start: 1, end: 2))
        try await publicStore.setAnnotation(clip, value: original)
        let identity = try XCTUnwrap(PublicFileIdentity.read(try publicStore.fileURL(clip)))
        let cover = AlbumCover(source: PlaylistReference(path: clip, identity: identity), thumbnail: .still(at: 1))
        try await publicStore.setAnnotation("Example", value: ItemAnnotation(note: "folder notes", folderArtwork: cover))
        let first = try await vault.planIntoVault(["Example"], publicRoot: publicRoot, parent: nil, copy: true, destination: "Private")
        let imported = try await vault.runCrossing(first, publicRoot: publicRoot, progress: {_ in })
        let folderID = try XCTUnwrap(imported.vaultItems.first)
        let folder = try await vault.item(folderID)
        let children = try await vault.list(parent: folderID)
        let item = try XCTUnwrap(children.first)
        XCTAssertEqual(item.annotation, original)
        XCTAssertEqual(folder.annotation?.folderArtwork?.source.item, item.id)
        let second = try await vault.planIntoPublic([folderID], folder: "", copy: true, destination: "Public")
        let exported = try await vault.runCrossing(second, publicRoot: publicRoot, progress: {_ in })
        let path = try XCTUnwrap(exported.publicPaths.first)
        let duplicate = path + "/clip.mp4"
        XCTAssertEqual(PublicStore.annotation(at: try publicStore.fileURL(duplicate)), original)
        let newFolder = PublicStore.annotation(at: try publicStore.fileURL(path))
        XCTAssertEqual(newFolder?.note, "folder notes")
        XCTAssertEqual(newFolder?.folderArtwork?.source.path, duplicate)
        XCTAssertEqual(try Data(contentsOf: publicStore.fileURL(duplicate)), Data("synthetic video".utf8))
    }

    func testPrivateFolderCopyRebindsArtworkFromSeparatelySelectedSibling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        let folder = try await vault.createFolder(name: "Folder", parent: nil)
        let photo = try await vault.importData(Data([0xFF, 0xD8, 0xFF, 0xD9]), name: "cover.jpg", parent: nil)
        let token = try await vault.metadataSession()
        let note = ItemAnnotation(note: "folder", folderArtwork: AlbumCover(source: PlaylistReference(item: photo.id)))
        try await vault.setAnnotation(folder.id, value: note, session: token)
        let copies = try await vault.transfer([folder.id, photo.id], to: nil, copy: true)
        let newFolder = try XCTUnwrap(copies.first { $0.folder })
        let newPhoto = try XCTUnwrap(copies.first { !$0.folder })
        XCTAssertEqual(newFolder.annotation?.folderArtwork?.source.item, newPhoto.id)
        XCTAssertNotEqual(newPhoto.id, photo.id)
        let original = try await vault.item(folder.id)
        XCTAssertEqual(original.annotation?.folderArtwork?.source.item, photo.id)
        await vault.lock()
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
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("annotations.dat").path))
        let ciphertext = try Data(contentsOf: root.appendingPathComponent(VaultLedger.journalName))
        XCTAssertNil(ciphertext.range(of: Data("nineteen pineapples".utf8)))
        try await vault.updateAnnotation(file.id, patch: .note("nineteen pineapples"), session: token)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(VaultLedger.journalName)), ciphertext, "No-op metadata does not append another record")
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
