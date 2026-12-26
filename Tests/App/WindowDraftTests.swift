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

    /// The Files button begins an asynchronous open. The slot remains the owner until
    /// that open has handed the text back to the editor, even if the window closes first.
    func testClosingWhileReturningFromBrowserKeepsTheExactPublicDraft() async throws {
        let a = AppModel.testing(root), survivor = AppModel(center: a.center)
        await a.start(); await survivor.start()
        let saved = try await a.publicStore.savePublication(Data("original".utf8), named: "n.txt", in: "Documents")
        let entry = ExplorerEntry(id: saved.path, name: "n.txt", kind: .text, size: 8, modified: Date(), publicPath: saved.path, publicIdentity: saved.identity)
        a.presentPreview(try await a.open(entry))
        a.previewWorkspace.note = "draft at the handoff"
        a.openBrowser()
        a.leaveBrowser()
        XCTAssertEqual(a.parkedDocument?.preview.note, "draft at the handoff")
        a.center.close(a) // The same actor turn: return-to-editor cannot have completed.
        await a.center.rescues?.value
        try await survivor.settled()
        XCTAssertNil(a.opened, "a closed window must not acquire another editor")
        XCTAssertNil(a.parkedDocument)
        let kept = try a.publicStore.fileURL("Documents/Recovered n.txt")
        XCTAssertEqual(try Data(contentsOf: kept), Data("draft at the handoff".utf8))
        XCTAssertEqual(try Data(contentsOf: a.publicStore.fileURL(saved.path)), Data("original".utf8))
    }

    func testLockWhileReturningFromBrowserSealsAndRestoresTheExactPrivateDraft() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        let item = try await model.vault.createText(name: "secret.txt", text: "original", parent: nil)
        let message = "draft at the private handoff"
        model.presentPreview(try await model.open(AppModel.entry(item)))
        model.previewWorkspace.note = message
        model.openBrowser()
        model.leaveBrowser()
        XCTAssertEqual(model.parkedDocument?.preview.note, message)
        model.lock()
        await model.pendingLock?.value
        XCTAssertNil(model.opened)
        XCTAssertNil(model.parkedDocument)
        XCTAssertNil(model.previewWorkspace.note)
        await model.center.unsavedSave?.value
        let snapshot = try XCTUnwrap(UnsavedTexts.load(recovery))
        XCTAssertTrue(snapshot.texts.isEmpty, "private text cannot enter public recovery")
        XCTAssertFalse(snapshot.sealed.isEmpty)
        XCTAssertNil(try Data(contentsOf: recovery).range(of: Data(message.utf8)))
        try await model.unlock("2468")
        XCTAssertEqual(model.opened?.entry.vaultID, item.id)
        XCTAssertEqual(model.previewWorkspace.note, message)
        model.closePreview(); model.lock(); await model.pendingLock?.value
    }

    /// Closing is not a change of file epoch: approved operations continue. But a
    /// conflict preflight which hasn't asked the user yet must not wait for a dead UI.
    func testClosedWindowCannotQueueAConflictOrStartAnotherListingRead() async throws {
        let model = AppModel.testing(root)
        await model.start()
        let scope = model.fileInteractionSession
        let presentation = ExplorerPresentationScope.current(model)
        model.refreshSoon()
        model.center.close(model)
        XCTAssertEqual(model.fileInteractionSession, scope)
        XCTAssertFalse(presentation.permitsInteraction(in: model))
        XCTAssertNil(model.refreshAfterJobs)
        let completed = expectation(description: "closed conflict returned")
        let task = Task {
            let choice = await model.askConflict(names: ["n.txt"], folder: "Documents", verb: "copy")
            XCTAssertNil(choice)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 1)
        XCTAssertNil(model.conflict)
        // This also lets a failing old implementation finish without leaking its continuation.
        model.dropConflicts()
        await task.value
        model.refreshSoon()
        await model.refresh()
        XCTAssertNil(model.refreshAfterJobs)
        XCTAssertNil(model.loadTask)
    }

    func testReturningToPublicEditorDoesNotShowReplacementAtItsOldPath() async throws {
        let model = AppModel.testing(root)
        await model.start()
        let saved = try await model.publicStore.savePublication(Data("old bytes".utf8), named: "n.txt", in: "Documents")
        let entry = ExplorerEntry(id: saved.path, name: "n.txt", kind: .text, size: 9, modified: Date(), publicPath: saved.path, publicIdentity: saved.identity)
        model.presentPreview(try await model.open(entry))
        model.previewWorkspace.note = "draft of the old file"
        try await model.openTestVault()
        // Simulate a computer replacing the file, with its original inode still alive.
        let url = try model.publicStore.fileURL(saved.path)
        try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("other.txt"))
        try Data("replacement".utf8).write(to: url)
        model.lock(); await model.pendingLock?.value
        await model.center.rescues?.value
        XCTAssertNil(model.opened)
        let recovered = try model.publicStore.fileURL("Documents/Recovered n.txt")
        XCTAssertEqual(try Data(contentsOf: recovered), Data("draft of the old file".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("replacement".utf8))
    }

    func testFailedPrivateSealCannotSuppressAnIndependentPublicDraft() async throws {
        let pub = AppModel.testing(root), secret = AppModel(center: pub.center)
        await pub.start(); await secret.start(); try await secret.openTestVault()
        let item = try await secret.vault.createText(name: "secret.txt", text: "original", parent: nil)
        secret.presentPreview(try await secret.open(AppModel.entry(item)))
        secret.previewWorkspace.note = "already sealed"
        pub.center.keepUnsavedTexts()
        await pub.center.unsavedSave?.value
        let original = try XCTUnwrap(UnsavedTexts.load(recovery))
        XCTAssertFalse(original.sealed.isEmpty)
        secret.previewWorkspace.note = "not possible to seal"
        // Fault injection: the store has closed before its UI receives the callback.
        await secret.vault.lock()
        let saved = try await pub.publicStore.savePublication(Data("old".utf8), named: "n.txt", in: "Documents")
        let entry = ExplorerEntry(id: saved.path, name: "n.txt", kind: .text, size: 3, modified: Date(), publicPath: saved.path, publicIdentity: saved.identity)
        pub.presentPreview(try await pub.open(entry))
        pub.previewWorkspace.note = "public work"
        pub.center.keepUnsavedTexts()
        await pub.center.unsavedSave?.value
        let kept = try XCTUnwrap(UnsavedTexts.load(recovery))
        XCTAssertEqual(kept.sealed, original.sealed)
        XCTAssertEqual(kept.texts, [.init(path: saved.path, text: "public work")])
        XCTAssertNil(try Data(contentsOf: recovery).range(of: Data("not possible to seal".utf8)))
        secret.closePreview(); secret.lock(); await secret.pendingLock?.value
        pub.closePreview()
    }

    func testClosedSceneCallbacksCannotCreatePhantomWindowPresence() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start()
        a.used(); a.center.close(a)
        a.sceneInactive(); a.sceneBackground(); await a.becomeActive()
        XCTAssertNil(a.center.presence[a.windowID])
        b.sceneBackground()
        XCTAssertTrue(a.center.presence.left)
        await b.becomeActive()
    }

    func testPublicBrowserReturnsToItsCoveredTrashAfterUnlockAndLock() async throws {
        let model = AppModel.testing(root)
        await model.start()
        model.show(.trash); model.openBrowser()
        XCTAssertEqual(model.behindBrowser, .trash)
        try await model.openTestVault()
        XCTAssertEqual(model.placeToRemember.kind, .trash)
        model.lock(); await model.pendingLock?.value
        XCTAssertEqual(model.destination, .browser)
        model.leaveBrowser()
        XCTAssertEqual(model.destination, .trash)
    }

    func testTwoWindowsCannotRenameOrUndoFromAStalePrivateRow() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start(); try await a.openTestVault()
        let session = try XCTUnwrap(a.privateAlbumSession)
        b.arrival = .asked(AwaitedWindow(request: .place(ExplorerLocation(destination: .files, breadcrumbs: [])), asker: a, session: session))
        await b.arrive()
        let item = try await a.vault.createText(name: "first.txt", text: "original", parent: nil)
        let stale = AppModel.entry(item)
        a.rename(stale, to: "second.txt")
        try await a.settled()
        let firstUndo = try XCTUnwrap(a.history.lastUndo(privateLibrary: true)?.id)
        b.rename(stale, to: "third.txt")
        try await b.settled()
        let second = try await a.vault.item(item.id)
        XCTAssertEqual(second.name, "second.txt", "a stale row cannot overwrite another window's rename")
        XCTAssertEqual(a.history.lastUndo(privateLibrary: true)?.id, firstUndo)
        b.rename(AppModel.entry(second), to: "third.txt")
        try await b.settled()
        a.undo(step: firstUndo)
        try await a.settled()
        let final = try await a.vault.item(item.id)
        XCTAssertEqual(final.name, "third.txt", "an older undo cannot overwrite a newer rename")
        XCTAssertEqual(final.storageID, item.storageID)
        a.lock(); await a.pendingLock?.value
    }

    func testPrivateBatchRenameSwapAndUndoAreExactTransactions() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        let a = try await model.vault.createText(name: "A.txt", text: "a", parent: nil)
        let b = try await model.vault.createText(name: "B.txt", text: "b", parent: nil)
        let c = try await model.vault.createText(name: "C.txt", text: "c", parent: nil)
        model.rename(AppModel.entry(a), to: c.name)
        try await model.settled()
        let unchanged = try await model.vault.item(a.id)
        XCTAssertEqual(unchanged.name, a.name, "rename refuses a taken name instead of silently choosing a numbered one")
        model.batchRename([(AppModel.entry(a), b.name), (AppModel.entry(b), a.name)])
        try await model.settled()
        let swapped = try await model.vault.list(parent: nil)
        XCTAssertEqual(swapped.first { $0.id == a.id }?.name, b.name)
        XCTAssertEqual(swapped.first { $0.id == b.id }?.name, a.name)
        model.undo()
        try await model.settled()
        let restored = try await model.vault.list(parent: nil)
        XCTAssertEqual(restored.first { $0.id == a.id }?.name, a.name)
        XCTAssertEqual(restored.first { $0.id == b.id }?.name, b.name)
        XCTAssertEqual(restored.first { $0.id == c.id }?.name, c.name)
        model.lock(); await model.pendingLock?.value
    }

    func testPausedTransfersRemainOperableFromTheSurvivingPrivateWindow() async throws {
        let a = AppModel.testing(root), b = AppModel(center: a.center)
        await a.start(); await b.start(); try await a.openTestVault()
        let session = try XCTUnwrap(a.privateAlbumSession)
        b.arrival = .asked(AwaitedWindow(request: .place(ExplorerLocation(destination: .files, breadcrumbs: [])), asker: a, session: session))
        await b.arrive()
        let first = try await a.vault.createText(name: "resume.txt", text: "kept", parent: nil)
        let second = try await a.vault.createText(name: "cancel.txt", text: "stays private", parent: nil)
        let resume = try await a.vault.planIntoPublic([first.id], folder: "Documents", copy: true, destination: "Documents", session: session)
        let cancel = try await a.vault.planIntoPublic([second.id], folder: "Documents", copy: true, destination: "Documents", session: session)
        await a.offerInterruptedCrossings()
        let firstJob = try XCTUnwrap(a.operations.paused.first { $0.crossingID == resume })
        let secondJob = try XCTUnwrap(a.operations.paused.first { $0.crossingID == cancel })
        a.center.close(a)
        XCTAssertTrue(b.inVault)
        firstJob.resumeAction?()
        secondJob.cancel()
        // Cancel is a small async journal operation rather than a heavy job.
        for _ in 0..<100 {
            if await b.vault.crossings().allSatisfy({ $0.id != resume && $0.id != cancel }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await b.settled()
        let unfinished = await b.vault.crossings()
        XCTAssertFalse(unfinished.contains { $0.id == resume || $0.id == cancel })
        let output = try b.publicStore.fileURL("Documents/resume.txt")
        XCTAssertEqual(try Data(contentsOf: output), Data("kept".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try b.publicStore.fileURL("Documents/cancel.txt").path))
        let files = try await b.vault.allFiles()
        XCTAssertTrue(files.contains { $0.id == first.id })
        XCTAssertTrue(files.contains { $0.id == second.id })
        b.lock(); await b.pendingLock?.value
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
