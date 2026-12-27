import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class AlbumAndPickerTests: XCTestCase {
    func testHiddenPreferenceReachesPickerBrowseSearchAndDestinationTree() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let old = model.showHiddenFiles; defer { model.showHiddenFiles = old }
        model.showHiddenFiles = false
        let dir = try model.publicStore.fileURL("Projects/.HiddenNeedle")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data([7]).write(to: dir.appendingPathComponent("Needle.txt"))
        let picker = LibraryListing(model: model, mode: .multiple, isPrivate: false)
        defer { picker.stop() }
        picker.start(); try await untilLoaded(picker)
        picker.enter(try XCTUnwrap(picker.items.first { $0.name == "Projects" })); try await untilLoaded(picker)
        XCTAssertFalse(picker.items.contains { $0.name == ".HiddenNeedle" })
        let tree = FolderTree(model: model)
        tree.expanded.insert("Projects"); await tree.load("Projects")
        XCTAssertFalse(try XCTUnwrap(tree.children["Projects"]).contains { $0.name == ".HiddenNeedle" })
        model.showHiddenFiles = true
        picker.hiddenPreferenceChanged(); try await untilLoaded(picker)
        await tree.refreshPublicVisibility()
        XCTAssertTrue(try XCTUnwrap(tree.children["Projects"]).contains { $0.name == ".HiddenNeedle" })
        let matches = await tree.search("Needle"); XCTAssertEqual(matches.map(\.id), ["Projects/.HiddenNeedle"])
        picker.enter(try XCTUnwrap(picker.items.first { $0.name == ".HiddenNeedle" })); try await untilLoaded(picker)
        XCTAssertEqual(picker.items.map(\.name), ["Needle.txt"])
        picker.everywhere = true; picker.query = "Needle"; try await untilLoaded(picker)
        XCTAssertEqual(Set(picker.items.map(\.name)), [".HiddenNeedle", "Needle.txt"])
        model.showHiddenFiles = false
        picker.hiddenPreferenceChanged(); try await untilLoaded(picker)
        await tree.refreshPublicVisibility()
        XCTAssertEqual(picker.folders.last?.name, "Projects"); XCTAssertTrue(picker.items.isEmpty)
        XCTAssertFalse(tree.isShown("Projects/.HiddenNeedle")); XCTAssertTrue(tree.isShown("Projects"))
    }

    func testAddFromAlbumOrItsPlayerCopiesIndependentArtworkWithoutChangingOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        _ = try await model.publicStore.save(Data([1]), named: "clip.mp4", in: "Projects")
        _ = try await model.publicStore.save(Data([2]), named: "poster.jpg", in: "Projects")
        let files = try await model.publicStore.list("Projects").map(AppModel.entry)
        let clip = try XCTUnwrap(files.first { $0.name == "clip.mp4" }), photo = try XCTUnwrap(files.first { $0.name == "poster.jpg" })
        let ref = try XCTUnwrap(model.albumReference(clip)), picture = try XCTUnwrap(model.albumReference(photo))
        let source = try XCTUnwrap(model.createAlbum("One", parent: nil, adding: [clip]))
        let destination = try XCTUnwrap(model.createAlbum("Two", parent: nil))
        model.styleAlbumItem(ref, in: source) { $0.alias = "My clip"; $0.artwork = AlbumCover(source: picture) }
        let first = try XCTUnwrap(model.playlists.first { $0.id == source })
        let queue = try await model.playlistEntries(first)
        let playing = try XCTUnwrap(queue.first)
        XCTAssertEqual(playing.albumRef, ref); XCTAssertEqual(playing.presentationAlbumID, source)
        model.addToAlbum([playing], id: destination)
        let added = try XCTUnwrap(model.playlists.first { $0.id == destination }?.style(for: ref))
        XCTAssertEqual(added.alias, "My clip"); XCTAssertEqual(added.artwork?.source, picture)
        model.styleAlbumItem(ref, in: destination) { $0.alias = "Here only"; $0.artwork = nil }
        XCTAssertEqual(model.playlists.first { $0.id == source }?.style(for: ref)?.artwork?.source, picture)
        await model.playlistSave?.value
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Projects/clip.mp4")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL("Projects/poster.jpg")), Data([2]))
    }

    // Ordering changed during a global search must apply to the new results, not finish with an older list.
    func testSortWhilePickerSearchIsPendingKeepsTheNewScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        await model.start()
        _ = try await model.publicStore.save(Data("a".utf8), named: "Needle A.txt", in: "Projects")
        _ = try await model.publicStore.save(Data("b".utf8), named: "Needle B.txt", in: "Documents")
        let listing = LibraryListing(model: model, mode: .multiple, isPrivate: false)
        let defaults = UserDefaults.standard, previousSort = defaults.string(forKey: "pickerSort")
        defer { listing.stop(); defaults.set(previousSort, forKey: "pickerSort") }
        listing.sort = .name
        listing.start()
        try await untilLoaded(listing)
        XCTAssertTrue(listing.items.contains { $0.name == "Projects" })
        listing.everywhere = true
        listing.query = "Needle"
        // Same main-actor turn: the debounced read has not started when sort changes.
        listing.ascending = false
        try await untilLoaded(listing)
        XCTAssertEqual(listing.items.map(\.name), ["Needle B.txt", "Needle A.txt"])
        listing.ascending = true
        try await untilLoaded(listing)
        XCTAssertEqual(listing.items.map(\.name), ["Needle A.txt", "Needle B.txt"])
    }

    func testMixedAlbumRemovalWaitsForConfirmationAndUndoesAsOneEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        await model.start()
        _ = try await model.publicStore.save(Data("original".utf8), named: "Letter.txt", in: "Projects")
        model.openStandardFolder("Projects"); try await model.settled()
        let real = try XCTUnwrap(model.entries.first { $0.name == "Letter.txt" })
        let album = try XCTUnwrap(model.createAlbum("Parent", parent: nil, adding: [real]))
        let inner = try XCTUnwrap(model.createAlbum("Child", parent: album))
        model.navigateToAlbum(album); try await model.settled()
        let member = try XCTUnwrap(model.visible.first { $0.name == "Letter.txt" })
        let child = try XCTUnwrap(model.visible.first { $0.albumID == inner })
        let before = model.playlists
        model.source.remove([member, child])
        XCTAssertEqual(model.playlists, before, "Showing a confirmation is not an edit")
        model.question = nil // equivalent to Cancel
        XCTAssertEqual(model.playlists, before)
        model.source.remove([member, child])
        let confirm = try XCTUnwrap(model.question)
        model.question = nil
        confirm.run()
        XCTAssertNil(model.playlists.first { $0.id == inner })
        XCTAssertEqual(model.playlists.first { $0.id == album }?.entries.count, 0)
        model.undo()
        XCTAssertEqual(model.playlists, before, "One Undo restores both the member and the subalbum")
        let content = try Data(contentsOf: model.publicStore.fileURL("Projects/Letter.txt"))
        XCTAssertEqual(content, Data("original".utf8))
        await model.playlistSave?.value
    }

    func testOfflineHTMLDecodesOffTheMainActorAndRefusesBinaryData() async throws {
        let text = "<html><body>Caf\u{e9}</body></html>"
        let data = try XCTUnwrap(text.data(using: .utf16))
        let page = try await BackgroundWork.run { try OfflineHTML.prepare(data) }
        XCTAssertTrue(page.hasPrefix("<meta http-equiv=\"Content-Security-Policy\""))
        XCTAssertTrue(page.hasSuffix(text))
        XCTAssertThrowsError(try OfflineHTML.prepare(Data([0, 255, 254])))
    }

    func testPasteToAlbumShelfIncludesAnAlbumAfterTwoHundredFiles() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let files = (0..<201).map { ExplorerEntry(id: String($0), name: "File", kind: .text, size: 1, modified: .distantPast) }
        let album = FileAlbum(name: "Last")
        let shelf = AlbumSource(model: model)
        model.clipboard = FileClipboard(entries: files, copy: true, vault: false)
        XCTAssertFalse(shelf.abilities.contains(.paste))
        model.clipboard = FileClipboard(entries: files + [AlbumSource.row(album, in: nil)], copy: true, vault: false)
        XCTAssertTrue(shelf.abilities.contains(.paste))
    }

    func testAlbumShelfCanReverseNameOrderWithoutChangingFolderOrAlbumMembership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        await model.start()
        _ = try XCTUnwrap(model.createAlbum("Amber", parent: nil))
        _ = try XCTUnwrap(model.createAlbum("Zinc", parent: nil))
        model.destination = .albums
        await model.refresh(); try await model.settled()
        let before = model.playlists, folderDirection = model.folderDisplay.ascending
        model.display.ascending = false; try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["Zinc", "Amber"])
        XCTAssertEqual(model.playlists, before)
        XCTAssertEqual(model.folderDisplay.ascending, folderDirection)
        model.display.ascending = true; try await model.settled()
        XCTAssertEqual(model.visible.map(\.name), ["Amber", "Zinc"])
        await model.playlistSave?.value
    }

    func testAlbumSettingEditsMergeIndependentWindowChanges() {
        var a = FileAlbum(name: "Shared"), b = a
        let track = PlaylistReference(path: "Music/tune.m4a")
        let first: [AlbumSettingChange] = [.music(track), .mode(.repeatAll), .tint(.pink)]
        let second: [AlbumSettingChange] = [.seconds(19), .live(false)]
        for change in first + second { change.apply(to: &a) }
        for change in second + first { change.apply(to: &b) }
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.music, track); XCTAssertEqual(a.mode, .repeatAll); XCTAssertEqual(a.slides, 19)
        XCTAssertEqual(a.display.tint, .pink); XCTAssertFalse(a.display.liveThumbnails)
        AlbumSettingChange.music(nil).apply(to: &a)
        XCTAssertNil(a.music); XCTAssertEqual(a.display.tint, .pink)
    }

    func testPictureGroupMoveCannotApplyOldOffsetsToDifferentRows() {
        struct Row: Identifiable, Equatable { let id: Int }
        let original = [Row(id: 3), Row(id: 7), Row(id: 9)]
        var changed = [original[1], original[2]]
        XCTAssertFalse(PictureGroupRowEdit.move(&changed, shown: original.map(\.id), from: [2], to: 0))
        XCTAssertEqual(changed.map(\.id), [7, 9])
        let currentIDs = changed.map(\.id)
        XCTAssertFalse(PictureGroupRowEdit.move(&changed, shown: currentIDs, from: [2], to: 0))
        XCTAssertTrue(PictureGroupRowEdit.move(&changed, shown: [7, 9], from: [1], to: 0))
        XCTAssertEqual(changed.map(\.id), [9, 7])
    }

    func testAlbumDestinationMovesMayTargetAChildButNeverPutAnAlbumInsideItself() throws {
        let a = FileAlbum(name: "Parent"), b = FileAlbum(name: "Separate")
        let child = FileAlbum(name: "Child", parentID: a.id)
        let grand = FileAlbum(name: "Grand", parentID: child.id)
        let tree = [grand, b, a, child]
        let movingItems = try AlbumPicker.buildRows(tree, purpose: .moveItems([], from: a.id), privately: false)
        XCTAssertEqual(movingItems.map(\.id), [child.id, grand.id, b.id])
        XCTAssertEqual(movingItems.first?.path, "Parent")
        let movingAlbums = try AlbumPicker.buildRows(tree, purpose: .moveAlbums([a.id]), privately: false)
        XCTAssertEqual(movingAlbums.map(\.id), [b.id])
    }

    func testLargeDisjointDragSlotsRoundTripWithoutLosingRows() throws {
        let count = 200_000, lifted = Array(stride(from: 0, to: count, by: 2))
        let gap = try XCTUnwrap(ReorderGap(section: 1, lifted: lifted, count: count, over: 62_331))
        XCTAssertFalse(gap.still)
        for i in stride(from: 1, to: count, by: 8) { XCTAssertEqual(gap.item(at: gap.place(of: i)), i) }
        XCTAssertNil(gap.item(at: 62_331))
        XCTAssertEqual(gap.before, 2 * 62_331 + 1)
        let contiguous = try XCTUnwrap(ReorderGap(section: 1, lifted: Array(0..<100_000), count: count, over: 0))
        XCTAssertTrue(contiguous.still)
    }

    func testDuplicateReviewUsesEachIdentityOnceEvenWhenItAlsoLooksSimilar() throws {
        func file(_ id: String, _ size: Int64) -> ExplorerEntry { .init(id: id, name: id, kind: .image, size: size, modified: .distantPast) }
        let a = file("a", .max), b = file("b", .max), c = file("c", 7), d = file("d", 7)
        let index = try DuplicateReviewIndex([.init(entries: [a, c], percent: 91, exact: false),
                                              .init(entries: [a, b], percent: 100, exact: true), .init(entries: [c, d], percent: 100, exact: true)])
        XCTAssertEqual(index.exact, 2); XCTAssertEqual(index.extraBytes, .max)
        let selection = try index.selection(["a", "c"])
        XCTAssertEqual(selection.bytes, .max); XCTAssertTrue(selection.safe)
        XCTAssertFalse(try index.selection(["a", "b"]).safe)
        XCTAssertFalse(try index.selection(["deleted-after-scan"]).safe)
        XCTAssertEqual(try index.selection(["d"]).bytes, 7)
    }

    func testInfoTotalsWithAnUnrepresentableSizeStillKeepSelectionFacts() throws {
        let file = ExplorerEntry(id: "huge", name: "huge", kind: .document, size: .max, modified: .distantPast)
        let small = ExplorerEntry(id: "small", name: "small", kind: .text, size: 1, modified: .distantPast)
        var folder = small; folder.id = "folder"; folder.kind = .folder; folder.anchor = true
        let facts = try ExplorerInfoFacts([file, small, folder])
        XCTAssertNil(facts.bytes); XCTAssertTrue(facts.anchor); XCTAssertEqual(facts.folders, 1)
        XCTAssertEqual(try ExplorerInfoFacts([small, folder]).bytes, 1)
    }

    private func untilLoaded(_ listing: LibraryListing) async throws {
        let clock = ContinuousClock(), end = clock.now + .seconds(8)
        while listing.loading {
            guard clock.now < end else { throw NSError(domain: "PickerDidNotSettle", code: 1) }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(listing.failure)
    }
}
