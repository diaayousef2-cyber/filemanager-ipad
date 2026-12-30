import XCTest
import UIKit
@testable import FileManager
import FileManagerCore

/// The places the explorer shows (folders, albums, search), what dropping does between them, and the list that
/// follows their changes row by row.
@MainActor final class ListingSourceTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("Listing-" + UUID().uuidString) }
    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.set(SortKey.name.rawValue, forKey: "sort"); UserDefaults.standard.set(true, forKey: "groupByKind")
    }
    private func file(_ name: String, in album: UUID? = nil, ref: PlaylistReference? = nil) -> ExplorerEntry {
        var entry = ExplorerEntry(id: "Projects/" + name, name: name, kind: FileKind(extension: ExplorerArrangement.pathExtension(name)), size: 1, modified: .distantPast, publicPath: "Projects/" + name)
        entry.presentationAlbumID = album; entry.albumRef = ref
        return entry
    }

    // MARK: Entries

    func testRareFieldsKeepTheirValuesAndCostNothingWhenUnused() {
        var entry = file("a.mp4")
        let plain = entry
        entry.thumbnail = nil; entry.albumBound = false
        XCTAssertEqual(entry, plain); XCTAssertEqual(entry.hashValue, plain.hashValue)
        entry.albumTitle = "Title"; entry.annotation = ItemAnnotation(note: "note")
        var copy = entry; copy.albumTitle = nil
        XCTAssertEqual(entry.displayedName, "Title"); XCTAssertEqual(copy.displayedName, "a.mp4"); XCTAssertEqual(copy.searchableNote, "note")
        copy.annotation = nil
        XCTAssertEqual(copy, plain, "an entry without its rare fields is the plain one again")
        XCTAssertLessThan(MemoryLayout<ExplorerEntry>.stride, 420)
    }

    // MARK: Dropping

    func testWhatDroppingDoesBetweenFoldersAndAlbums() {
        let album = UUID(), other = UUID()
        let real = file("a.mp4"), member = file("a.mp4", in: album, ref: PlaylistReference(path: "Projects/a.mp4"))
        let nested = AlbumSource.row(FileAlbum(name: "Nested"), in: album)
        func effect(_ rows: [ExplorerEntry], on target: DropTarget) -> DropEffect { DropEffect.of(rows, pointed: target, open: nil, canArrange: true) }
        XCTAssertEqual(effect([real], on: .album(album)), .copy(.album(album)), "files join an album and stay in their folder")
        XCTAssertEqual(effect([member], on: .album(other)), .move(.album(other)))
        XCTAssertEqual(effect([member], on: .folder(.publicFolder("Documents"))), .copy(.folder(.publicFolder("Documents"))), "out of an album the original is copied, never moved")
        XCTAssertEqual(effect([member], on: .trash), .none, "an album item is removed, not deleted, and never by a drop")
        XCTAssertEqual(effect([real], on: .trash), .move(.trash))
        XCTAssertEqual(effect([nested], on: .folder(.publicFolder(""))), .none)
        XCTAssertEqual(effect([nested], on: .album(nil)), .move(.album(nil)), "out to the top level")
        XCTAssertEqual(effect([real], on: .album(nil)), .none, "the top level holds albums only")
        XCTAssertEqual(DropEffect.of([member], pointed: nil, open: .album(album), canArrange: true), .arrange)
        XCTAssertEqual(DropEffect.of([member], pointed: nil, open: .album(album), canArrange: false), .none)
    }

    // MARK: Albums

    func testAnAlbumListsArrangesSortsAndRemovesLikeAFolder() async throws {
        let model = AppModel.testing(root); await model.start()
        model.groupByKind = false
        for name in ["b.txt", "a.txt", "c.txt"] { _ = try await model.publicStore.save(Data(name.utf8), named: name, in: "Projects") }
        model.openStandardFolder("Projects"); try await model.settled()
        let files = try ["c.txt", "a.txt", "b.txt"].map { name in try XCTUnwrap(model.entries.first { $0.name == name }) }
        model.createAlbum("Album", parent: nil, adding: files)
        let id = try XCTUnwrap(model.playlists.first?.id)
        model.createAlbum("Nested", parent: id)
        model.openAlbum(AlbumSource.row(try XCTUnwrap(model.playlists.first), in: nil)); try await model.settled()
        func names() -> [String] { model.visible.map(\.displayedName) }
        XCTAssertEqual(names(), ["Nested", "c.txt", "a.txt", "b.txt"], "nested albums first, then the album's own order")
        XCTAssertEqual(model.title, "Album"); XCTAssertEqual(model.place.path.map(\.title), ["My Files", "Albums", "Album"])
        XCTAssertFalse(model.canCreate); XCTAssertTrue(model.canArrange)

        model.reorder([files[2].id], before: files[0].id); try await model.settled()
        XCTAssertEqual(names(), ["Nested", "b.txt", "c.txt", "a.txt"])
        XCTAssertEqual(model.playlists.first?.entries.map(\.path), ["Projects/b.txt", "Projects/c.txt", "Projects/a.txt"])
        // A title given in the album decides its place by name.
        let first = try XCTUnwrap(model.visible.first { $0.name == "b.txt" })
        model.renameAlbumItem(try XCTUnwrap(first.albumRef), in: id, to: "z.txt")
        model.display.sort = .name
        await model.refresh(); try await model.settled()
        XCTAssertEqual(names(), ["Nested", "a.txt", "c.txt", "z.txt"]); XCTAssertEqual(model.sort, .name, "an album keeps its own sort")
        // Removing keeps the original.
        model.source.remove([try XCTUnwrap(model.visible.first { $0.name == "b.txt" })])
        await model.refresh(); try await model.settled()
        XCTAssertEqual(names(), ["Nested", "a.txt", "c.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: try model.publicStore.fileURL("Projects/b.txt").path))
        // Back leads to the folder, up leads to all albums.
        model.up(); try await model.settled()
        XCTAssertEqual(names(), ["Album"]); XCTAssertEqual(model.title, "Albums")
        model.up(); try await model.settled()
        XCTAssertEqual(model.destination, .files); XCTAssertTrue(model.atLibraryRoot)
        // An album deleted meanwhile gives way to the one around it.
        model.openAlbum(AlbumSource.row(try XCTUnwrap(model.playlists.first { $0.name == "Nested" }), in: id)); try await model.settled()
        XCTAssertEqual(model.breadcrumbs.count, 2)
        model.removeAlbums([try XCTUnwrap(model.breadcrumbs.last?.albumID)]); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.title, "Album"); model.toasts.dismiss()
    }
    func testArrangingAnAlbumKeepsMissingItemsInTheirPlaces() {
        let refs = "abcde".map { PlaylistReference(path: String($0)) }
        // b and d are in Recently Deleted: not shown, not lost.
        XCTAssertEqual(AlbumSource.merged(refs, [refs[4], refs[0], refs[2]]).compactMap(\.path), ["e", "b", "a", "d", "c"])
        XCTAssertEqual(AlbumSource.merged(refs, []), refs)
        XCTAssertEqual(AlbumSource.merged(refs, [refs[0], refs[0]]), refs, "a doubled reference changes nothing")
    }

    // MARK: Folders

    func testAFolderDeletedElsewhereGivesWayToItsParent() async throws {
        let model = AppModel.testing(root); await model.start()
        let folder = try await model.publicStore.createFolder("Inner", in: "Projects")
        _ = try await model.publicStore.createFolder("Deep", in: folder)
        model.openStandardFolder("Projects"); try await model.settled()
        model.openFolder(try XCTUnwrap(model.visible.first { $0.name == "Inner" })); try await model.settled()
        model.openFolder(try XCTUnwrap(model.visible.first { $0.name == "Deep" })); try await model.settled()
        XCTAssertEqual(model.publicFolder, folder + "/Deep")
        try FileManager.default.removeItem(at: model.publicStore.fileURL(folder))
        await model.refresh(); try await model.settled()
        XCTAssertEqual(model.publicFolder, "Projects"); XCTAssertNil(model.notice); XCTAssertNil(model.listingFailure)
        XCTAssertEqual(model.toast?.text, "“Inner” is no longer here.")
    }
    func testReadingTheSameRowsAgainShowsNothingNew() async throws {
        let model = AppModel.testing(root); await model.start()
        _ = try await model.publicStore.save(Data([1]), named: "a.txt", in: "Projects")
        model.openStandardFolder("Projects"); try await model.settled()
        let revision = model.listing.revision
        await model.refresh(); await model.refresh(); try await model.settled()
        XCTAssertEqual(model.listing.revision, revision)
        _ = try await model.publicStore.save(Data([1]), named: "b.txt", in: "Projects")
        await model.refresh(); try await model.settled()
        XCTAssertEqual(model.listing.step?.from, revision); XCTAssertEqual(model.listing.step?.change.inserted.count, 1)
    }
    func testUndoOfTheFirstDragBringsBackSortAndEarlierOrder() async throws {
        let model = AppModel.testing(root); await model.start()
        model.groupByKind = false; model.sort = .manual
        for name in ["a.txt", "b.txt", "c.txt"] { _ = try await model.publicStore.save(Data([1]), named: name, in: "Projects") }
        model.openStandardFolder("Projects"); try await model.settled()
        func names() -> [String] { model.visible.map(\.name) }
        func id(_ name: String) -> String { "Projects/" + name }
        model.reorder([id("c.txt")], before: id("a.txt")); try await model.settled()
        XCTAssertEqual(names(), ["c.txt", "a.txt", "b.txt"])
        model.sort = .name; try await model.settled()
        model.reorder([id("b.txt")], before: id("a.txt")); try await model.settled()
        XCTAssertEqual(names(), ["b.txt", "a.txt", "c.txt"]); XCTAssertEqual(model.sort, .manual)
        try XCTUnwrap(model.toast?.action)(); try await model.settled()
        XCTAssertEqual(model.sort, .name); XCTAssertEqual(names(), ["a.txt", "b.txt", "c.txt"])
        await model.folderOrder.pendingWrite?.value
        model.sort = .manual; try await model.settled()
        XCTAssertEqual(names(), ["c.txt", "a.txt", "b.txt"], "the order from before the drag is still kept")
    }

    // MARK: The list

    /// Scrolled, the bar names the type of the files under it; at the top it names nothing. A click with Command held chooses a
    /// folder and does not open it.
    func testTheBarNamesTheFilesUnderItAndCommandChooses() async throws {
        let model = AppModel.testing(root); await model.start(); try await model.settled()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
        let coordinator = ExplorerCoordinator(model: model), view = coordinator.makeView()
        defer { coordinator.tearDown(); window.isHidden = true }
        view.frame = window.bounds
        let controller = UIViewController(); controller.view.addSubview(view)
        window.rootViewController = controller; window.isHidden = false
        let list = try XCTUnwrap(view.subviews.compactMap { $0 as? ExplorerUICollectionView }.first)
        var state = ExplorerCollectionState(); state.context = model.listingContext; state.listing = model.listing
        coordinator.update(state); list.layoutIfNeeded()
        let folder = try XCTUnwrap(model.visible.first { $0.name == "Projects" })
        coordinator.choosing = true
        coordinator.openTapped(try XCTUnwrap(coordinator.indexPath(for: folder.id)))
        for _ in 0..<100 where !model.selecting { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.selecting); XCTAssertEqual(model.selection, [folder.id]); XCTAssertEqual(model.publicFolder, "")

        let items = (0..<120).map { ExplorerEntry(id: "i\($0)", name: "Item \($0)", kind: $0 < 60 ? .image : .video, size: 1, modified: .distantPast, publicPath: "i\($0)") }
        let arranged = try ExplorerArrangement.arrange(items, query: ItemQuery(), options: .init(sort: .name, grouping: .kind), manual: [:])
        var listing = ExplorerListing(context: state.context, items: arranged.items, sections: arranged.sections)
        for (position, item) in listing.items.enumerated() { listing.index[item.id] = position }
        listing.revision = state.listing.revision + 1; state.listing = listing
        coordinator.update(state); list.layoutIfNeeded()
        for (section, info) in arranged.sections.enumerated() {
            list.scrollToItem(at: IndexPath(item: 30, section: section), at: .top, animated: false); list.layoutIfNeeded(); coordinator.followScroll()
            XCTAssertTrue(coordinator.header.gone); XCTAssertEqual(coordinator.header.files?.kind, info.kind); XCTAssertEqual(coordinator.header.files?.count, 60)
        }
        list.setContentOffset(CGPoint(x: 0, y: -list.adjustedContentInset.top), animated: false); list.layoutIfNeeded(); coordinator.followScroll()
        XCTAssertFalse(coordinator.header.gone)
    }

    /// Hundreds of small and large changes in a real collection view: its counts always agree with the listing, in
    /// both layouts, with folded sections, and nothing throws.
    func testTheListFollowsEveryChange() async throws {
        let model = AppModel.testing(root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
        let coordinator = ExplorerCoordinator(model: model), view = coordinator.makeView()
        defer { coordinator.tearDown(); window.isHidden = true }
        view.frame = window.bounds
        let controller = UIViewController(); controller.view.addSubview(view)
        window.rootViewController = controller; window.isHidden = false
        let list = try XCTUnwrap(view.subviews.compactMap { $0 as? ExplorerUICollectionView }.first)
        var state = ExplorerCollectionState(); state.context = model.listingContext; state.gallery = true
        var random = SystemRandomNumberGenerator(), revision = 0
        let kinds: [FileKind] = [.folder, .video, .image, .text, .pdf]
        var items = (0..<60).map { ExplorerEntry(id: "i\($0)", name: "Item \($0)", kind: kinds[$0 % kinds.count], size: 1, modified: .distantPast, publicPath: "i\($0)") }
        func publish(_ sort: SortKey) throws {
            let arranged = try ExplorerArrangement.arrange(items, query: ItemQuery(), options: .init(sort: sort, grouping: .kind), manual: Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) }))
            var next = ExplorerListing(context: state.context, items: arranged.items, sections: arranged.sections)
            for (position, item) in next.items.enumerated() { next.index[item.id] = position }
            let old = state.listing
            if old.context == next.context, let change = ListingChange.between(old.state(folded: state.collapsed), next.state(folded: state.collapsed)) {
                next.step = .init(from: old.revision, folded: state.collapsed, change: change)
            }
            revision += 1; next.revision = revision
            state.listing = next
        }
        for round in 0..<240 {
            switch Int.random(in: 0...8, using: &random) {
            case 0: items.insert(ExplorerEntry(id: "n\(round)", name: "New \(round)", kind: kinds.randomElement()!, size: 1, modified: .distantPast, publicPath: "n\(round)"), at: Int.random(in: 0...items.count))
            case 1, 2: if !items.isEmpty { items.remove(at: Int.random(in: 0..<items.count)) }
            case 3: if items.count > 2 { items.insert(items.remove(at: Int.random(in: 0..<items.count)), at: Int.random(in: 0..<items.count)) }
            case 4: if !items.isEmpty { items[Int.random(in: 0..<items.count)].kind = kinds.randomElement()! }
            case 5: items.shuffle()
            case 6: let id = "kind." + kinds.randomElement()!.rawValue; if state.collapsed.remove(id) == nil { state.collapsed.insert(id) }
            case 7: state.layout = state.layout == .grid ? .list : .grid
            default: state.style.tileSize = Double.random(in: 100...320); state.style.selecting.toggle()
            }
            try publish(.manual)
            coordinator.update(state)
            if round % 3 == 0 { list.layoutIfNeeded() }
            if round % 20 == 0 { try await Task.sleep(for: .milliseconds(30)) }
            let map = state.listing.map(folded: state.collapsed)
            XCTAssertEqual(list.numberOfSections, map.sections.count)
            XCTAssertEqual((0..<list.numberOfSections).map(list.numberOfItems(inSection:)), map.sections.map(\.rows.count))
        }
        // Another place: its title without rows, then its rows.
        state.context += "/other"; coordinator.update(state)
        XCTAssertEqual((0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }, 0)
    }
}
