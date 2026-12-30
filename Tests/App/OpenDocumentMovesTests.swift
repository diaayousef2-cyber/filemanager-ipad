import XCTest
@testable import FileManager
import FileManagerCore

/// Independent cross-window regressions; generated files and in-memory test keys only.
@MainActor final class OpenDocumentMovesTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = Foundation.FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws {
        PrivacyShield.shared.hide()
        try? Foundation.FileManager.default.removeItem(at: root)
    }

    func testReplacingPublicDocumentRescuesOldEditorAndKeepsNewOccupantOpen() async throws {
        let a = AppModel.testing(root), oldWindow = AppModel(center: a.center)
        await a.start(); await oldWindow.start()
        let old = try await a.publicStore.savePublication(Data("first".utf8), named: "note.txt", in: "Documents")
        let incoming = try await a.publicStore.savePublication(Data("second".utf8), named: "note.txt", in: "Downloads")
        func entry(_ receipt: PublicPublication) -> ExplorerEntry {
            ExplorerEntry(id: receipt.path, name: "note.txt", kind: .text, size: 6,
                          modified: Date(), publicPath: receipt.path, publicIdentity: receipt.identity)
        }
        oldWindow.presentPreview(try await oldWindow.open(entry(old))); oldWindow.previewWorkspace.note = "old editor's draft"
        let job = FileJob(title: "Replace", symbol: "folder", privateLibrary: false, weight: .light)
        let ledger = UndoLedger(a, "Move")
        let done = try await a.movePublic([incoming.path], to: "Documents", replacing: [incoming.path: .publicItem(path: old.path, id: old.identity)],
                                          identities: [incoming.path: incoming.identity], ledger: ledger, job: job)
        XCTAssertEqual(done[incoming.path], old.path)
        XCTAssertNil(oldWindow.opened)
        await a.center.rescues?.value
        let current = try a.publicStore.fileURL(old.path), rescued = try a.publicStore.fileURL("Documents/Recovered note.txt")
        XCTAssertEqual(try String(contentsOf: rescued, encoding: .utf8), "old editor's draft")
        XCTAssertEqual(try String(contentsOf: current, encoding: .utf8), "second")
        var fresh = entry(old); fresh.publicIdentity = try XCTUnwrap(PublicFileIdentity.read(current))
        oldWindow.presentPreview(try await oldWindow.open(fresh)); oldWindow.previewWorkspace.note = "new editor's draft"
        a.retirePublicOpenItems([old.path]) // A delayed/duplicate removal or stale notification.
        a.folderOrder.enqueue(folder: "Documents", keys: ["other.txt", "note.txt"], vault: nil, session: nil)
        try await a.retirePublicReferences(for: [old.path])
        let ranks = try await a.folderOrder.ranks(folder: "Documents", entries: [fresh], vault: nil)
        XCTAssertEqual(ranks[fresh.id], 1)
        XCTAssertEqual(oldWindow.opened?.entry.publicIdentity, fresh.publicIdentity)
        XCTAssertEqual(oldWindow.previewWorkspace.note, "new editor's draft")
        XCTAssertEqual(try String(contentsOf: rescued, encoding: .utf8), "old editor's draft")
    }

    func testMovingPrivateTreeIntoPublicKeepsExportAndRescuesOtherWindowsChildDraft() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start(); try await a.openTestVault()
        let session = try XCTUnwrap(a.privateAlbumSession)
        b.arrival = .asked(AwaitedWindow(request: .place(ExplorerLocation(destination: .files, breadcrumbs: [])), asker: a, session: session))
        await b.arrive()
        let folder = try await a.vault.createFolder(name: "Taken out", parent: nil, session: session)
        let child = try await a.vault.createText(name: "note.txt", text: "committed bytes", parent: folder.id)
        b.presentPreview(try await b.open(AppModel.entry(child))); b.previewWorkspace.note = "unsaved after export began"
        a.startCrossing([AppModel.entry(folder)], to: .publicFolder("Documents"), copy: false, destination: "Documents")
        try await a.settled(); await a.center.rescues?.value
        let exported = try a.publicStore.fileURL("Documents/Taken out/note.txt")
        XCTAssertEqual(try String(contentsOf: exported, encoding: .utf8), "committed bytes")
        XCTAssertNil(b.opened)
        let files = try await a.vault.allFiles()
        XCTAssertFalse(files.contains { $0.id == child.id })
        let rescued = try XCTUnwrap(files.first { $0.name == "Recovered note.txt" })
        let reader = try await a.vault.reader(for: rescued.id, session: session)
        let bytes = try reader.all(limit: 1024)
        await a.vault.release(reader)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "unsaved after export began")
        a.lock(); await a.pendingLock?.value
    }

    func testDelayedTrashNotificationDoesNotCloseAnAlreadyRestoredPrivateUUID() async throws {
        let a = AppModel.testing(root)
        await a.start(); try await a.openTestVault()
        let session = try XCTUnwrap(a.privateAlbumSession)
        let original = try await a.vault.createText(name: "same.txt", text: "on disk", parent: nil)
        try await a.vault.moveToTrash([original.id], session: session)
        let restored = try await a.vault.restoreFromTrash([original.id], session: session)
        let file = try XCTUnwrap(restored.first)
        a.presentPreview(try await a.open(AppModel.entry(file))); a.previewWorkspace.note = "edited after restoration"
        await a.retirePrivateOpenItems([original.id], session: session)
        XCTAssertEqual(a.opened?.entry.vaultID, file.id)
        XCTAssertEqual(a.previewWorkspace.note, "edited after restoration")
        a.closePreview(); a.lock(); await a.pendingLock?.value
    }
}
