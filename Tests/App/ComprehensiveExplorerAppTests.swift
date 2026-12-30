import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// Public-only, real AppModel, disk, archive and picker entry points. Every test gets a new home.
@MainActor final class ComprehensiveExplorerAppTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ExplorerWorkflows-" + UUID().uuidString)
        model = AppModel.testing(root); await model.start()
    }
    override func tearDown() async throws {
        model.closePreview(); model.stage.closeAll(); await model.playlistSave?.value
        model = nil; try? FileManager.default.removeItem(at: root)
    }

    private func make(_ text: String, _ name: String, in folder: String) async throws -> String {
        try await model.publicStore.save(Data(text.utf8), named: name, in: folder)
    }
    private func bytes(_ path: String) throws -> Data { try Data(contentsOf: model.publicStore.fileURL(path)) }
    private func entry(_ path: String) async throws -> ExplorerEntry {
        let all = try await model.publicStore.list(PublicStore.parent(of: path))
        return AppModel.entry(try XCTUnwrap(all.first { $0.path == path }))
    }
    private func listing(_ p: LibraryListing) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while p.loading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertFalse(p.loading); XCTAssertNil(p.failure)
    }
    private func answer(_ choice: ConflictPolicy?) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while model.conflict == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        _ = try XCTUnwrap(model.conflict, "Expected to see a collision question")
        model.answerConflict(choice); try await model.settled()
    }

    func testFolderOnlySearchBuildsRealBreadcrumbsAndLeavesUnderlyingExplorerWhereItWas() async throws {
        let trip = try await model.publicStore.createFolder("Research", in: "Projects")
        let north = try await model.publicStore.createFolder("North term", in: trip)
        _ = try await make("Name match is a document, not a destination", "North term.txt", in: "Downloads")
        _ = try await make("inside", "Outline.txt", in: north)
        model.openStandardFolder("Documents"); try await model.settled()
        let picker = LibraryListing(model: model, mode: .foldersOnly, isPrivate: false)
        defer { picker.stop() }
        picker.start(); try await listing(picker)
        picker.everywhere = true; picker.query = "North term"; try await listing(picker)
        XCTAssertEqual(picker.items.map(\.publicPath), [north])
        picker.enter(try XCTUnwrap(picker.items.first)); try await listing(picker)
        XCTAssertEqual(picker.folders.map(\.name), ["Projects", "Research", "North term"])
        XCTAssertTrue(picker.items.isEmpty, "A text document may not be picked as a destination folder")
        XCTAssertTrue(picker.query.isEmpty); XCTAssertFalse(picker.everywhere)
        picker.go(to: 0); try await listing(picker)
        XCTAssertEqual(picker.folders.map(\.name), ["Projects"]); XCTAssertEqual(picker.items.map(\.name), ["Research"])
        picker.go(to: -1); try await listing(picker)
        XCTAssertTrue(picker.folders.isEmpty); XCTAssertTrue(picker.items.contains { $0.name == "Projects" })
        XCTAssertEqual(model.publicFolder, "Documents"); XCTAssertTrue(model.selection.isEmpty)
    }

    func testCoverPickerFiltersFileKindsWhileMultiplePickerShowsMixedRows() async throws {
        let folder = try await model.publicStore.createFolder("Candidates", in: "Documents")
        _ = try await model.publicStore.createFolder("Nested", in: folder)
        for n in ["A.jpg", "B.mp4", "C.txt", "D.zip"] { _ = try await make(n, n, in: folder) }
        for (mode, expected) in [
            (LibraryFilePicker.Mode.visual, Set(["Nested","A.jpg","B.mp4"])),
            (.multiple, Set(["Nested","A.jpg","B.mp4","C.txt","D.zip"])),
            (.foldersOnly, Set(["Nested"]))
        ] {
            let picker = LibraryListing(model: model, mode: mode, isPrivate: false)
            defer { picker.stop() }
            picker.start(); try await listing(picker)
            for n in ["Documents", "Candidates"] {
                picker.enter(try XCTUnwrap(picker.items.first { $0.name == n })); try await listing(picker)
            }
            XCTAssertEqual(Set(picker.items.map(\.name)), expected)
            let nested = try XCTUnwrap(picker.items.first { $0.name == "Nested" })
            XCTAssertEqual(mode.allows(nested), mode.folders, "Navigating into a folder is separate from choosing the folder")
            picker.query = "No match for this query"; try await listing(picker); XCTAssertTrue(picker.items.isEmpty)
            picker.query = ""; try await listing(picker); XCTAssertEqual(Set(picker.items.map(\.name)), expected)
        }
    }

    func testKeepBothAndSkipOnSeparateCopiesLeaveBothSourcesAndUndoOnlyActualWrites() async throws {
        let clashing = try await make("incoming", "Same.txt", in: "Documents")
        let other = try await make("second", "Different.txt", in: "Documents")
        let resident = try await make("resident", "Same.txt", in: "Projects")
        let a = try await entry(clashing), b = try await entry(other)
        model.transfer([a,b], to: .publicFolder("Projects"), copy: true)
        try await answer(.skip)
        XCTAssertEqual(try bytes(resident), Data("resident".utf8)); XCTAssertEqual(try bytes("Projects/Different.txt"), Data("second".utf8))
        model.undo(); try await model.settled()
        var live = try await model.publicStore.list("Projects")
        XCTAssertEqual(live.map(\.path), [resident])
        model.transfer([a], to: .publicFolder("Projects"), copy: true)
        try await answer(.keepBoth)
        live = try await model.publicStore.list("Projects"); XCTAssertEqual(live.count, 2)
        let kept = try XCTUnwrap(live.first { $0.path != resident })
        XCTAssertEqual(try bytes(kept.path), Data("incoming".utf8))
        model.undo(); try await model.settled()
        live = try await model.publicStore.list("Projects"); XCTAssertEqual(live.map(\.path), [resident])
        model.redo(); try await model.settled()
        live = try await model.publicStore.list("Projects"); XCTAssertEqual(Set(live.map(\.path)), [resident,kept.path])
        XCTAssertEqual(try bytes(kept.path), Data("incoming".utf8)); XCTAssertEqual(try bytes(clashing), Data("incoming".utf8))
        XCTAssertEqual(try bytes(other), Data("second".utf8)); XCTAssertEqual(try bytes(resident), Data("resident".utf8))
    }

    func testCancelMixedMovePreservesEverySourceAndDoesNotCreateAnUndoStep() async throws {
        let a = try await make("A", "conflict.txt", in: "Documents"), b = try await make("B", "new.txt", in: "Documents")
        let resident = try await make("C", "conflict.txt", in: "Projects")
        let first = try await entry(a), second = try await entry(b)
        let originalUndo = model.undoTitle
        model.transfer([first,second], to: .publicFolder("Projects"), copy: false); try await answer(nil)
        let target = try await model.publicStore.list("Projects"), trash = try await model.publicStore.trashedItems()
        XCTAssertEqual(target.map(\.path), [resident]); XCTAssertTrue(trash.isEmpty); XCTAssertEqual(model.undoTitle, originalUndo)
        XCTAssertEqual(try bytes(a), Data("A".utf8)); XCTAssertEqual(try bytes(b), Data("B".utf8)); XCTAssertEqual(try bytes(resident), Data("C".utf8))
    }

    func testOneDocumentInTwoAlbumsRetainsBothAliasesAfterSavingAndReopening() async throws {
        let path = try await make("before", "Field.txt", in: "Projects")
        let row = try await entry(path), ref = try XCTUnwrap(model.albumReference(row))
        let a = try XCTUnwrap(model.createAlbum("Expedition", parent: nil, adding: [row]))
        let b = try XCTUnwrap(model.createAlbum("Plans", parent: nil, adding: [row]))
        model.styleAlbumItem(ref, in: a) { $0.alias = "Trip diary" }
        model.styleAlbumItem(ref, in: b) { $0.alias = "Planning note" }
        await model.playlistSave?.value
        let original = try await model.open(row); model.presentPreview(original)
        let draft = TextDraft(original); await draft.load(model); XCTAssertTrue(draft.loaded)
        let edited = "Route 2\nطريق العودة\nCafe\u{301}."
        draft.text = edited; draft.save(model); try await model.settled(); await model.playlistSave?.value
        XCTAssertFalse(draft.unsaved); XCTAssertEqual(try bytes(path), Data(edited.utf8)); model.closePreview()
        let reopened = AppModel.testing(root); await reopened.start(); await reopened.loadPlaylists()
        for (id, name) in [(a,"Trip diary"),(b,"Planning note")] {
            reopened.navigateToAlbum(id); try await reopened.settled()
            XCTAssertEqual(reopened.visible.count, 1)
            let member = try XCTUnwrap(reopened.visible.first)
            XCTAssertEqual(member.displayedName, name); XCTAssertEqual(member.publicPath, path)
            let resolved = try await reopened.original(of: member)
            XCTAssertEqual(resolved.name, "Field.txt"); XCTAssertEqual(resolved.publicPath, path)
            XCTAssertEqual(resolved.publicIdentity, PublicFileIdentity.read(try reopened.publicStore.fileURL(path)))
        }
    }

    func testTextConflictSaveCopyKeepsOutsideRevisionAndReopensExactMixedDirectionBytes() async throws {
        let p = try await make("Original", "Travel.md", in: "Documents")
        let row = try await entry(p), f = try await model.open(row); model.presentPreview(f)
        let draft = TextDraft(f); await draft.load(model)
        let mine = "First\r\nالطريق ٣\nCafe\u{301} 👋"
        draft.text = mine
        _ = try await model.publicStore.writeText("Independent edit", path: p)
        draft.save(model); try await model.settled()
        XCTAssertTrue(draft.clash); XCTAssertTrue(draft.unsaved); XCTAssertEqual(try bytes(p), Data("Independent edit".utf8))
        draft.saveCopy(model); try await model.settled(); XCTAssertFalse(draft.unsaved)
        let copy = "Documents/Travel (my version).md"
        XCTAssertEqual(try bytes(copy), Data(mine.utf8)); model.closePreview()
        let second = try await model.open(try await entry(copy)); model.presentPreview(second)
        let reloaded = TextDraft(second); await reloaded.load(model)
        XCTAssertTrue(reloaded.loaded); XCTAssertFalse(reloaded.unsaved); XCTAssertEqual(Data(reloaded.text.utf8), Data(mine.utf8))
        XCTAssertEqual(try bytes(p), Data("Independent edit".utf8))
    }

    func testTrashUndoRedoShowsOneRestoredOriginalInAlbumAndLeavesUnrelatedLibraryFile() async throws {
        let p = try await make("original", "Memo.txt", in: "Projects")
        let bystander = try await make("untouched", "Memo.txt", in: "Documents")
        let row = try await entry(p)
        let id = try XCTUnwrap(model.createAlbum("Work", parent: nil, adding: [row]))
        await model.playlistSave?.value
        let albumBefore = try XCTUnwrap(model.playlists.first { $0.id == id })
        model.moveToTrash([row]); try await model.settled()
        let hidden = try await model.albumEntries(albumBefore); XCTAssertTrue(hidden.isEmpty)
        model.undo(); try await model.settled()
        let current = try XCTUnwrap(model.playlists.first { $0.id == id })
        let restored = try await model.albumEntries(current); XCTAssertEqual(restored.map(\.publicPath), [p])
        XCTAssertEqual(try bytes(p), Data("original".utf8))
        model.redo(); try await model.settled()
        let again = try await model.albumEntries(current); XCTAssertTrue(again.isEmpty)
        let trash = try await model.publicStore.trashedItems(); XCTAssertEqual(trash.map(\.originalPath), [p])
        XCTAssertEqual(try bytes(bystander), Data("untouched".utf8))
    }

    func testZipTwoSameNamedSearchResultsListAndExtractBothPayloadsWithoutOverwriting() async throws {
        let left = try await make("Left", "Readme.txt", in: "Documents")
        let right = try await make("Right", "Readme.txt", in: "Projects")
        let packed = try await model.publicStore.compressPublication([left,right], in: "Downloads", name: "Bundle.zip")
        let row = try await entry(packed.path)
        let file = try await model.open(row)
        let listing = try ArchiveEngine.contents(file); XCTAssertNil(listing.damage)
        let files = try XCTUnwrap(listing.members).filter { !$0.folder && $0.path.hasSuffix(".txt") }
        XCTAssertEqual(files.count, 2); XCTAssertEqual(Set(files.map(\.path)).count, 2)
        let destination = root.appendingPathComponent("Unpacked")
        let url = try model.publicStore.fileURL(packed.path)
        let result = try ArchiveEngine.extract(url: url, destination: destination)
        XCTAssertTrue(result.whole); XCTAssertTrue(result.damaged.isEmpty); XCTAssertTrue(result.skipped.isEmpty)
        let read = try files.map { try Data(contentsOf: destination.appendingPathComponent($0.path)) }
        XCTAssertEqual(Set(read), [Data("Left".utf8), Data("Right".utf8)])
        XCTAssertThrowsError(try ArchiveEngine.extract(url: url, destination: destination)) { XCTAssertEqual($0 as? FMError, .nameTaken) }
        XCTAssertEqual(try files.map { try Data(contentsOf: destination.appendingPathComponent($0.path)) }, read)
        XCTAssertEqual(try bytes(left), Data("Left".utf8)); XCTAssertEqual(try bytes(right), Data("Right".utf8))
    }

    func testFilteredSelectAllThenDeleteUndoRedoTouchesOnlyTheDisplayedFiles() async throws {
        let a = try await make("Alpha", "needle A.txt", in: "Projects")
        let b = try await make("Beta", "needle B.txt", in: "Projects")
        let c = try await make("Not selected", "other.txt", in: "Projects")
        model.openStandardFolder("Projects"); try await model.settled()
        model.search = "needle"; try await model.settled(); XCTAssertEqual(Set(model.visible.map(\.name)), ["needle A.txt","needle B.txt"])
        model.selectAll(); let chosen = model.selectedEntries; XCTAssertEqual(Set(chosen.compactMap(\.publicPath)), [a,b])
        model.moveToTrash(chosen); try await model.settled()
        model.clearSearch(); try await model.settled(); XCTAssertEqual(model.visible.map(\.publicPath), [c])
        model.undo(); try await model.settled(); XCTAssertEqual(Set(model.visible.compactMap(\.publicPath)), [a,b,c])
        model.redo(); try await model.settled(); XCTAssertEqual(model.visible.map(\.publicPath), [c])
        XCTAssertEqual(try bytes(c), Data("Not selected".utf8))
    }
}
