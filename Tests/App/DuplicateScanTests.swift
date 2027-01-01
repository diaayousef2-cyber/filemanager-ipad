import XCTest
import UIKit
import FileManagerCore
@testable import FileManager

@MainActor final class DuplicateScanTests: XCTestCase {
    func testRealScannerSeparatesExactFilesResizedPhotosAndTrimmedVideos() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root)
        await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        func half(_ side: CGFloat, brightTop: Bool) -> Data {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
            return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
                UIColor(white: 0.12, alpha: 1).setFill(); context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                UIColor(white: 0.85, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: brightTop ? 0 : side / 2, width: side, height: side / 2))
            }
        }
        let full = half(256, brightTop: true)
        for (name, bytes) in [("First.png", full), ("Same.png", full), ("Small.png", half(64, brightTop: true)), ("Upside down.png", half(256, brightTop: false))] {
            _ = try await model.publicStore.save(bytes, named: name, in: "Pictures")
        }
        for part in ["source", "excerpt"] {
            // Source: 24 s, 80×64. Excerpt: original seconds 6–12 transcoded to 60×48.
            let fixture = try XCTUnwrap(Bundle.main.url(forResource: "clip-duplicate-" + part, withExtension: "mp4", subdirectory: "WorkspaceMedia"))
            try FileManager.default.copyItem(at: fixture, to: model.publicStore.fileURL("Projects/" + part + ".mp4"))
        }
        let scan = DuplicateScan()
        await scan.start(model: model, similar: true).value
        XCTAssertNil(scan.problem); XCTAssertTrue(scan.completed); XCTAssertFalse(scan.running)
        let identical = Set(["First.png", "Same.png"])
        XCTAssertTrue(scan.matches.contains { $0.exact && $0.percent == 100 && Set($0.entries.map(\.name)) == identical })
        let similar = scan.matches.filter { !$0.exact }
        XCTAssertTrue(similar.contains { group in
            let names = Set(group.entries.map(\.name))
            return names.contains("Small.png") && !names.isDisjoint(with: identical) && group.percent > 85 && group.percent < 100
        })
        XCTAssertTrue(similar.contains { !$0.exact && Set($0.entries.map(\.name)) == ["source.mp4", "excerpt.mp4"] && $0.percent >= 65 })
        XCTAssertFalse(scan.matches.contains { $0.entries.contains { $0.name == "Upside down.png" } })
        await scan.start(model: model, similar: false).value
        XCTAssertTrue(scan.completed); XCTAssertTrue(scan.matches.allSatisfy(\.exact))
    }
    func testAutomaticSelectionKeepsNotesReferencedCoversAlbumsAndPictureQueues() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data("all have exactly the same bytes".utf8)
        let names = ["Plain", "Annotated", "Album", "Cover", "Queue", "Style artwork", "Music"]
        var refs: [String: PlaylistReference] = [:]
        for name in names {
            let path = try await model.publicStore.save(data, named: name + ".jpg", in: "Pictures")
            refs[name] = PlaylistReference(path: path, identity: PublicFileIdentity.read(try model.publicStore.fileURL(path)))
        }
        try await model.publicStore.setAnnotation(refs["Annotated"]!.path!, value: ItemAnnotation(note: "Keep my description"))
        _ = try await model.publicStore.createFolder("Favorite covers", in: "Projects")
        try await model.publicStore.setAnnotation("Projects/Favorite covers", value: ItemAnnotation(folderArtwork: AlbumCover(source: refs["Cover"]!)))
        var album = FileAlbum(name: "Referenced", entries: [refs["Album"]!])
        album.music = refs["Music"]
        album.shortcutStyles = [AlbumShortcutStyle(source: refs["Album"]!, artwork: AlbumCover(source: refs["Style artwork"]!))]
        try await model.publicPlaylists.save([album])
        let member = PictureGroupMember(source: refs["Album"]!, name: "Image", kind: "image", queue: [refs["Queue"]!])
        try await model.publicPictureGroups.save([PictureGroup(name: "Comparison", members: [member])])
        let scan = DuplicateScan(); await scan.start(model: model, similar: false).value
        XCTAssertNil(scan.problem); XCTAssertEqual(scan.matches.first?.entries.count, names.count)
        let selected = try await scan.extraPlainCopies(model: model)
        XCTAssertEqual(selected, [refs["Plain"]!.path!])
        _ = try await model.publicStore.createFolder("Added after scanning", in: "Projects")
        try await model.publicStore.setAnnotation("Projects/Added after scanning", value: ItemAnnotation(folderArtwork: AlbumCover(source: refs["Plain"]!)))
        let checkedAgain = try await scan.extraPlainCopies(model: model, refreshArtwork: true)
        XCTAssertTrue(checkedAgain.isEmpty)
    }

    func testOpenFileAndRememberedPlaybackAreKeptAndPublicScanCannotCrossIntoPrivate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["open", "remembered", "plain"] {
            _ = try await model.publicStore.save(Data("same bytes".utf8), named: name + ".mp4", in: "Documents")
        }
        let scan = DuplicateScan(); await scan.start(model: model, similar: false).value
        let entries = try XCTUnwrap(scan.matches.first).entries
        func item(_ name: String) throws -> ExplorerEntry { try XCTUnwrap(entries.first { $0.name == name + ".mp4" }) }
        let opened = try item("open"), saved = try item("remembered"), plain = try item("plain")
        model.opened = try await model.open(opened)
        ResumeCenter.shared.note(saved, position: 90, duration: 600)
        let automatic = try await scan.extraPlainCopies(model: model)
        XCTAssertEqual(automatic, [plain.id])
        await ResumeCenter.shared.waitForWrites()
        let epoch = model.epoch
        try await model.openTestVault()
        XCTAssertEqual(model.epoch, epoch)
        XCTAssertFalse(scan.belongs(to: model))
        do { _ = try await scan.extraPlainCopies(model: model); XCTFail("An old public result must not authorize private cleanup") }
        catch is CancellationError {}
        model.lock(); await model.pendingLock?.value
    }

    func testDamagedResumeBookIsKeptAsideAndNewPositionsAreSaved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Positions.json"), damaged = Data("incomplete".utf8)
        try damaged.write(to: url)
        let center = ResumeCenter(); center.configure(publicURL: url)
        // Its positions are lost either way: it is kept beside the new book, never written over.
        XCTAssertEqual(try center.duplicateProtectedKeys(privateLibrary: false), [])
        let entry = ExplorerEntry(id: "file.mp4", name: "file.mp4", kind: .video, size: 1, modified: .distantPast, publicPath: "file.mp4")
        center.note(entry, position: 90, duration: 600); center.flush(); await center.waitForWrites()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Positions.damaged.json")), damaged)
        XCTAssertEqual(try center.duplicateProtectedKeys(privateLibrary: false), ["file.mp4"])
        XCTAssertNotNil(ResumeBook.open(url)?.position(for: "file.mp4"))

        let vault = VaultStore(root: root.appendingPathComponent("Private"), keys: MemoryDeviceKeyStore())
        let session = try await vault.setupSession(passcode: "2468")
        var book = ResumeBook()
        _ = book.record(key: UUID().uuidString, name: "kept", position: 90, duration: 600, now: Date())
        try await vault.saveResumeBook(book)
        let sideFile = vault.root.appendingPathComponent("resume.dat")
        try damaged.write(to: sideFile)
        await center.openPrivate(vault: vault, session: session)
        XCTAssertEqual(try center.duplicateProtectedKeys(privateLibrary: true), [])
        XCTAssertNil(center.takePrivate().book)
        await vault.lock()
        XCTAssertEqual(try Data(contentsOf: sideFile), damaged)
    }

    func testRemovingExactDuplicatesPreservesOnlyVerifiedSuccessfulReceiptsWithoutRescanning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        for (file, bytes) in [("KeepA", "AAA"), ("CopyA", "AAA"), ("KeepB", "BBB"), ("CopyB", "BBB")] {
            _ = try await model.publicStore.save(Data(bytes.utf8), named: file + ".txt", in: "Documents")
        }
        let scan = DuplicateScan(); await scan.start(model: model, similar: false).value
        let all = scan.matches.flatMap(\.entries)
        let keptA = try XCTUnwrap(all.first { $0.name == "KeepA.txt" }), copyA = try XCTUnwrap(all.first { $0.name == "CopyA.txt" })
        let keptB = try XCTUnwrap(all.first { $0.name == "KeepB.txt" }), copyB = try XCTUnwrap(all.first { $0.name == "CopyB.txt" })
        let url = try model.publicStore.fileURL(keptA.id)
        let edit = try FileHandle(forWritingTo: url); try edit.write(contentsOf: Data("XYZ".utf8)); try edit.close()
        try FileManager.default.setAttributes([.modificationDate: keptA.modified], ofItemAtPath: url.path)
        let token = scan.scanID; var succeeded = Set<String>()
        let job = model.moveToTrash([copyA, copyB], verifyRevision: true, retaining: [copyA.id: keptA, copyB.id: keptB], scanStamps: scan.observations) { ids in
            succeeded = ids; scan.didMove(ids, from: token)
        }
        try await model.settled()
        XCTAssertEqual(succeeded, [copyB.id]); XCTAssertEqual(job.failures.map(\.name), [copyA.name])
        XCTAssertEqual(scan.scanID, token); XCTAssertTrue(scan.completed)
        XCTAssertEqual(Set(scan.matches.flatMap(\.entries).map(\.id)), [copyA.id, keptA.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try model.publicStore.fileURL(copyA.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try model.publicStore.fileURL(copyB.id).path))
    }
}
