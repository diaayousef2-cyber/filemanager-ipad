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
        // Everything but copying the file beside itself in a folder that is not open.
        XCTAssertEqual(inFolder.subtracting(inAlbum), ["duplicate"])
        XCTAssertTrue(inAlbum.isSuperset(of: ["remove", "reveal", "renameOriginal", "itemPicture", "setCover", "moveToAlbum", "toFront"]))
        XCTAssertTrue(ids(model.visible).isSuperset(of: ["copy", "cut", "share", "export", "moveTo", "batchRename", "delete", "remove", "group"]))
        XCTAssertEqual(Set(ItemActions.adding(model).flatMap(\.actions).map(\.id)), ["addItems", "newAlbum", "newSmartAlbum"])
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

    func testAlbumsAreCopiedMovedAndPastedLikeFolders() async throws {
        let files = try await save(["a.txt"])
        model.createAlbum("One", parent: nil, adding: files); model.createAlbum("Two", parent: nil)
        model.show(.albums); try await model.settled()
        let one = try XCTUnwrap(model.visible.first { $0.name == "One" })
        XCTAssertFalse(model.pasteReady)
        model.copyToClipboard([one], cut: false)
        XCTAssertTrue(model.pasteReady, "the top level takes albums")
        model.source.paste(); try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["One", "One (1)", "Two"])
        model.copyToClipboard([one], cut: true)
        let two = try await open("Two")
        model.source.paste(); try await model.settled()
        XCTAssertEqual(model.playlists.first { $0.name == "One" }?.parentID, two)
        XCTAssertNil(model.clipboard)
        XCTAssertEqual(model.visible.map(\.name), ["One"])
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
