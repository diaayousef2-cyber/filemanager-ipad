import XCTest
@testable import FileManager
import FileManagerCore

/// Several windows over one `AppCenter`. No scene is made: a window is its model.
@MainActor final class WindowAppTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? FileManager.default.removeItem(at: root) }

    private func twoWindows() async throws -> (AppModel, AppModel) {
        let first = AppModel.testing(root); await first.start()
        let second = AppModel(center: first.center); await second.start()
        return (first, second)
    }
    private func join(_ window: AppModel, _ other: AppModel, _ location: ExplorerLocation = ExplorerLocation(destination: .files, breadcrumbs: [])) async throws {
        let session = try XCTUnwrap(other.privateAlbumSession)
        window.arrival = .asked(AwaitedWindow(request: .place(location), asker: other, session: session))
        await window.arrive()
    }

    func testTheLibraryShowsOnlyWhereItWasOpened() async throws {
        let (a, b) = try await twoWindows()
        try await a.openTestVault()
        XCTAssertTrue(a.inVault); XCTAssertFalse(b.inVault); XCTAssertNil(b.privateBrowser)
        XCTAssertFalse(b.obscured); XCTAssertEqual(b.rootName, "My Files")
        // One of two windows in the background: covered, not locked, and the other goes on.
        a.privacyTimeout = .immediately
        a.sceneBackground()
        XCTAssertTrue(a.inVault); XCTAssertTrue(a.obscured); XCTAssertNil(a.inactiveSince); XCTAssertFalse(b.obscured)
        b.sceneBackground()
        XCTAssertFalse(a.inVault, "now the app has been left")
        await a.pendingLock?.value
    }
    func testLockClosesEveryWindowAndKeepsTyping() async throws {
        let (a, b) = try await twoWindows()
        try await a.openTestVault()
        let item = try await a.vault.createText(name: "Diary.txt", text: "old", parent: nil)
        try await join(b, a)
        XCTAssertTrue(b.inVault); XCTAssertEqual(b.privateAlbumSession, a.privateAlbumSession)
        XCTAssertTrue(b.privateBrowser?.root === a.privateBrowser)
        b.opened = try await b.open(AppModel.entry(item)); b.previewWorkspace.note = "typed in the second window"
        XCTAssertEqual(b.placeToRemember, WindowPlace(), "nothing private is remembered outside the library")
        b.lock()
        for window in [a, b] { XCTAssertFalse(window.inVault); XCTAssertNil(window.privateBrowser); XCTAssertNil(window.opened); XCTAssertTrue(window.playlists.isEmpty) }
        try await a.unlock("2468")
        XCTAssertFalse(b.inVault)
        let names = try await a.vault.allFiles().map(\.name)
        XCTAssertTrue(names.contains("Recovered Diary.txt"), "\(names)")
        a.lock(); await a.pendingLock?.value
    }
    func testClosingTheLastPrivateWindowLocks() async throws {
        let (a, b) = try await twoWindows()
        try await a.openTestVault(); try await join(b, a)
        a.center.close(a)
        XCTAssertTrue(b.inVault, "another window still shows it")
        b.center.close(b)
        XCTAssertFalse(b.inVault); XCTAssertFalse(a.inVault)
        await a.pendingLock?.value
        let open = await a.vault.unlocked
        XCTAssertFalse(open)
    }
    private func tapTheFolders(_ window: AppModel) {
        for name in ["Projects", "Pictures", "Documents", "Projects", "Downloads"] { window.openStandardFolder(name) }
    }
    /// The owner's rule: while the library is open, no window asks for the passcode again.
    func testTheFoldersOpenTheOpenLibraryWithoutAPasscode() async throws {
        let (a, b) = try await twoWindows()
        try await a.openTestVault()
        let folder = try await a.vault.createFolder(name: "Inside", parent: nil)
        a.openFolder(AppModel.entry(folder))
        tapTheFolders(b)
        XCTAssertTrue(b.inVault); XCTAssertFalse(b.unlockPrompt)
        XCTAssertTrue(a.inVault, "the first window stays as it is"); XCTAssertEqual(a.breadcrumbs.map(\.name), ["Inside"])
        XCTAssertEqual(b.privateAlbumSession, a.privateAlbumSession); XCTAssertTrue(b.breadcrumbs.isEmpty)
        try await b.settled()
        XCTAssertEqual(b.visible.filter { $0.id != AppModel.publicMirrorID }.map(\.name), ["Inside"], "beside the way to the public files")
        // One lock for both, then the passcode again, and each window is back in My Files.
        b.lock()
        XCTAssertFalse(a.inVault); XCTAssertFalse(b.inVault)
        await a.pendingLock?.value
        tapTheFolders(b)
        XCTAssertTrue(b.unlockPrompt); XCTAssertFalse(b.inVault)
        b.unlockPrompt = false
    }
    /// Two windows show the passcode screen: a wrong passcode closes nothing, a right one opens both.
    func testOnePasscodeOpensEveryWindowThatAsks() async throws {
        let (a, b) = try await twoWindows()
        try await a.openTestVault(); a.lock(); await a.pendingLock?.value
        tapTheFolders(a); tapTheFolders(b)
        XCTAssertTrue(a.unlockPrompt); XCTAssertTrue(b.unlockPrompt)
        do { try await b.unlock("1357"); XCTFail("wrong passcode") } catch {}
        XCTAssertTrue(a.unlockPrompt); XCTAssertFalse(a.inVault)
        try await a.unlock("2468")
        XCTAssertTrue(a.inVault); XCTAssertTrue(b.inVault)
        for _ in 0..<200 where b.unlockPrompt { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(b.unlockPrompt)
        a.lock(); XCTAssertFalse(b.inVault); await a.pendingLock?.value
    }
    func testAlbumsAreOneListForAllWindows() async throws {
        let (a, b) = try await twoWindows()
        let first = try XCTUnwrap(a.createAlbum("From A", parent: nil)), second = try XCTUnwrap(b.createAlbum("From B", parent: nil))
        await a.playlistSave?.value
        XCTAssertEqual(Set(a.playlists.map(\.id)), [first, second]); XCTAssertEqual(a.playlists, b.playlists)
        let stored = try await a.publicPlaylists.load()
        XCTAssertEqual(Set(stored.map(\.id)), [first, second])
    }
    func testTabIsInOneWindowAndAllAreSaved() throws {
        let url = root.appendingPathComponent("Browser.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lead = BrowserModel(snapshotURL: url, shield: BrowserShield(volatile: true)), window = UUID()
        func tab(_ name: String) -> BrowserTab { BrowserTab(title: name, address: "https://example.com/" + name) }
        let one = tab("one"), two = tab("two")
        lead.insertTab(one); lead.insertTab(two)
        let other = BrowserModel(following: lead, window: window)
        XCTAssertTrue(other.tabsElsewhere.map(\.id).contains(two.id)); XCTAssertTrue(other.take(two.id)); XCTAssertFalse(other.take(two.id))
        XCTAssertNil(lead.tab(two.id)); XCTAssertEqual(other.selectedTab, two.id); XCTAssertEqual(other.tabs.count, 1)
        XCTAssertEqual(lead.allSessions[0].tabs.first { $0.id == two.id }?.window, window)
        lead.persistNow()
        // After a restart the window gets its tab back; without the window it is in the leading browser.
        let again = BrowserModel(snapshotURL: url, shield: BrowserShield(volatile: true))
        XCTAssertNotNil(again.tab(two.id))
        let back = BrowserModel(following: again, window: window)
        XCTAssertNotNil(back.tab(two.id)); XCTAssertNil(again.tab(two.id)); XCTAssertNotNil(again.tab(one.id))
        back.windowClosed()
        XCTAssertNotNil(again.tab(two.id)); XCTAssertNil(again.tab(two.id)?.window)
        for model in [lead, again] { model.tearDown() }
    }
    func testTheSameTextTwiceNeverOverwrites() async throws {
        let (a, b) = try await twoWindows()
        try await a.publicStore.createText("start", path: "Documents/shared.txt")
        let url = try a.publicStore.fileURL("Documents/shared.txt")
        let entry = ExplorerEntry(id: "Documents/shared.txt", name: "shared.txt", kind: .text, size: 5, modified: Date(), publicPath: "Documents/shared.txt", publicIdentity: PublicFileIdentity.read(url))
        var drafts: [TextDraft] = []
        for window in [a, b] {
            let file = try await window.open(entry); window.presentPreview(file)
            let draft = TextDraft(file); await draft.load(window); drafts.append(draft)
        }
        drafts[0].text = "from A"; drafts[1].text = "from B"
        drafts[0].save(a)
        for _ in 0..<200 where drafts[0].saving { try await Task.sleep(for: .milliseconds(20)) }
        drafts[1].save(b)
        for _ in 0..<200 where drafts[1].saving { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(drafts[1].clash); XCTAssertEqual(drafts[1].text, "from B")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "from A")
        drafts[1].saveCopy(b)
        for _ in 0..<200 where drafts[1].saving { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent("shared (my version).txt"), encoding: .utf8), "from B")
    }
    func testClosedWindowKeepsUnsavedText() async throws {
        let (a, b) = try await twoWindows()
        try await a.publicStore.createText("start", path: "Documents/note.txt")
        let entry = ExplorerEntry(id: "Documents/note.txt", name: "note.txt", kind: .text, size: 5, modified: Date(), publicPath: "Documents/note.txt")
        b.presentPreview(try await b.open(entry)); b.previewWorkspace.note = "typed"
        b.center.close(b); await a.center.rescues?.value
        let kept = try a.publicStore.fileURL("Documents/Recovered note.txt")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "typed"); XCTAssertNotNil(a.notice)
    }
    /// A public file edited from inside the private library: a lock keeps what was typed.
    func testLockKeepsTextTypedInAPublicFile() async throws {
        let a = AppModel.testing(root); await a.start(); try await a.openTestVault()
        try await a.publicStore.createText("start", path: "Documents/note.txt")
        let entry = ExplorerEntry(id: "Documents/note.txt", name: "note.txt", kind: .text, size: 5, modified: Date(), publicPath: "Documents/note.txt")
        a.presentPreview(try await a.open(entry)); a.previewWorkspace.note = "typed"
        a.lock(); await a.center.rescues?.value; await a.pendingLock?.value
        XCTAssertEqual(try String(contentsOf: a.publicStore.fileURL("Documents/Recovered note.txt"), encoding: .utf8), "typed")
    }
    /// My Files' document waits behind the private library; its file is gone when the library locks.
    func testTextOfADocumentThatIsGoneIsKept() async throws {
        let a = AppModel.testing(root); await a.start()
        try await a.publicStore.createText("start", path: "Documents/note.txt")
        let entry = ExplorerEntry(id: "Documents/note.txt", name: "note.txt", kind: .text, size: 5, modified: Date(), publicPath: "Documents/note.txt")
        a.presentPreview(try await a.open(entry)); a.previewWorkspace.note = "typed"
        try await a.openTestVault()
        _ = try await a.publicStore.moveToTrash(["Documents/note.txt"])
        a.lock(); await a.pendingLock?.value; await a.center.rescues?.value
        XCTAssertEqual(try String(contentsOf: a.publicStore.fileURL("Documents/Recovered note.txt"), encoding: .utf8), "typed")
    }
    /// The private document was deleted in the meantime: its unsaved text comes back as a file.
    func testUnsavedPrivateTextComesBackWithoutItsFile() async throws {
        let a = AppModel.testing(root); await a.start(); try await a.openTestVault()
        let item = try await a.vault.createText(name: "Diary.txt", text: "old", parent: nil)
        a.presentPreview(try await a.open(AppModel.entry(item))); a.previewWorkspace.note = "typed"
        try await a.vault.moveToTrash([item.id])
        a.lock(); await a.pendingLock?.value
        try await a.unlock("2468")
        let names = try await a.vault.allFiles().map(\.name)
        XCTAssertTrue(names.contains("Recovered Diary.txt"), "\(names)")
        a.lock(); await a.pendingLock?.value
    }
    /// The browser button parks the open document; another one opened over the browser takes its place.
    func testASecondParkedDocumentLosesNothing() async throws {
        let a = AppModel.testing(root); await a.start()
        var entries: [ExplorerEntry] = []
        for name in ["one.txt", "two.txt"] {
            try await a.publicStore.createText("start", path: "Documents/" + name)
            entries.append(ExplorerEntry(id: "Documents/" + name, name: name, kind: .text, size: 5, modified: Date(), publicPath: "Documents/" + name))
        }
        a.presentPreview(try await a.open(entries[0])); a.previewWorkspace.note = "first"; a.openBrowser()
        a.presentPreview(try await a.open(entries[1])); a.previewWorkspace.note = "second"; a.openBrowser()
        await a.center.rescues?.value
        XCTAssertEqual(try String(contentsOf: a.publicStore.fileURL("Documents/Recovered one.txt"), encoding: .utf8), "first")
        XCTAssertEqual(a.parkedDocument?.preview.note, "second")
    }
    func testPrivateNumbersStayOutOfPublicWindows() async throws {
        let (a, b) = try await twoWindows()
        try await a.openTestVault()
        a.copyToClipboard([ExplorerEntry(id: UUID().uuidString, name: "Secret.txt", kind: .text, size: 1, modified: Date(), vaultID: UUID())], cut: false)
        XCTAssertFalse(b.takesClipboard(on: .album(UUID()))); XCTAssertTrue(b.takesClipboard(on: .folder(.publicFolder(""))))
        a.downloads.notice = "Continuing “Secret”"; a.downloads.noticeSecret = true
        XCTAssertNil(a.downloads.notice(privately: false)); XCTAssertNotNil(a.downloads.notice(privately: true))
        a.lock(); XCTAssertNil(b.clipboard)
        await a.pendingLock?.value
    }
}
