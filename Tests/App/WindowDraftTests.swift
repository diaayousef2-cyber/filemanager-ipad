import XCTest
@testable import FileManager
import FileManagerCore

/// Only throwaway stores and a local about: page. No user files, keychain entries or network traffic.
@MainActor final class WindowDraftTests: XCTestCase {
    private var root: URL!
    private var recovery: URL { root.appendingPathComponent("System Resources/Unsaved Text.json") }
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? FileManager.default.removeItem(at: root) }

    func testUnreadableRecoverySurvivesActivationAndCanBeRetried() async throws {
        let model = AppModel.testing(root), broken = Data("{".utf8)
        try broken.write(to: recovery)
        await model.start()
        await model.becomeActive()
        model.center.forgetUnsavedTexts()
        await model.center.unsavedSave?.value
        XCTAssertEqual(try Data(contentsOf: recovery), broken)
        XCTAssertFalse(model.center.unsavedRead)
        try UnsavedTexts(texts: [.init(path: "Documents/note.txt", text: "my draft")]).write(recovery)
        await model.center.readUnsavedTexts()
        await model.center.rescues?.value
        await model.center.unsavedSave?.value
        let output = try model.publicStore.fileURL("Documents/Recovered note.txt")
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "my draft")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recovery.path))
    }

    func testFailedPublicationRetainsBothVariantsThroughForegroundAndRelaunch() async throws {
        let first = AppModel.testing(root), fm = FileManager.default
        try await first.publicStore.prepare()
        let record = UnsavedTexts(texts: [.init(path: "Gone/n.txt", text: "window A"), .init(path: "Gone/n.txt", text: "window B")])
        try record.write(recovery)
        let fallback = first.center.documents.appendingPathComponent("Downloads")
        try fm.removeItem(at: fallback)
        try Data([1]).write(to: fallback) // Parent vanished; fallback is now a file instead of a directory.
        await first.center.readUnsavedTexts()
        await first.center.rescues?.value
        first.center.forgetUnsavedTexts()
        await first.center.unsavedSave?.value
        XCTAssertEqual(try UnsavedTexts.load(recovery), record, "a failed rescue is not an acknowledgment")
        try fm.removeItem(at: fallback)
        let second = AppModel.testing(root)
        await second.start()
        await second.center.rescues?.value
        await second.center.unsavedSave?.value
        let copies = try fm.contentsOfDirectory(at: fallback, includingPropertiesForKeys: nil).filter { $0.pathExtension == "txt" }
        let notes = try copies.map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(notes.sorted(), ["window A", "window B"])
        XCTAssertFalse(fm.fileExists(atPath: recovery.path))
    }

    func testDecryptedButUnknownWorkspaceIsNotAcknowledged() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        let unknown = try await model.vault.sealWorkspace(Data("{".utf8))
        model.lock(); await model.pendingLock?.value
        model.center.sealedWorkspaces.append(unknown)
        model.center.sealedTexts.append(unknown)
        model.center.forgetUnsavedTexts(); await model.center.unsavedSave?.value
        try await model.unlock("2468")
        await model.center.unsavedSave?.value
        XCTAssertTrue(model.center.sealedWorkspaces.contains(unknown))
        XCTAssertTrue(try XCTUnwrap(UnsavedTexts.load(recovery)).sealed.contains(unknown))
        model.lock(); await model.pendingLock?.value
    }

    func testOpeningAnotherDocumentDoesNotEraseTheCurrentDraftBeforeItIsReplaced() async throws {
        let model = AppModel.testing(root)
        await model.start()
        let first = try await model.publicStore.savePublication(Data("old".utf8), named: "first.txt", in: "Documents")
        let next = try await model.publicStore.savePublication(Data("next".utf8), named: "next.txt", in: "Documents")
        let a = ExplorerEntry(id: first.path, name: "first.txt", kind: .text, size: 3, modified: Date(), publicPath: first.path, publicIdentity: first.identity)
        let b = ExplorerEntry(id: next.path, name: "next.txt", kind: .text, size: 4, modified: Date(), publicPath: next.path, publicIdentity: next.identity)
        model.presentPreview(try await model.open(a))
        model.previewWorkspace.note = "not yet saved"
        var stale = b; stale.publicIdentity = first.identity
        model.openInPlace(stale) { _ in XCTFail("source was replaced") }
        XCTAssertEqual(model.previewWorkspace.note, "not yet saved")
        try await model.settled()
        XCTAssertEqual(model.previewWorkspace.note, "not yet saved")
        let opened = expectation(description: "new document presented")
        model.openInPlace(b) { model.presentPreview($0); opened.fulfill() }
        await fulfillment(of: [opened], timeout: 5)
        await model.center.rescues?.value
        let recovered = try model.publicStore.fileURL("Documents/Recovered first.txt")
        XCTAssertEqual(try String(contentsOf: recovered, encoding: .utf8), "not yet saved")
        XCTAssertEqual(model.opened?.entry.publicPath, next.path)
    }

    func testProcessMonitorTracksEachVisibleWindowOnlyOnce() {
        let monitor = HardwareMonitor(), a = UUID(), b = UUID()
        monitor.observe(a, enabled: true); monitor.observe(a, enabled: true); monitor.observe(b, enabled: true)
        XCTAssertEqual(monitor.clients, [a, b])
        monitor.observe(a, enabled: false); monitor.observe(a, enabled: false)
        XCTAssertEqual(monitor.clients, [b])
        monitor.observe(b, enabled: false)
        XCTAssertTrue(monitor.clients.isEmpty)
    }

    func testAnotherWindowFollowsRenamedParentAndSavesItsDraftBeforeUndoTrash() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start()
        let folder = try await a.publicStore.createFolderPublication("Reports", in: "Documents")
        let note = try await a.publicStore.savePublication(Data("original".utf8), named: "n.txt", in: folder.path)
        let document = ExplorerEntry(id: note.path, name: "n.txt", kind: .text, size: 8, modified: Date(), publicPath: note.path, publicIdentity: note.identity)
        let source = ExplorerEntry(id: folder.path, name: "Reports", kind: .folder, size: 0, modified: Date(), publicPath: folder.path, publicIdentity: folder.identity)
        b.presentPreview(try await b.open(document)); b.previewWorkspace.note = "other window's work"
        a.rename(source, to: "Moved"); try await a.settled()
        let moved = "Documents/Moved/n.txt"
        XCTAssertEqual(b.opened?.entry.publicPath, moved)
        XCTAssertEqual(b.previewWorkspace.note, "other window's work")
        let marker = a.recordUndo("Paste", privateLibrary: false, [.publicAdded([moved])], publicIdentities: [moved: note.identity])
        a.undo(step: try XCTUnwrap(marker)); try await a.settled(); await a.center.rescues?.value
        XCTAssertNil(b.opened)
        let kept = try a.publicStore.fileURL("Documents/Moved/Recovered n.txt")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "other window's work")
    }

    func testTrashingPrivateAncestorInAnotherWindowRescuesDeeplyNestedEditor() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start(); try await a.openTestVault()
        let session = try XCTUnwrap(a.privateAlbumSession)
        b.arrival = .asked(AwaitedWindow(request: .place(ExplorerLocation(destination: .files, breadcrumbs: [])), asker: a, session: session))
        await b.arrive()
        let top = try await a.vault.createFolder(name: "Removed", parent: nil, session: session)
        let inner = try await a.vault.createFolder(name: "Inside", parent: top.id, session: session)
        let file = try await a.vault.createText(name: "n.txt", text: "old", parent: inner.id)
        b.presentPreview(try await b.open(AppModel.entry(file))); b.previewWorkspace.note = "survives the whole tree"
        _ = a.moveToTrash([AppModel.entry(top)])
        try await a.settled(); await a.center.rescues?.value
        XCTAssertNil(b.opened)
        let visible = try await a.vault.allFiles()
        let rescued = try XCTUnwrap(visible.first { $0.name == "Recovered n.txt" && $0.parent == nil })
        let reader = try await a.vault.reader(for: rescued.id, session: session)
        let bytes = try reader.all(limit: 1024)
        await a.vault.release(reader)
        XCTAssertEqual(bytes, Data("survives the whole tree".utf8), "A recovered filename alone does not prove that the unsaved draft survived.")
        a.lock(); await a.pendingLock?.value
    }

    func testEachWindowOwnsItsDocumentPicker() async throws {
        let first = AppModel.testing(root), second = AppModel(center: first.center)
        XCTAssertFalse(first.documentPicker === second.documentPicker)
    }

    func testPrivateDownloadPageNeverFallsBackToPublicWindowOrUnseatedBrowser() async throws {
        let publicWindow = AppModel.testing(root)
        await publicWindow.start()
        let center = publicWindow.center, address = try XCTUnwrap(URL(string: "about:blank"))
        center.pageRefreshForTesting(address, privately: true)
        XCTAssertEqual(publicWindow.destination, .files)
        let privateWindow = AppModel(center: center)
        privateWindow.inVault = true
        center.front = publicWindow
        center.pageRefreshForTesting(address, privately: true)
        XCTAssertEqual(publicWindow.destination, .files)
        XCTAssertEqual(privateWindow.destination, .files, "an unseated browser must not inherit the public browser")
        privateWindow.inVault = false
        try await privateWindow.openTestVault()
        center.front = publicWindow
        center.pageRefreshForTesting(address, privately: true)
        XCTAssertEqual(privateWindow.destination, .browser)
        XCTAssertEqual(publicWindow.destination, .files)
        privateWindow.lock(); await privateWindow.pendingLock?.value
    }
}

private extension AppCenter {
    func pageRefreshForTesting(_ page: URL, privately: Bool) { downloads.pageOpener?(page, privately) }
}
