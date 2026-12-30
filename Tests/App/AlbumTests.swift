import XCTest
import UIKit
@testable import FileManager
import FileManagerCore

/// Albums as places of the explorer: what can be done in them, what Undo brings back, and the file picker.
@MainActor final class AlbumTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Albums-" + UUID().uuidString)
        model = AppModel.testing(root); await model.start()
        model.groupByKind = false
    }
    override func tearDown() async throws {
        model.stage.closeAll(); model = nil
        UserDefaults.standard.set(true, forKey: "groupByKind")
        try? FileManager.default.removeItem(at: root)
    }
    private func save(_ names: [String], in folder: String = "Projects") async throws -> [ExplorerEntry] {
        for name in names { _ = try await model.publicStore.save(Data(name.utf8), named: name, in: folder) }
        let listed = try await model.publicStore.list(folder).map { AppModel.entry($0) }
        return try names.map { name in try XCTUnwrap(listed.first { $0.name == name }) }
    }
    private func open(_ name: String) async throws -> UUID {
        let album = try XCTUnwrap(model.playlists.first { $0.name == name })
        model.navigateToAlbum(album.id); try await model.settled()
        return album.id
    }
    private func ids(_ entries: [ExplorerEntry]) -> Set<String> { Set(ItemActions.groups(for: entries, model: model).flatMap(\.actions).map(\.id)) }

    func testAlbumsOfferWhatFoldersOffer() async throws {
        let files = try await save(["a.txt", "b.jpg"])
        model.openStandardFolder("Projects"); try await model.settled()
        let inFolder = ids([try XCTUnwrap(model.visible.first { $0.name == "b.jpg" })])
        model.createAlbum("Album", parent: nil, adding: files)
        let id = try await open("Album")
        let row = try XCTUnwrap(model.visible.first { $0.name == "b.jpg" }), inAlbum = ids([row])
        XCTAssertEqual(inFolder.subtracting(inAlbum), [])
        XCTAssertTrue(inAlbum.isSuperset(of: ["remove", "reveal", "renameOriginal", "itemPicture", "setCover", "moveToAlbum", "toFront"]))
        XCTAssertTrue(ids(model.visible).isSuperset(of: ["copy", "cut", "share", "export", "moveTo", "batchRename", "delete", "remove", "group"]))
        XCTAssertEqual(Set(ItemActions.adding(model).flatMap(\.actions).map(\.id)), ["addItems", "newAlbum", "newSmartAlbum", "importFiles", "importFolder", "importPhotos", "pasteSystem"])
        XCTAssertTrue(Set(model.source.ownActions().flatMap(\.actions).map(\.id)).isSuperset(of: ["playAlbum", "info", "rename", "albumSettings", "albumCover", "duplicate", "moveTo", "remove"]))
        // As a row it can be copied, cut, shared and deleted like a folder.
        model.up(); try await model.settled()
        XCTAssertTrue(ids([try XCTUnwrap(model.visible.first { $0.albumID == id })]).isSuperset(of: ["open", "rename", "copy", "cut", "duplicate", "moveTo", "share", "export", "info", "remove"]))
        XCTAssertTrue(model.source.ownActions().isEmpty)
    }

    func testUndoBringsBackWhatOneChangeDid() async throws {
        let files = try await save(["a.txt", "b.txt", "c.txt"])
        model.createAlbum("Album", parent: nil, adding: files)
        let id = try await open("Album"), before = try XCTUnwrap(model.playlists.first)
        model.source.remove([try XCTUnwrap(model.visible.first { $0.name == "b.txt" })])
        let undo = try XCTUnwrap(model.toast?.action)
        // Another size of the tiles meanwhile stays.
        model.display.tileSize = 240
        undo()
        XCTAssertEqual(model.playlists.first?.entries, before.entries); XCTAssertEqual(model.playlists.first?.display.tileSize, 240)
        // An album comes back with what was in it, and the open one gives way when it goes.
        model.createAlbum("Inner", parent: id)
        let all = model.playlists
        model.removeAlbums([id]); try await model.settled()
        XCTAssertTrue(model.playlists.isEmpty); XCTAssertEqual(model.title, "Albums")
        try XCTUnwrap(model.toast?.action)()
        XCTAssertEqual(Set(model.playlists.map(\.id)), Set(all.map(\.id)))
        await model.playlistSave?.value
    }

    func testKeyboardUndoAndRedoOfAlbumChanges() async throws {
        let files = try await save(["a.txt", "b.txt"])
        model.createAlbum("Album", parent: nil, adding: files)
        let id = try await open("Album"), before = try XCTUnwrap(model.playlists.first?.entries)
        model.source.remove([try XCTUnwrap(model.visible.first { $0.name == "b.txt" })])
        // Another look is no step of its own.
        model.display.tileSize = 240
        XCTAssertEqual(model.undoTitle, "Undo Album Change")
        model.undo()
        XCTAssertEqual(model.playlists.first?.entries, before); XCTAssertEqual(model.playlists.first?.display.tileSize, 240)
        model.redo()
        XCTAssertEqual(model.playlists.first?.entries.count, 1)
        model.undo(); model.undo()
        XCTAssertNil(model.playlists.first { $0.id == id }, "the step before made the album")
        await model.playlistSave?.value
    }

    func testImportsAndDuplicatesJoinTheOpenAlbumAndLeaveItWithOneUndo() async throws {
        model.createAlbum("Album", parent: nil, adding: try await save(["a.txt"]))
        _ = try await open("Album")
        XCTAssertTrue(model.canImport); XCTAssertEqual(model.importTargetName, "Album")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("Outside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let source = outside.appendingPathComponent("new.txt"); try Data("new".utf8).write(to: source)
        model.importURLs([source], completed: model.arrival(in: model.creationAlbum)); try await model.settled()
        XCTAssertEqual(Set(model.visible.map(\.name)), ["a.txt", "new.txt"])
        XCTAssertEqual(model.playlists.first?.entries.last?.path, "Downloads/new.txt")
        model.undo(); try await model.settled()
        XCTAssertEqual(model.playlists.first?.entries.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try model.publicStore.fileURL("Downloads/new.txt").path))
        model.duplicate([try XCTUnwrap(model.visible.first { $0.name == "a.txt" })]); try await model.settled()
        XCTAssertEqual(model.playlists.first?.entries.count, 2)
        await model.playlistSave?.value
    }

    func testAlbumsAreCopiedMovedAndPastedLikeFolders() async throws {
        let files = try await save(["a.txt"])
        model.createAlbum("One", parent: nil, adding: files); model.createAlbum("Two", parent: nil)
        model.show(.albums); try await model.settled()
        let one = try XCTUnwrap(model.visible.first { $0.name == "One" })
        XCTAssertFalse(model.pasteReady)
        model.copyToClipboard([one], cut: false)
        XCTAssertTrue(model.pasteReady, "the top level takes albums")
        // Without a screen nothing reads the place again by itself (`ExplorerUpkeep` does it in the app).
        model.source.paste(); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["One", "One (1)", "Two"])
        model.copyToClipboard([one], cut: true)
        let two = try await open("Two")
        model.source.paste(); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.playlists.first { $0.name == "One" }?.parentID, two)
        XCTAssertNil(model.clipboard)
        XCTAssertEqual(model.visible.map(\.name), ["One"])
    }

    func testNestedAlbumsAreArrangedByHandLikeFolders() async throws {
        let files = try await save(["x.txt"])
        model.createAlbum("Outer", parent: nil, adding: files)
        let outer = try await open("Outer")
        for name in ["a", "b", "c"] { model.createAlbum(name, parent: outer) }
        await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["a", "b", "c", "x.txt"])
        let row = { (name: String) in try XCTUnwrap(self.model.visible.first { $0.name == name }).id }
        model.reorder([try row("c")], before: try row("a")); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c", "a", "b", "x.txt"])
        // It used to spring back as soon as the album was read again.
        await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c", "a", "b", "x.txt"])
        model.undo(); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["a", "b", "c", "x.txt"])
        await model.playlistSave?.value
    }
    func testTheListOfAllAlbumsIsArrangedByHand() async throws {
        for name in ["a", "b", "c"] { model.createAlbum(name, parent: nil) }
        model.showAlbums(); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["a", "b", "c"]); XCTAssertEqual(model.effectiveSort, .name); XCTAssertTrue(model.canArrange)
        let row = { (name: String) in try XCTUnwrap(self.model.visible.first { $0.name == name }).id }
        model.reorder([try row("c")], before: try row("a")); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c", "a", "b"]); XCTAssertEqual(model.effectiveSort, .manual)
        model.createAlbum("0", parent: nil); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["c", "a", "b", "0"], "a new one goes to the end")
        await model.playlistSave?.value; let stored = try await model.publicPlaylists.load()
        XCTAssertEqual(FileAlbum.nested(in: nil, of: stored).map(\.name), ["c", "a", "b", "0"])
        model.undo(); model.undo(); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["a", "b", "c"]); XCTAssertEqual(model.effectiveSort, .name)
        // Chosen in View Options: the present order stays, then by name again.
        model.display.sort = .manual; try await model.settled(); XCTAssertEqual(model.effectiveSort, .manual)
        model.display.sort = .name; try await model.settled(); XCTAssertEqual(model.effectiveSort, .name)
        await model.playlistSave?.value
    }
    func testAStandardFolderCanBeCopiedIntoAnAlbumAndAFolder() async throws {
        let top = try await model.publicStore.list("").map { AppModel.entry($0) }, pictures = try XCTUnwrap(top.first { $0.name == "Pictures" })
        XCTAssertTrue(pictures.anchor)
        model.createAlbum("Album", parent: nil); _ = try await open("Album")
        model.copyToClipboard([pictures], cut: false); model.source.paste(); try await model.settled()
        XCTAssertEqual(model.playlists.first?.entries.map(\.path), ["Pictures"])
        model.drop([pictures], on: .folder(.publicFolder("Projects")), copy: true); try await model.settled()
        XCTAssertTrue(FileManager.default.fileExists(atPath: try model.publicStore.fileURL("Projects/Pictures").path))
        // Moving one is still no way.
        model.drop([pictures], on: .folder(.publicFolder("Documents")), copy: false); try await model.settled()
        XCTAssertTrue(FileManager.default.fileExists(atPath: try model.publicStore.fileURL("Pictures").path))
        await model.playlistSave?.value
    }

    func testSmartAlbumsKeepTheOrderOfTheirRules() async throws {
        _ = try await save(["b.txt", "a.txt", "c.txt"])
        var rules = SmartRules(); rules.kinds = ["text"]; rules.sort = .random
        model.createAlbum("Smart", parent: nil, rules: rules)
        _ = try await open("Smart")
        XCTAssertEqual(model.effectiveSort, .manual); XCTAssertEqual(model.source.sortTitle(.manual), "Its Rules"); XCTAssertFalse(model.canArrange)
        let first = model.visible.map(\.name)
        XCTAssertEqual(first.count, 3)
        for _ in 0..<3 { await model.refresh(); try await model.settled(); XCTAssertEqual(model.visible.map(\.name), first, "rows do not jump at every refresh") }
    }

    func testCompactAlbumSwipesNeverOfferToDeleteTheUnderlyingFile() async throws {
        let saved = try await save(["note.txt"]), original = try XCTUnwrap(saved.first)
        model.openStandardFolder("Projects"); try await model.settled()
        XCTAssertTrue(ItemActions.rowSwipeActions(for: original, model: model).contains { $0.id == "delete" })
        model.createAlbum("Manual", parent: nil, adding: [original]); _ = try await open("Manual")
        let item = try XCTUnwrap(model.visible.first { $0.name == "note.txt" })
        let manual = ItemActions.rowSwipeActions(for: item, model: model)
        XCTAssertTrue(manual.contains { $0.id == "remove" }); XCTAssertFalse(manual.contains { $0.id == "delete" })
        var rules = SmartRules(); rules.nameContains = "note.txt"
        model.createAlbum("By rule", parent: nil, rules: rules); _ = try await open("By rule")
        let match = try XCTUnwrap(model.visible.first { $0.name == "note.txt" })
        // Deleting the original is still available by its explicit name in its own submenu.
        XCTAssertTrue(ItemActions.groups(for: [match], model: model).contains { $0.id == "original" && $0.actions.contains { $0.id == "delete" } })
        XCTAssertFalse(ItemActions.rowSwipeActions(for: match, model: model).contains { ["remove", "delete", "deletePermanently"].contains($0.id) })
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Projects/note.txt")), Data("note.txt".utf8))
        await model.playlistSave?.value
    }

    func testAMovedOriginalOpensAndIsShown() async throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 20, height: 20)) }
        _ = try await model.publicStore.save(photo, named: "a.png", in: "Projects")
        let listed = try await model.publicStore.list("Projects"), entry = AppModel.entry(try XCTUnwrap(listed.first))
        model.createAlbum("Album", parent: nil, adding: [entry])
        _ = try await open("Album")
        let row = try XCTUnwrap(model.visible.first)
        // Moved by the Files app while the album was on screen.
        try FileManager.default.moveItem(at: model.publicStore.fileURL("Projects/a.png"), to: model.publicStore.fileURL("Documents/b.png"))
        let file = try await model.openOriginal(row)
        XCTAssertEqual(file.entry.publicPath, "Documents/b.png")
        model.revealOriginal(row); try await model.settled()
        XCTAssertEqual(model.publicFolder, "Documents")
    }

    // MARK: The picker

    private func wait(_ listing: LibraryListing) async throws {
        let deadline = Date().addingTimeInterval(10)
        while listing.loading, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(listing.failure)
    }
    func testThePickerListsFiltersAndGoesIntoResults() async throws {
        _ = try await model.publicStore.createFolder("Inner", in: "Projects")
        _ = try await save(["clip.mp4", "note.txt"], in: "Projects/Inner")
        let listing = LibraryListing(model: model, mode: .visual, isPrivate: false)
        listing.start(); try await wait(listing)
        XCTAssertTrue(listing.items.allSatisfy(\.folder)); XCTAssertEqual(listing.rootName, "My Files")
        listing.enter(try XCTUnwrap(listing.items.first { $0.name == "Projects" })); try await wait(listing)
        listing.enter(try XCTUnwrap(listing.items.first { $0.name == "Inner" })); try await wait(listing)
        XCTAssertEqual(listing.items.map(\.name), ["clip.mp4"], "only what can be chosen, and folders")
        listing.go(to: -1); try await wait(listing)
        listing.everywhere = true; listing.query = "clip"; try await wait(listing)
        XCTAssertEqual(listing.items.map(\.name), ["clip.mp4"]); XCTAssertEqual(listing.items.first?.location, "Projects/Inner")
        let folders = LibraryListing(model: model, mode: .foldersOnly, isPrivate: false)
        folders.everywhere = true; folders.query = "Inner"; try await wait(folders)
        folders.enter(try XCTUnwrap(folders.items.first)); try await wait(folders)
        XCTAssertEqual(folders.folders.map(\.name), ["Projects", "Inner"], "a result opens under its real path"); XCTAssertEqual(folders.query, "")
    }
}
