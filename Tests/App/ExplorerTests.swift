import XCTest
import UIKit
@testable import FileManager
import FileManagerCore

/// A02/A03: arranged listings (kind sections in the chosen order), the places at the top of the
/// library, search tokens, Back/Forward, drag-and-drop moves, imports that clean up their
/// temporary copies, and shared thumbnail jobs.
@MainActor final class ExplorerTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("Explorer-" + UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func waitForListing(_ model: AppModel, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { XCTFail("The listing did not settle"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func settle(_ model: AppModel) async throws {
        try await Task.sleep(for: .milliseconds(50))
        let deadline = Date().addingTimeInterval(15)
        while model.operations.hasActive || model.loading || model.filtering, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await model.settled(); XCTAssertFalse(model.operations.hasActive); XCTAssertNil(model.notice)
    }
    private func entry(_ name: String, kind: FileKind? = nil, size: Int64 = 0, modified: Date = .distantPast) -> ExplorerEntry {
        let resolved = kind ?? FileKind(extension: ExplorerArrangement.pathExtension(name))
        return ExplorerEntry(id: name, name: name, kind: resolved, size: size, modified: modified, publicPath: name)
    }

    func testLargeMediaQueuePreservesFolderAndAlbumOrderAndCancellation() async throws {
        let first = entry("z.mov"), last = entry("a.mp4"), audio = entry("song.mp3")
        var still = entry("middle.png"); still.albumTitle = "Album-only title"
        var rows = Array(repeating: entry("ordinary.txt"), count: 100_000)
        rows[0] = first; rows[47_390] = still; rows[47_391] = audio; rows[rows.count - 1] = last
        let folder = try await ExplorerMediaQueue.make(rows, kind: .video)
        let album = try await ExplorerMediaQueue.make(rows, kind: .video, mixed: true)
        let document = try await ExplorerMediaQueue.make(rows, kind: .text)
        let homogeneous = try await ExplorerMediaQueue.make([first, last], kind: .video)
        XCTAssertEqual(folder, [first, last])
        XCTAssertEqual(album, [first, still, audio, last])
        XCTAssertEqual(album.dropFirst().first?.displayedName, "Album-only title")
        XCTAssertTrue(document.isEmpty); XCTAssertEqual(homogeneous, [first, last])
        let cancelled = Task { [rows] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ExplorerMediaQueue.make(rows, kind: .video, mixed: true)
        }
        do { _ = try await cancelled.value; XCTFail("A cancelled open must not publish a queue") }
        catch is CancellationError {}
    }

    func testSelectionOutsideRowsDoesNotBeginEditing() async {
        let model = AppModel.testing(root)
        await model.start()
        let coordinator = ExplorerCoordinator(model: model)
        _ = coordinator.makeView()
        defer { coordinator.tearDown() }
        for path in [IndexPath(), IndexPath(index: 0), IndexPath(item: NSNotFound, section: 0)] {
            XCTAssertNil(coordinator.shownEntry(path))
            XCTAssertFalse(coordinator.collectionView(coordinator.collectionView, shouldBeginMultipleSelectionInteractionAt: path))
            coordinator.collectionView(coordinator.collectionView, didBeginMultipleSelectionInteractionAt: path)
            XCTAssertFalse(model.selecting)
        }
    }

    func testSystemClipboardIsReadOnlyByIntentionalPasteIntoAnAvailableExplorer() async throws {
        let model = AppModel.testing(root)
        var reads = 0
        var payload: (data: Data, name: String)?
        model.readSystemPastePayload = { reads += 1; return payload }
        await model.start()
        let coordinator = ExplorerCoordinator(model: model), container = coordinator.makeView()
        defer { coordinator.tearDown() }
        let list = try XCTUnwrap(container.subviews.compactMap { $0 as? ExplorerUICollectionView }.first)
        let action = #selector(ExplorerUICollectionView.paste(_:))
        // UIKit queries menu/keyboard command availability repeatedly, including at launch.
        for _ in 0..<16 { XCTAssertTrue(list.canPerformAction(action, withSender: nil)) }
        XCTAssertEqual(reads, 0)
        model.show(.trash)
        XCTAssertFalse(list.canPerformAction(action, withSender: nil))
        list.paste(nil); XCTAssertEqual(reads, 0)
        model.show(.files); model.openStandardFolder("Projects"); try await settle(model)
        model.unlockPrompt = true
        XCTAssertFalse(list.canPerformAction(action, withSender: nil))
        list.paste(nil); XCTAssertEqual(reads, 0); model.unlockPrompt = false
        list.paste(nil)
        XCTAssertEqual(reads, 1); XCTAssertEqual(model.toast?.text, "Nothing to paste.")
        let bytes = Data("explicit paste".utf8)
        payload = (bytes, "From Clipboard.txt")
        list.paste(nil); try await settle(model)
        XCTAssertEqual(reads, 2)
        let original = try XCTUnwrap(model.entries.first { $0.name == "From Clipboard.txt" })
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Projects/From Clipboard.txt")), bytes)
        model.copyToClipboard([original], cut: false)
        model.openStandardFolder("Documents"); try await settle(model)
        XCTAssertTrue(list.canPerformAction(action, withSender: nil))
        list.paste(nil); try await settle(model)
        XCTAssertEqual(reads, 2, "In-app Copy/Paste must not reach the system clipboard")
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Documents/From Clipboard.txt")), bytes)
    }

    func testReplacingPublicItemAtSamePathDropsOldSelection() async throws {
        let model = AppModel.testing(root); await model.start()
        let path = try await model.publicStore.save(Data([1]), named: "Same.txt", in: "Projects")
        // Opening the folder reads it by itself, and the newest reading is the one that counts: wait for that.
        model.openStandardFolder("Projects"); try await model.settled()
        let item = try XCTUnwrap(model.entries.first { $0.publicPath == path })
        model.selecting = true; model.addSelection(item)
        XCTAssertTrue(model.selection.contains(path))
        let url = try model.publicStore.fileURL(path)
        try FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent("Saved.txt"))
        try Data([2]).write(to: url)
        await model.refresh(); try await model.settled()
        XCTAssertFalse(model.selection.contains(path))
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }

    func testSharedDocumentRootsAndPublicMirror() async throws {
        let model = AppModel.testing(root)
        await model.start()
        XCTAssertEqual(model.publicStore.root.path, root.appendingPathComponent("Public").path)
        XCTAssertEqual(model.vault.root.path, root.appendingPathComponent("Private").path)
        _ = try await model.publicStore.save(Data("plain".utf8), named: "visible.txt", in: "")
        try await model.openTestVault()
        try await settle(model)
        XCTAssertTrue(model.entries.contains { $0.id == AppModel.publicMirrorID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Private/catalog.dat").path))
        let list = try await model.publicStore.list()
        XCTAssertTrue(list.contains { $0.name == "visible.txt" })
        XCTAssertFalse(list.contains { $0.name == "Private" })
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/visible.txt")), Data("plain".utf8))
        model.lock()
        await model.pendingLock?.value
    }

    func testKindSectionsFollowTheChosenOrderAndFold() async throws {
        let model = AppModel.testing(root); await model.start()
        model.groupByKind = true
        model.kindOrder = KindOrder([.image, .video, .folder])
        model.entries = [entry("b.mp4"), entry("a.png"), entry("Folder", kind: .folder), entry("c.txt"), entry("Clip 10.mov"), entry("Clip 2.mov")]
        try await waitForListing(model) { model.listing.items.count == 6 }
        XCTAssertEqual(model.listing.sections.map(\.id), ["kind.image", "kind.video", "kind.folder", "kind.text"])
        XCTAssertEqual(model.listing.items.map(\.name), ["a.png", "b.mp4", "Clip 2.mov", "Clip 10.mov", "Folder", "c.txt"], "natural order inside a section")
        for (position, item) in model.listing.items.enumerated() { XCTAssertEqual(model.listing.index[item.id], position) }
        // The order is a setting; changing it rearranges without reloading.
        model.kindOrder.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        try await waitForListing(model) { model.listing.sections.first?.id == "kind.folder" }
        XCTAssertEqual(UserDefaults.standard.string(forKey: "kindOrder")?.hasPrefix("folder,image,video"), true)
        model.toggleSection("kind.video"); XCTAssertTrue(model.collapsedSections.contains("kind.video"))
        model.toggleSection("kind.video"); XCTAssertFalse(model.collapsedSections.contains("kind.video"))
        model.groupByKind = false
        try await waitForListing(model) { model.listing.sections.count == 1 }
        XCTAssertEqual(model.listing.items.first?.name, "Folder", "folders first without grouping")
        model.kindOrder = KindOrder(); model.groupByKind = true
    }

    /// In the library root, the tile counts what waits in Recently Deleted. Settings is
    /// pushed, and the browser keeps the open folder for the way back.
    func testLibraryRootPlacesReplaceTheSidebar() async throws {
        let model = AppModel.testing(root); await model.start()
        // This test is about the direct delete path and its root tile. Do not inherit
        // the shared Ask Before Deleting preference from another UI/app test.
        let previousConfirmation = model.confirmDeletion
        defer { model.confirmDeletion = previousConfirmation }
        model.confirmDeletion = false
        XCTAssertEqual(Destination.allCases, [.files, .trash, .albums, .browser])
        XCTAssertTrue(model.atLibraryRoot)
        XCTAssertEqual(model.trashCount, 0)
        model.openStandardFolder("Documents"); try await settle(model)
        XCTAssertFalse(model.atLibraryRoot)
        model.save(Data("x".utf8), named: "Old.txt"); try await settle(model)
        let original = try XCTUnwrap(model.entries.first { $0.name == "Old.txt" })
        let originalURL = model.publicStore.root.appendingPathComponent("Documents/Old.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath:originalURL.path))
        model.delete([original])
        XCTAssertNil(model.confirmation,"Direct delete must not leave an unaccepted confirmation")
        try await settle(model)
        try await waitForListing(model) { !model.entries.contains { $0.id == original.id } }
        XCTAssertFalse(FileManager.default.fileExists(atPath:originalURL.path),"Source still present after the move")
        model.goToBreadcrumb(-1); try await settle(model)
        XCTAssertEqual(model.trashCount, 1, "the tile counts Recently Deleted")
        model.show(.trash); try await settle(model)
        XCTAssertEqual(model.title, "Recently Deleted"); XCTAssertTrue(model.showsLocations)
        XCTAssertEqual(model.entries.map(\.name), ["Old.txt"])
        model.goToBreadcrumb(-1); try await settle(model)
        XCTAssertEqual(model.destination, .files); XCTAssertTrue(model.atLibraryRoot)
        model.openSettings(); XCTAssertTrue(model.settingsShown)
        model.settingsShown = false
        model.openStandardFolder("Projects"); try await settle(model)
        model.show(.browser); XCTAssertEqual(model.destination, .browser)
        model.show(.files); try await settle(model)
        XCTAssertEqual(model.publicFolder, "Projects", "coming back from the browser keeps the folder")
        // Search hides the places; the top of the library shows them again.
        model.goToBreadcrumb(-1); try await settle(model)
        model.search = "Old"; XCTAssertFalse(model.atLibraryRoot)
        model.clearSearch(); XCTAssertTrue(model.atLibraryRoot)
    }

    func testSearchTokensFilterTheListing() async throws {
        let model = AppModel.testing(root); await model.start()
        model.entries = [entry("small.mp4", size: 10), entry("large.mp4", size: 200_000_000), entry("photo.png", size: 300_000_000), entry("Folder", kind: .folder)]
        try await waitForListing(model) { model.listing.items.count == 4 }
        model.searchTokens = [.kind(.video)]
        try await waitForListing(model) { model.listing.items.count == 2 }
        model.searchTokens = [.kind(.video), .largerThan(100_000_000)]
        try await waitForListing(model) { model.listing.items.map(\.name) == ["large.mp4"] }
        model.searchTokens = [.kind(.video), .kind(.image)]
        try await waitForListing(model) { model.listing.items.count == 3 }
        model.search = "photo"
        try await waitForListing(model) { model.listing.items.map(\.name) == ["photo.png"] }
        XCTAssertEqual(SearchToken.suggestions(for: "vid", excluding: []).first, .kind(.video))
        XCTAssertTrue(SearchToken.suggestions(for: "", excluding: [.kind(.video)]).allSatisfy { $0 != .kind(.video) })
        XCTAssertEqual(SearchToken.all.count, KindOrder.standard.count + 2 + SearchToken.Period.allCases.count, "kinds, two sizes and dates: no tag or favorite tokens")
        let query = SearchToken.query(text: "", tokens: [.largerThan(5), .largerThan(9), .modified(.today)])
        XCTAssertEqual(query.minimumSize, 9, "the strictest size wins")
        XCTAssertNotNil(query.modifiedAfter)
        model.clearSearch()
        try await waitForListing(model) { model.listing.items.count == 4 }
    }

    func testBackAndForwardRetraceFolders() async throws {
        let model = AppModel.testing(root); await model.start()
        model.openStandardFolder("Documents"); try await settle(model)
        model.newFolder("Inner"); try await settle(model)
        let inner = try XCTUnwrap(model.entries.first { $0.name == "Inner" })
        model.navigate(inner); try await settle(model)
        XCTAssertEqual(model.publicFolder, "Documents/Inner")
        model.goBack(); try await settle(model)
        XCTAssertEqual(model.publicFolder, "Documents")
        model.goBack(); try await settle(model)
        XCTAssertEqual(model.publicFolder, "")
        XCTAssertFalse(model.canGoBack)
        model.goForward(); try await settle(model)
        XCTAssertEqual(model.publicFolder, "Documents")
        XCTAssertTrue(model.canGoForward)
        // Going somewhere new clears Forward.
        model.show(.trash); try await settle(model)
        XCTAssertFalse(model.canGoForward)
        model.goBack(); try await settle(model)
        XCTAssertEqual(model.destination, .files); XCTAssertEqual(model.publicFolder, "Documents")
    }

    func testSwipeBackGoesToTheEnclosingFolderAndStopsAtTheTop() async throws {
        let model = AppModel.testing(root); await model.start()
        XCTAssertNil(model.swipeBackTarget, "the top level springs back")
        let top = model.listingContext
        model.openStandardFolder("Documents"); try await settle(model)
        model.newFolder("Inner"); try await settle(model)
        let documents = model.listingContext
        let inner = try XCTUnwrap(model.entries.first { $0.name == "Inner" })
        model.navigate(inner); try await settle(model)
        // The target names the listing the collection keeps a picture of.
        XCTAssertEqual(model.swipeBackTarget?.name, "Documents"); XCTAssertEqual(model.swipeBackTarget?.context, documents)
        model.swipeBack(); try await settle(model)
        XCTAssertEqual(model.publicFolder, "Documents"); XCTAssertNil(model.highlighted, "Returning to a folder no longer highlights the old selection")
        XCTAssertEqual(model.swipeBackTarget?.name, "My Files"); XCTAssertEqual(model.swipeBackTarget?.context, top)
        model.selecting = true; XCTAssertNil(model.swipeBackTarget, "selecting keeps the fingers"); model.selecting = false
        model.swipeBack(); try await settle(model)
        XCTAssertEqual(model.publicFolder, ""); XCTAssertNil(model.swipeBackTarget)
        // Recently Deleted goes back to the top level.
        model.show(.trash); try await settle(model)
        XCTAssertEqual(model.swipeBackTarget?.context, top)
        model.swipeBack(); try await settle(model)
        XCTAssertEqual(model.destination, .files); XCTAssertEqual(model.listingContext, top)
    }

    func testParentPreviewUsesRealPrivateEntriesAfterColdNavigationAndNeverCrossesLock() async throws {
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let category = try await model.vault.createFolder(name: "Clips", parent: nil)
        _ = try await model.vault.createFolder(name: "Portraits", parent: nil)
        await model.refresh(); try await settle(model)
        model.openFolder(AppModel.entry(category)); try await settle(model)
        let key = try XCTUnwrap(model.parentPageKey)
        let warm = try XCTUnwrap(model.folderBackPages.page(key))
        XCTAssertTrue(warm.contains { $0.name == "Portraits" })
        // A previously unseen parent, for example after a restore or from a deep link.
        model.folderBackPages.clear(); await model.prepareParentPage(key)
        let cold = try XCTUnwrap(model.folderBackPages.page(key))
        XCTAssertEqual(Set(cold.map(\.name)), Set(warm.map(\.name)))
        XCTAssertTrue(cold.contains { $0.id == AppModel.publicMirrorID })
        model.lock()
        XCTAssertNil(model.folderBackPages.page(key))
        await model.prepareParentPage(key)
        XCTAssertNil(model.folderBackPages.page(key))
    }

    func testPreviousDirectoryCannotPublishOrReceiveTapsAfterNavigation() async throws {
        let model = AppModel.testing(root); await model.start(); try await settle(model)
        let projects = try XCTUnwrap(model.visible.first { $0.name == "Projects" })
        model.addSelection(projects)
        model.search = "Projects"; try await settle(model)
        XCTAssertEqual(model.selectedEntries.map(\.id), [projects.id])
        model.search = ""; try await settle(model)
        XCTAssertEqual(model.selectedEntries.map(\.id), [projects.id])
        let origin = model.folderReadOrigin
        let rows = model.listing
        let coordinator = ExplorerCoordinator(model: model)
        let view = coordinator.makeView()
        defer { coordinator.tearDown() }
        let collection = try XCTUnwrap(view.subviews.compactMap { $0 as? ExplorerUICollectionView }.first)
        func shownRows() -> Int { (0..<collection.numberOfSections).reduce(0) { $0 + collection.numberOfItems(inSection: $1) } }
        var state = ExplorerCollectionState(); state.context = model.listingContext; state.listing = rows
        coordinator.update(state)
        let position = try XCTUnwrap(coordinator.indexPath(for: projects.id))
        XCTAssertNotNil(coordinator.entry(at: position)); XCTAssertEqual(shownRows(), state.listing.items.count)
        model.openFolder(projects)
        // No await: refresh() for Projects has not begun, and UIKit still has the old state.
        XCTAssertEqual(origin.request, model.folderReadOrigin.request)
        XCTAssertNotEqual(origin.context, model.folderReadOrigin.context)
        XCTAssertFalse(model.publishDirectoryRows(rows.items, from: origin))
        XCTAssertTrue(model.visible.isEmpty); XCTAssertTrue(model.selectedEntries.isEmpty)
        XCTAssertNil(coordinator.entry(at: position))
        state.context = model.listingContext
        coordinator.update(state)
        XCTAssertEqual(shownRows(), 0, "no row of the folder before under the new title"); XCTAssertNil(coordinator.indexPath(for: projects.id))
        try await settle(model)
        state.listing = model.listing
        coordinator.update(state)
        XCTAssertEqual(shownRows(), model.listing.items.count)
        XCTAssertEqual(model.listing.context, model.listingContext)
        XCTAssertFalse(model.visible.contains { $0.id == projects.id })
    }

    func testOpenFromFilesLeavesContainingFolderBehindMediaAndIgnoresSupersededIntent() async throws {
        let model = AppModel.testing(root); await model.start()
        let folder = try await model.publicStore.createFolder("Footage", in: "Projects")
        let path = folder + "/Loop.mp4", url = try model.publicStore.fileURL(path)
        try await WorkspaceDebugFixture.makeVideo(url, frames: 6)
        defer { model.stage.closeAll() }
        model.openStandardFolder("Downloads"); try await settle(model)
        model.openIncoming(url)
        try await waitForListing(model) { model.stage.mainItem != nil }
        let item = try XCTUnwrap(model.stage.mainItem)
        XCTAssertEqual(item.file.entry.id, path)
        XCTAssertEqual(model.breadcrumbs.map(\.id), ["Projects", folder])
        model.stage.close(item.id)
        XCTAssertEqual(model.publicFolder, folder); XCTAssertEqual(model.highlighted, path)
        XCTAssertNotNil(model.visible.first { $0.id == path && $0.publicIdentity != nil })
        model.goBack(); try await settle(model)
        XCTAssertEqual(model.publicFolder, "Downloads", "The Files intent must not insert a phantom root into Back history")

        // No suspension: later navigation wins, even before the queued open starts.
        model.openIncoming(url); model.goRoot(); try await settle(model)
        XCTAssertTrue(model.atLibraryRoot); XCTAssertNil(model.stage.mainItem); XCTAssertNil(model.opened)
        model.openIncoming(url); model.unlockPrompt = true; try await settle(model)
        XCTAssertNil(model.stage.mainItem); XCTAssertNil(model.opened)
    }

    func testParentPreviewIsBoundedAndDoesNotRecurseOrWriteToPublicFolder() async throws {
        let model = AppModel.testing(root); await model.start()
        let top = model.publicStore.root
        for n in 0..<75 {
            try Data().write(to: top.appendingPathComponent("Sample_\(n).txt"))
        }
        let marker = top.appendingPathComponent("Projects/nested-marker.txt")
        try Data().write(to: marker)
        let before = try Set(FileManager.default.contentsOfDirectory(atPath: top.path))
        model.openStandardFolder("Projects"); try await settle(model)
        let key = try XCTUnwrap(model.parentPageKey)
        model.folderBackPages.clear(); await model.prepareParentPage(key)
        let page = try XCTUnwrap(model.folderBackPages.page(key))
        XCTAssertEqual(page.count, FolderBackPages.entryLimit)
        XCTAssertEqual(Set(page.map(\.id)).count, page.count)
        XCTAssertTrue(page.allSatisfy { before.contains($0.name) && $0.publicPath == $0.name })
        XCTAssertFalse(page.contains { $0.name == "nested-marker.txt" })
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: top.path)), before)
    }

    func testHiddenSettingInvalidatesInFlightParentPreviewAndVisibleSnapshots() async throws {
        let model = AppModel.testing(root); await model.start()
        let original = model.showHiddenFiles
        defer { model.showHiddenFiles = original }
        let hidden = ".my-folder"
        try FileManager.default.createDirectory(at: model.publicStore.root.appendingPathComponent(hidden), withIntermediateDirectories: false)
        model.showHiddenFiles = true
        model.openStandardFolder("Projects"); try await settle(model)
        let included = try XCTUnwrap(model.parentPageKey)
        model.folderBackPages.clear(); await model.prepareParentPage(included)
        XCTAssertTrue(model.folderBackPages.page(included)?.contains { $0.name == hidden } == true)
        let coordinator = ExplorerCoordinator(model: model)
        let container = coordinator.makeView()
        defer { withExtendedLifetime(container) { coordinator.tearDown() } }
        var state = ExplorerCollectionState()
        state.showsHiddenFiles = true
        coordinator.update(state)
        coordinator.pictures = [(model.listingContext, UIView())]
        model.showHiddenFiles = false
        let excluded = try XCTUnwrap(model.parentPageKey)
        XCTAssertNotEqual(included, excluded, "A finished read from the old preference must not be installed")
        await model.prepareParentPage(included)
        XCTAssertNil(model.folderBackPages.page(included))
        await model.prepareParentPage(excluded)
        let page = try XCTUnwrap(model.folderBackPages.page(excluded))
        XCTAssertFalse(page.contains { $0.name == hidden })
        state.showsHiddenFiles = false; coordinator.update(state)
        XCTAssertTrue(coordinator.pictures.isEmpty, "A parent's GPU snapshot must not reveal now-hidden names")
    }

    func testWindowResizeDropsTransientPinchAndLeavesStoredTileSizeAlone() async throws {
        let model = AppModel.testing(root); await model.start()
        let coordinator = ExplorerCoordinator(model: model), original = model.display.tileSize
        let container = coordinator.makeView()
        defer { withExtendedLifetime(container) { coordinator.tearDown() } }
        container.frame = CGRect(x: 0, y: 0, width: 900, height: 600); container.layoutIfNeeded()
        coordinator.resizing = .init(base: original, context: model.listingContext, session: model.presentationID,
                                     parts: [], row: IndexPath(item: 0, section: 0), part: 0.5, point: .zero,
                                     still: nil, fingers: true, inset: .zero)
        coordinator.collectionView.panGestureRecognizer.isEnabled = false
        container.frame.size = CGSize(width: 320, height: 600); container.setNeedsLayout(); container.layoutIfNeeded()
        XCTAssertNil(coordinator.resizing); XCTAssertTrue(coordinator.collectionView.panGestureRecognizer.isEnabled)
        coordinator.endResizing()
        XCTAssertEqual(model.display.tileSize, original)
    }

    func testHeldTapsPickFoldersInOrderAndOpenThePasscode() async throws {
        let model = AppModel.testing(root); await model.start()
        defer { model.lock() }
        XCTAssertTrue(model.holdPicks)
        let anchors = Dictionary(uniqueKeysWithValues: model.entries.filter(\.anchor).map { ($0.name, $0) })
        // Picks select without opening anything; letting go clears them.
        model.pickHeld(try XCTUnwrap(anchors["Pictures"]))
        XCTAssertEqual(model.selection, ["Pictures"]); XCTAssertEqual(model.publicFolder, ""); XCTAssertFalse(model.selecting)
        model.endHold(); XCTAssertTrue(model.selection.isEmpty)
        // The whole sequence, tapped while holding, asks for the passcode and leaves nothing selected.
        for name in FolderSequence.code.dropLast() { model.pickHeld(try XCTUnwrap(anchors[name])) }
        XCTAssertFalse(model.unlockPrompt); XCTAssertEqual(model.publicFolder, "")
        XCTAssertEqual(model.selection, Set(FolderSequence.code.dropLast()))
        model.pickHeld(try XCTUnwrap(anchors[FolderSequence.code.last!]))
        XCTAssertTrue(model.unlockPrompt); XCTAssertTrue(model.selection.isEmpty); XCTAssertEqual(model.publicFolder, "")
        XCTAssertFalse(model.holdPicks, "nothing more to pick behind the passcode screen")
        // Only the public top level picks.
        model.unlockPrompt = false
        model.openStandardFolder("Documents"); try await settle(model)
        XCTAssertFalse(model.holdPicks)
        try await model.openTestVault()
        XCTAssertFalse(model.holdPicks)
    }

    func testTypedDropRouteCannotMistakeOneLibraryForTheOther() throws {
        let sameRoot = UUID()
        let pub = ExplorerEntry(id: "clip.mov", name: "clip.mov", kind: .video, size: 1, modified: .distantPast, publicPath: "clip.mov")
        let priv = ExplorerEntry(id: sameRoot.uuidString, name: "clip.mov", kind: .video, size: 1, modified: .distantPast, vaultID: sameRoot)
        let pubChild = ExplorerEntry(id: "Projects/x", name: "x", kind: .text, size: 1, modified: .distantPast, publicPath: "Projects/x")
        func effect(_ rows: [ExplorerEntry], pointed: DropTarget?, open: DropTarget?, canArrange: Bool = true) -> DropEffect {
            DropEffect.of(rows, pointed: pointed, open: open, canArrange: canArrange)
        }
        for target in [DropTarget.folder(.publicFolder("")), .folder(.publicFolder("Projects"))] {
            XCTAssertEqual(effect([priv], pointed: target, open: .folder(.vaultFolder(nil))), .move(target))
            XCTAssertEqual(effect([priv], pointed: nil, open: target), .move(target))
        }
        for target in [DropTarget.folder(.vaultFolder(nil)), .folder(.vaultFolder(UUID()))] {
            XCTAssertEqual(effect([pub], pointed: target, open: .folder(.publicFolder(""))), .move(target))
            XCTAssertEqual(effect([pub], pointed: nil, open: target), .move(target))
        }
        XCTAssertEqual(effect([pubChild], pointed: nil, open: .folder(.publicFolder("Projects"))), .arrange)
        XCTAssertEqual(effect([pubChild], pointed: .folder(.publicFolder("Projects")), open: .folder(.publicFolder(""))), .none)
        XCTAssertEqual(effect([priv], pointed: nil, open: .folder(.vaultFolder(nil)), canArrange: false), .none)
    }

    func testOpeningVaultAlbumFolderFromPublicMirrorBuildsPrivateBreadcrumbs() async throws {
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.lock() }
        model.newFolder("Private source"); try await settle(model)
        let folder = try XCTUnwrap(model.entries.first { $0.name == "Private source" })
        model.createAlbum("Private album", parent: nil, adding: [folder])
        await model.playlistSave?.value
        let saved = try await model.vault.albumSnapshot()
        let album = try XCTUnwrap(saved.albums.first { $0.name == "Private album" })
        XCTAssertEqual(album.entries.map(\.item), [folder.vaultID])
        model.openFolder(model.publicMirror); try await settle(model)
        let projects = try XCTUnwrap(model.entries.first { $0.name == "Projects" })
        model.openFolder(projects); try await settle(model)
        XCTAssertTrue(model.inPublicMirror)
        var row = folder
        row.albumRef = try XCTUnwrap(album.entries.first); row.presentationAlbumID = album.id; row.albumBound = true
        model.openOriginalFolder(row)
        try await settle(model)
        XCTAssertFalse(model.inPublicMirror)
        XCTAssertEqual(model.breadcrumbs.map(\.id), [folder.id])
        XCTAssertEqual(model.openFolderTarget, .vaultFolder(try XCTUnwrap(folder.vaultID)))
        XCTAssertTrue(model.entries.isEmpty)
    }

    func testDelayedImportChecksOriginBeforeOpeningJobAndCleansOnlyOwnedCopies() async throws {
        let model = AppModel.testing(root); await model.start()
        let publicOrigin = model.fileInteractionSession
        try await model.openTestVault()
        defer { model.lock() }
        XCTAssertNotEqual(model.fileInteractionSession, publicOrigin)
        let scratch = root.appendingPathComponent("owned-copy.bin")
        try Data([42]).write(to: scratch)
        model.importURLs([scratch], into: .publicFolder("Projects"), cleanup: [scratch], startedIn: publicOrigin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try model.publicStore.fileURL("Projects/owned-copy.bin").path))
        let privateOrigin = model.fileInteractionSession
        model.lock(); try await model.openTestVault()
        let external = root.appendingPathComponent("external-original.bin")
        try Data([17]).write(to: external)
        model.importURLs([external], into: .vaultFolder(nil), startedIn: privateOrigin)
        XCTAssertEqual(try Data(contentsOf: external), Data([17]))
        let items = try await model.vault.list(parent: nil)
        XCTAssertFalse(items.contains { $0.name == external.lastPathComponent })
        XCTAssertFalse(model.operations.hasActive)
    }

    func testLockCancelsConflictWaitingBetweenTwoAlerts() async throws {
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        func appeared(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            return condition()
        }
        defer { model.dropConflicts() }
        let firstDone = expectation(description: "first answer returned"), secondDone = expectation(description: "queued conflict cancelled")
        var former: ConflictPolicy?, pending: ConflictPolicy?
        let first = Task {
            guard !Task.isCancelled else { return }
            former = await model.askConflict(names: ["first"], folder: "Private Library", verb: "copy")
            firstDone.fulfill()
        }
        defer { first.cancel() }
        guard try await appeared({ model.conflict != nil }) else { return XCTFail("First conflict never appeared") }
        let second = Task {
            guard !Task.isCancelled else { return }
            pending = await model.askConflict(names: ["second"], folder: "Private Library", verb: "move")
            secondDone.fulfill()
        }
        defer { second.cancel() }
        guard try await appeared({ !model.conflictQueue.isEmpty }) else { return XCTFail("Second conflict was never queued") }
        model.answerConflict(.keepBoth)
        XCTAssertNotNil(model.conflictPresentation)
        model.lock()
        await fulfillment(of: [firstDone, secondDone], timeout: 5)
        if case .keepBoth? = former {} else { XCTFail("The first answer was lost") }
        XCTAssertNil(pending)
        XCTAssertNil(model.conflict); XCTAssertTrue(model.conflictQueue.isEmpty); XCTAssertNil(model.conflictPresentation)
    }

    func testDroppedItemsMoveAndImportsRemoveTheirCopies() async throws {
        let model = AppModel.testing(root); await model.start()
        model.openStandardFolder("Documents"); try await settle(model)
        model.save(Data("moving".utf8), named: "Move me.txt"); try await settle(model)
        let file = try XCTUnwrap(model.entries.first { $0.name == "Move me.txt" })
        model.draggedEntries = [file]
        XCTAssertFalse(model.dropDragged(["something else"], into: .folder(.publicFolder("Projects"))), "only items being dragged can drop")
        XCTAssertTrue(model.dropDragged([file.id], into: .folder(.publicFolder("Projects"))))
        try await settle(model)
        model.draggedEntries = []
        XCTAssertTrue(FileManager.default.fileExists(atPath: try model.publicStore.fileURL("Projects/Move me.txt").path))
        XCTAssertFalse(model.entries.contains { $0.name == "Move me.txt" })
        // A picker or drop copy is imported, then removed.
        let outside = root.appendingPathComponent("Outside-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let copy = outside.appendingPathComponent("Picked.txt")
        try Data("picked".utf8).write(to: copy)
        model.importURLs([copy], into: .publicFolder("Documents"), cleanup: [copy]); try await settle(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "temporary copy removed")
        XCTAssertEqual(try Data(contentsOf: try model.publicStore.fileURL("Documents/Picked.txt")), Data("picked".utf8))
        // A failed import still removes the copy.
        // (A name this app does not give is no failure any more: the file comes in under the nearest one.)
        let bad = outside.appendingPathComponent("Link.txt")
        try FileManager.default.createSymbolicLink(at: bad, withDestinationURL: outside.appendingPathComponent("Nowhere.txt"))
        model.importURLs([bad], into: .publicFolder("Documents"), cleanup: [bad])
        // The import first checks names in the folder, then runs as a job; both are awaited.
        try await model.settled()
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: bad.path), "temporary copy removed")
        let failed = try XCTUnwrap(model.operations.jobs.first { $0.title.hasPrefix("Importing") })
        XCTAssertEqual(failed.failures.map(\.name), ["Link.txt"], "the bad file is reported, not silently dropped")
        model.notice = nil
    }

    func testSharedThumbnailJobsRunOnceAndStopWhenUnwanted() async throws {
        let jobs = SharedJobs<Int>()
        let counter = Counter()
        async let first = jobs.value("key") { counter.runs += 1; try? await Task.sleep(for: .milliseconds(200)); return Task.isCancelled ? nil : 7 }
        async let second = jobs.value("key") { counter.runs += 1; try? await Task.sleep(for: .milliseconds(200)); return Task.isCancelled ? nil : 7 }
        let values = await [first, second]
        XCTAssertEqual(values, [7, 7]); XCTAssertEqual(counter.runs, 1, "one job for both requesters")
        // A job cancelled before the main actor can start it must not open its file.
        let never = jobs.start("never") { counter.runs += 1; return .made(1) }
        jobs.detach("never", requester: try XCTUnwrap(never))
        // Wait for a subsequently enqueued actor job as a deterministic barrier.
        _ = await jobs.value("barrier") { 0 }
        XCTAssertEqual(counter.runs, 1)

        // Separately prove that removing the last requester cancels *running* work.
        let began = expectation(description: "source opened")
        let ended = expectation(description: "cancelled source released")
        let token = jobs.start("slow") {
            began.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch {}
            counter.cancelled = Task.isCancelled
            ended.fulfill()
            return .made(1)
        }
        await fulfillment(of: [began], timeout: 5)
        jobs.detach("slow", requester: try XCTUnwrap(token))
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertTrue(counter.cancelled)
    }
}

@MainActor private final class Counter {
    var runs = 0
    var cancelled = false
}

@MainActor final class ExplorerOrderTests: XCTestCase {
    private func settle(_ model: AppModel) async throws {
        try await Task.sleep(for: .milliseconds(50))
        let deadline = Date().addingTimeInterval(15)
        while model.operations.hasActive || model.loading || model.filtering, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await model.settled(); XCTAssertFalse(model.operations.hasActive); XCTAssertNil(model.notice)
    }
    private func files(_ model: AppModel) -> [String] { model.listing.items.filter { !$0.folder }.map(\.name) }

    /// Manual order survives a new model (relaunch) in both libraries; renames keep the place.
    func testManualOrderPersistsInBothLibraries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Order-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(SortKey.name.rawValue, forKey: "sort"); UserDefaults.standard.set(true, forKey: "groupByKind") }
        let model = AppModel.testing(root); await model.start()
        model.groupByKind = false
        model.openStandardFolder("Documents"); try await settle(model)
        for name in ["a.txt", "b.txt", "c.txt"] { model.save(Data(name.utf8), named: name); try await settle(model) }
        model.sort = .manual; try await settle(model)
        let c = try XCTUnwrap(model.listing.items.first { $0.name == "c.txt" })
        let a = try XCTUnwrap(model.listing.items.first { $0.name == "a.txt" })
        model.reorder([c.id], before: a.id); try await settle(model)
        XCTAssertEqual(files(model), ["c.txt", "a.txt", "b.txt"])
        model.rename(a, to: "a2.txt"); try await settle(model)
        XCTAssertEqual(files(model), ["c.txt", "a2.txt", "b.txt"], "a renamed item keeps its place")
        try await Task.sleep(for: .milliseconds(300)) // the order file is written in the background
        let relaunched = AppModel.testing(root); await relaunched.start()
        XCTAssertEqual(relaunched.sort, .manual)
        relaunched.groupByKind = false
        relaunched.openStandardFolder("Documents"); try await settle(relaunched)
        XCTAssertEqual(files(relaunched), ["c.txt", "a2.txt", "b.txt"])
        // Private library: IDs, sealed; kept across a lock.
        try await relaunched.openTestVault(); try await settle(relaunched)
        for name in ["x.txt", "y.txt"] { relaunched.save(Data(name.utf8), named: name); try await settle(relaunched) }
        let y = try XCTUnwrap(relaunched.listing.items.first { $0.name == "y.txt" })
        let x = try XCTUnwrap(relaunched.listing.items.first { $0.name == "x.txt" })
        relaunched.reorder([y.id], before: x.id); try await settle(relaunched)
        XCTAssertEqual(files(relaunched), ["y.txt", "x.txt"])
        try await Task.sleep(for: .milliseconds(300))
        relaunched.lock(); try await settle(relaunched)
        try await relaunched.openTestVault(); try await settle(relaunched)
        XCTAssertEqual(files(relaunched), ["y.txt", "x.txt"])
        relaunched.lock()
    }

    func testFirstManualDragSurvivesImmediateLockAndDoesNotRaceOldRanks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("First-order-" + UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.set(SortKey.name.rawValue, forKey: "sort")
            UserDefaults.standard.set(true, forKey: "groupByKind")
        }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        model.groupByKind = false; model.sort = .name
        for name in ["A.txt", "B.txt", "C.txt"] { model.save(Data([11]), named: name); try await settle(model) }
        let a = try XCTUnwrap(model.visible.first { $0.name == "A.txt" })
        let c = try XCTUnwrap(model.visible.first { $0.name == "C.txt" })
        model.reorder([c.id], before: a.id)
        XCTAssertEqual(model.sort, .manual)
        XCTAssertNotNil(model.folderOrder.pendingWrite)
        model.lock() // deliberately no yield, sleep, refresh or shuffle of actor scheduling
        await model.pendingLock?.value
        try await model.openTestVault(); try await settle(model)
        XCTAssertEqual(files(model), ["C.txt", "A.txt", "B.txt"])
        model.lock(); await model.pendingLock?.value
    }

    /// Imports in one batch follow the originals' modification dates; batches follow arrival.
    func testImportedSortGroupsBatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Imported-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.set(SortKey.name.rawValue, forKey: "sort"); UserDefaults.standard.set(true, forKey: "ascending"); UserDefaults.standard.set(true, forKey: "groupByKind") }
        let model = AppModel.testing(root); await model.start(); try await settle(model)
        model.groupByKind = false; model.sort = .imported; model.ascending = true
        let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func item(_ name: String, added: Double, modified: Double) -> ExplorerEntry {
            ExplorerEntry(id: name, name: name, kind: .text, size: 1, modified: base.addingTimeInterval(modified), publicPath: name, added: base.addingTimeInterval(added))
        }
        // Batch one at 0–2 s (modified 30, 10, 20), batch two alone at 100 s.
        model.entries = [item("late.txt", added: 100, modified: 0), item("m30.txt", added: 0, modified: 30),
                         item("m10.txt", added: 2, modified: 10), item("m20.txt", added: 1, modified: 20)]
        let deadline = Date().addingTimeInterval(10)
        while model.listing.items.last?.name != "late.txt", Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.listing.items.map(\.name), ["m10.txt", "m20.txt", "m30.txt", "late.txt"])
        model.ascending = false
        while model.listing.items.first?.name != "late.txt", Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.listing.items.map(\.name), ["late.txt", "m30.txt", "m20.txt", "m10.txt"])
    }
}

/// Making room between rows while some are dragged.
final class ReorderGapTests: XCTestCase {
    func testEveryPlaceHoldsOneRow() throws {
        for count in 1...7 {
            for mask in 1..<(1 << count) {
                let lifted = (0..<count).filter { mask & (1 << $0) != 0 }
                for over in -1...count {
                    let gap = try XCTUnwrap(ReorderGap(section: 0, lifted: lifted, count: count, over: over))
                    // What the drop would make of the list.
                    var order = (0..<count).filter { !lifted.contains($0) }
                    let at = gap.before.map { order.firstIndex(of: $0)! } ?? order.count
                    order.insert(contentsOf: lifted, at: at)
                    for (place, item) in order.enumerated() {
                        XCTAssertEqual(gap.place(of: item), place)
                        XCTAssertEqual(gap.item(at: place), lifted.contains(item) ? nil : item)
                    }
                    XCTAssertEqual(gap.still, order == Array(0..<count))
                }
            }
        }
        XCTAssertNil(ReorderGap(section: 0, lifted: [], count: 3, over: 0))
    }
}
