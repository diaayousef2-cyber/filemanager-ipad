import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class LifecycleTests: XCTestCase {
    func testObsoleteOpenCannotRevealOrLockTheNewVaultSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { try? FileManager.default.removeItem(at: root) }
        try await model.openTestVault()
        let original = try XCTUnwrap(model.privateAlbumSession), oldEpoch = model.epoch
        try await model.vault.setSecondPasscode("1357")
        model.lock(); await model.pendingLock?.value
        try await model.unlock("1357")
        let active = try XCTUnwrap(model.privateAlbumSession), browser = try XCTUnwrap(model.privateBrowser)
        XCTAssertNotEqual(active, original)
        // Both the app epoch and the store's opening token are independently checked.
        for epoch in [oldEpoch, model.epoch] {
            do { try await model.enterVault(token: epoch, session: original); XCTFail("Obsolete opening was accepted") }
            catch FMError.locked {}
            let stillOpen = await model.vault.matchesSession(active)
            XCTAssertTrue(stillOpen); XCTAssertTrue(model.inVault); XCTAssertTrue(model.privateBrowser === browser)
            XCTAssertEqual(model.privateAlbumSession, active)
        }
        model.lock(); await model.pendingLock?.value
        // With no newer owner, the exact orphaned store session is closed.
        let orphan = try await model.vault.unlockSession(passcode: "2468")
        do { try await model.enterVault(token: oldEpoch, session: orphan); XCTFail("Stale epoch was accepted") }
        catch FMError.locked {}
        let orphanOpen = await model.vault.matchesSession(orphan); XCTAssertFalse(orphanOpen); XCTAssertFalse(model.inVault)
    }

    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? FileManager.default.removeItem(at: root) }

    func testLockClearsPresentationAndResumesUnsavedWorkspace() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        try await model.vault.createText(name: "Sample.txt", text: "original", parent: nil)
        let item = try await model.vault.list(parent: nil)[0]
        let entry = ExplorerEntry(id: item.id.uuidString, name: item.name, kind: .text, size: item.size, modified: item.modified, vaultID: item.id)
        model.opened = try await model.open(entry)
        model.previewWorkspace.note = "unsaved draft"
        model.previewWorkspace.seconds = 54
        model.previewWorkspace.edits.contrast = 1.4
        model.search = "private query"
        model.lock()
        XCTAssertFalse(model.inVault); XCTAssertTrue(model.entries.isEmpty); XCTAssertNil(model.opened)
        XCTAssertEqual(model.search, ""); XCTAssertNil(model.previewWorkspace.note)
        try await model.unlock("2468")
        XCTAssertTrue(model.inVault); XCTAssertEqual(model.opened?.entry.vaultID, item.id)
        XCTAssertEqual(model.previewWorkspace.note, "unsaved draft"); XCTAssertEqual(model.previewWorkspace.seconds, 54)
        XCTAssertEqual(model.previewWorkspace.edits.contrast, 1.4); XCTAssertEqual(model.search, "private query")
        model.closePreview(); await model.vault.lock()
    }
    /// Control Center or a notification glance only covers the library (B-32).
    func testInactiveGlanceCoversWithoutPausingOrTiming() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        model.privacyTimeout = .immediately
        model.sceneInactive()
        XCTAssertTrue(model.inVault, "an inactive glance never locks, even with Immediately")
        XCTAssertFalse(model.obscured, "thumbnails and media keep running")
        XCTAssertNil(model.inactiveSince, "no lock timer starts")
        await model.becomeActive()
        XCTAssertTrue(model.inVault); XCTAssertFalse(model.obscured)
        await model.vault.lock()
    }
    func testBackgroundGraceAndImmediateLock() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        model.privacyTimeout = .seconds30; model.sceneBackground()
        XCTAssertTrue(model.obscured); XCTAssertTrue(model.inVault); XCTAssertNotNil(model.inactiveSince)
        await model.becomeActive(); XCTAssertFalse(model.obscured); XCTAssertTrue(model.inVault)
        model.privacyTimeout = .immediately; model.sceneBackground()
        XCTAssertTrue(model.obscured); XCTAssertFalse(model.inVault)
        await model.becomeActive(); XCTAssertFalse(model.obscured); XCTAssertFalse(model.inVault)
        try await model.unlock("2468"); XCTAssertTrue(model.inVault)
        model.closePreview(); await model.vault.lock()
    }
    func testPublicBrowsingIsNotCovered() async throws {
        let model = AppModel.testing(root)
        await model.start()
        model.sceneInactive(); XCTAssertFalse(model.obscured)
        model.sceneBackground(); XCTAssertFalse(model.obscured, "public screens show normally in the app switcher")
        await model.becomeActive()
    }
    func testPanicLockReturnsToMyFiles() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        let folder = try await model.vault.createFolder(name: "Inside", parent: nil)
        model.openFolder(AppModel.entry(folder))
        model.panicLock()
        XCTAssertFalse(model.inVault); XCTAssertEqual(model.destination, .files); XCTAssertTrue(model.breadcrumbs.isEmpty)
        // Without the private library open nothing happens.
        model.panicLock(); XCTAssertEqual(model.destination, .files)
    }
    func testSecondPasscodeOpensASeparateLibraryThatLooksTheSame() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        try await model.vault.createText(name: "main.txt", text: "main", parent: nil)
        try await model.vault.setSecondPasscode("8024")
        model.lock()
        try await model.unlock("8024")
        XCTAssertTrue(model.inVault); XCTAssertEqual(model.title, "Private Library")
        await model.refresh()
        // Both passcodes share the Public shortcut, but never private items.
        XCTAssertEqual(model.entries.map(\.id), [AppModel.publicMirrorID])
        let security = try await model.vault.security(); XCTAssertFalse(security.mainLibrary)
        model.lock()
        try await model.unlock("2468"); await model.refresh()
        XCTAssertEqual(model.entries.first?.id, AppModel.publicMirrorID)
        XCTAssertEqual(model.entries.dropFirst().map(\.name), ["main.txt"])
        await model.vault.lock()
    }
    func testSettingsReplacementRestoresWithoutReinstallAndKeepsPublic() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        try await model.publicStore.createText("public stays", path: "Projects/public.txt")
        try await model.vault.createText(name: "old.txt", text: "old", parent: nil)
        let backup = VaultStore(root: root.appendingPathComponent("OutsideBackup"), keys: MemoryDeviceKeyStore())
        try await backup.setup(passcode: "8642")
        let saved = try await backup.createText(name: "restored.txt", text: "restored bytes", parent: nil)
        await backup.lock()
        let progress = Progress(totalUnitCount: -1)
        let oldSession = try XCTUnwrap(model.privateAlbumSession)
        model.lock(); try await model.unlock("2468")
        do {
            _ = try await model.prepareRestore(from: backup.root, passcode: "8642", progress: progress, session: oldSession)
            XCTFail("A stale Settings confirmation must never replace a reopened library")
        } catch FMError.locked {}
        let original = try await model.vault.allFiles()
        XCTAssertEqual(original.map(\.name), ["old.txt"])
        let currentSession = try XCTUnwrap(model.privateAlbumSession)
        // One small list of the backup is damaged: it is named, the rest is restored.
        try Data("damaged".utf8).write(to: backup.root.appendingPathComponent("resume.dat"))
        let checked = try await model.prepareRestore(from: backup.root, passcode: "8642", progress: progress, session: currentSession)
        XCTAssertEqual(checked.report.lists, ["playback positions"]); XCTAssertTrue(model.inVault, "nothing is replaced before the answer")
        do { try await model.replaceVault(with: checked, session: oldSession); XCTFail("A stale answer replaced a reopened library") } catch FMError.locked {}
        try await model.replaceVault(with: checked, session: currentSession)
        XCTAssertTrue(model.notice?.contains("playback positions") == true)
        XCTAssertFalse(model.inVault)
        try await model.unlock("8642")
        let files = try await model.vault.allFiles()
        XCTAssertEqual(files.map(\.name), ["restored.txt"])
        let reader = try await model.vault.reader(for: saved.id)
        XCTAssertEqual(try reader.all(), Data("restored bytes".utf8))
        await model.vault.release(reader)
        XCTAssertEqual(try String(contentsOf: model.publicStore.root.appendingPathComponent("Projects/public.txt"), encoding: .utf8), "public stays")
        await model.vault.lock()
    }

    func testRestoreInstallFailureIsReportedAfterSettingsCloses() async throws {
        let model = AppModel.testing(root)
        await model.start(); try await model.openTestVault()
        let source = VaultStore(root: root.appendingPathComponent("Backup"), keys: MemoryDeviceKeyStore())
        try await source.setup(passcode: "8642")
        _ = try await source.createText(name: "restored.txt", text: "copy", parent: nil)
        await source.lock()
        let original = try await model.vault.createText(name: "original.txt", text: "keep", parent: nil)
        let session = try XCTUnwrap(model.privateAlbumSession)
        let ticket = try await model.vault.prepareReplacement(from: source.root, passcode: "8642", session: session)
        model.lock(); await model.pendingLock?.value
        // A Files/USB user moves Documents/Private between verification and install.
        let held = root.appendingPathComponent("MovedOriginal")
        try FileManager.default.moveItem(at: model.vault.root, to: held)
        do { try await model.installPreparedBackup(ticket); XCTFail("A failed exchange was reported as success") }
        catch { XCTAssertTrue(model.notice?.contains("Backup was not installed.") == true) }
        XCTAssertFalse(model.inVault)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.vault.root.path))
        XCTAssertFalse(model.notice?.contains("original library was kept") == true)
        try FileManager.default.moveItem(at: held, to: model.vault.root)
        try await model.unlock("2468")
        let old = try await model.vault.item(original.id)
        XCTAssertEqual(old.name, "original.txt")
        model.lock(); await model.pendingLock?.value
    }

    func testWrongPasscodesLockOutAndPersist() async throws {
        let keys = MemoryDeviceKeyStore()
        let model = AppModel.testing(root, keys: keys)
        await model.start(); try await model.openTestVault()
        model.lock()
        for _ in 0..<6 { do { try await model.unlock("0000"); XCTFail("Wrong passcode accepted") } catch {} }
        do { try await model.unlock("2468"); XCTFail("Lockout ignored") } catch { if case .lockedOut? = error as? FMError {} else { XCTFail("\(error)") } }
        let status = await model.lockoutStatus(); XCTAssertEqual(status.failures, 6); XCTAssertGreaterThan(status.remaining, 0)
        let relaunched = AppModel.testing(root, keys: keys); await relaunched.start()
        do { try await relaunched.unlock("2468"); XCTFail("Lockout reset by relaunch") } catch {}
    }
}
