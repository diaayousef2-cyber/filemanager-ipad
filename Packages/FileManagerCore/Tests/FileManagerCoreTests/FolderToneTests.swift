import Foundation
import XCTest
@testable import FileManagerCore

/// The color of a folder goes where the folder goes.
final class FolderToneTests: XCTestCase {
    func testWhichToneCounts() {
        XCTAssertEqual(FolderTone.resolved(own: nil, library: nil), .slate)
        XCTAssertEqual(FolderTone.resolved(own: nil, library: .sage), .sage)
        XCTAssertEqual(FolderTone.resolved(own: "rose", library: .sage), .rose)
        XCTAssertEqual(FolderTone.resolved(own: "ultraviolet", library: .sage), .sage, "a tone of a later version")
    }
    func testStoredDataIsReadTolerantly() throws {
        func read(_ text: String) throws -> ItemAnnotation { try ItemAnnotation.decode(Data(text.utf8), privateMode: false) }
        XCTAssertEqual(try read(#"{"note":"old"}"#), ItemAnnotation(note: "old"))
        XCTAssertEqual(try read(#"{"note":"kept","folderTone":"ultraviolet"}"#).folderTone, "ultraviolet", "an unknown name is kept")
        for odd in [#"7"#, #"{"a":1}"#, #"null"#, #""""#, #""NOT A NAME""#] {
            XCTAssertEqual(try read(#"{"note":"kept","folderTone":\#(odd)}"#), ItemAnnotation(note: "kept"), odd)
        }
        // What cannot be read beside it does not take the color along.
        let half = ItemAnnotation.surviving(Data(#"{"folderTone":"sky","folderArtwork":{"source":5}}"#.utf8))
        XCTAssertEqual(half, ItemAnnotation(folderTone: "sky"))
        XCTAssertThrowsError(try ItemAnnotation(folderTone: "sky").validate(privateMode: true, kind: .image))
        XCTAssertThrowsError(try ItemAnnotation(folderTone: "SKY!").validate(privateMode: true, kind: .folder))
        XCTAssertNil(ItemAnnotationPatch.folderTone(nil).applying(to: ItemAnnotation(folderTone: "sky")))
        XCTAssertEqual(ItemAnnotationPatch.folderTone(nil).applying(to: ItemAnnotation(note: "n", folderTone: "sky")), ItemAnnotation(note: "n"))
        XCTAssertNil(try JSONDecoder().decode(LibraryLook.self, from: Data("{}".utf8)).folderTone)
    }

    func testPublicFolderKeepsItsToneThroughEverything() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicStore(root: root.appendingPathComponent("Public"), trash: root.appendingPathComponent("Trash"))
        try await store.prepare()
        var path = try await store.createFolder("Trip", in: "")
        try await store.setAnnotation(path, value: ItemAnnotation(note: "keep"))
        let first = try await store.setFolderTone(path, tone: "sage"), second = try await store.setFolderTone(path, tone: "rose")
        XCTAssertNil(first); XCTAssertEqual(second, "sage")
        func tone(_ path: String) throws -> String? { PublicStore.annotation(at: try store.fileURL(path))?.folderTone }
        path = try await store.rename(path, to: "Holiday")
        XCTAssertEqual(try tone(path), "rose")
        #if canImport(Darwin) // Foundation copies attributes only there.
        let copies = try await store.copyWithArtwork([(path, "")])
        XCTAssertEqual(try tone(XCTUnwrap(copies.first)), "rose")
        #endif
        let ids = try await store.moveToTrash([path])
        let deleted = try await store.trashedItems()
        XCTAssertEqual(deleted.first { $0.id == ids.first }?.folderTone, "rose")
        path = try await store.restorePublication(XCTUnwrap(ids.first)).path
        XCTAssertEqual(try tone(path), "rose"); XCTAssertEqual(PublicStore.annotation(at: try store.fileURL(path))?.note, "keep")
        let folders = try await store.folders(in: ""), found = try await store.searchFolders("Holi"), listed = try await store.list("")
        XCTAssertEqual(folders.first { $0.path == path }?.folderTone, "rose"); XCTAssertEqual(found.first { $0.path == path }?.folderTone, "rose")
        XCTAssertEqual(listed.first { $0.path == path }?.annotation?.folderTone, "rose")
        // Only files Files.app would show: no file of ours lies in the folder.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.fileURL(path).path), [])
        let last = try await store.setFolderTone(path, tone: nil)
        XCTAssertEqual(last, "rose"); XCTAssertNil(try tone(path))
    }

    func testPrivateFolderKeepsItsToneSealedAndInTheBackup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        let a = try await vault.createFolder(name: "A", parent: nil), b = try await vault.createFolder(name: "B", parent: a.id)
        let file = try await vault.createText(name: "t.txt", text: "t", parent: a.id)
        let before = try await vault.setFolderTones([a.id: "lagoon", b.id: "clay", file.id: "clay", UUID(): "clay"], session: session)
        XCTAssertEqual(before, [a.id: String?.none, b.id: String?.none], "files and folders that are gone are left out")
        let again = try await vault.setFolderTones([a.id: "lagoon"], session: session)
        XCTAssertTrue(again.isEmpty)
        try await vault.rename(a.id, name: "Renamed", session: session)
        let copy = try await vault.transfer([a.id], to: nil, copy: true)
        XCTAssertEqual(copy.first { $0.folder }?.annotation?.folderTone, "lagoon")
        try await vault.moveToTrash([a.id], session: session)
        let restored = try await vault.restoreFromTrash([a.id], session: session)
        XCTAssertEqual(restored.first?.annotation?.folderTone, "lagoon")

        var look = try await vault.look()
        XCTAssertEqual(look, LibraryLook(), "nothing stored is the standard")
        look.folderTone = "sand"
        try await vault.saveLook(look, session: session)
        let backups = root.appendingPathComponent("Backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let backup = try await vault.backup(into: backups, session: session)
        await vault.lock()
        do { _ = try await vault.look(); XCTFail("The look of a closed library was told") } catch {}
        // Nothing of it can be read from outside.
        for name in try FileManager.default.subpathsOfDirectory(atPath: vault.root.path) {
            guard let data = try? Data(contentsOf: vault.root.appendingPathComponent(name)) else { continue }
            for word in ["sand", "lagoon", "folderTone"] { XCTAssertNil(data.range(of: Data(word.utf8)), name) }
        }
        let fresh = VaultStore(root: root.appendingPathComponent("Fresh"), keys: MemoryDeviceKeyStore())
        _ = try await fresh.restoreSession(from: backup.folder.appendingPathComponent("Index"), passcode: "2468")
        let kept = try await fresh.look(), item = try await fresh.item(a.id)
        XCTAssertEqual(kept.folderTone, "sand"); XCTAssertEqual(item.annotation?.folderTone, "lagoon")
        await fresh.lock()
    }

    func testToneCrossesBetweenTheLibraries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let publicRoot = root.appendingPathComponent("Public")
        let store = PublicStore(root: publicRoot, trash: root.appendingPathComponent("Trash"))
        let vault = VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore(), transferRoot: root.appendingPathComponent("Transfers"))
        try await vault.setup(passcode: "2468"); try await store.prepare()
        let folder = try await store.createFolder("Colored", in: "")
        _ = try await store.save(Data("x".utf8), named: "x.txt", in: folder)
        _ = try await store.setFolderTone(folder, tone: "lavender")
        let inward = try await vault.runCrossing(vault.planIntoVault([folder], publicRoot: publicRoot, parent: nil, copy: true, destination: "Private"), publicRoot: publicRoot, progress: { _ in })
        let id = try XCTUnwrap(inward.vaultItems.first), item = try await vault.item(id)
        XCTAssertEqual(item.annotation?.folderTone, "lavender")
        let outward = try await vault.runCrossing(vault.planIntoPublic([id], folder: "", copy: true, destination: "Public"), publicRoot: publicRoot, progress: { _ in })
        XCTAssertEqual(PublicStore.annotation(at: try store.fileURL(XCTUnwrap(outward.publicPaths.first)))?.folderTone, "lavender")
        await vault.lock()
    }
}
