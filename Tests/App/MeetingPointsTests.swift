import XCTest
@testable import FileManager
import FileManagerCore

/// Where two areas meet: Undo after something else changed, media whose file is renamed, text when the app is ended.
@MainActor final class MeetingPointsTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("Meeting-" + UUID().uuidString) }
    override func tearDown() async throws { PrivacyShield.shared.hide(); try? FileManager.default.removeItem(at: root) }

    private func model() async throws -> AppModel { let model = AppModel.testing(root); await model.start(); return model }
    private func entry(_ model: AppModel, _ path: String) throws -> ExplorerEntry {
        let name = AppModel.name(of: path)
        return ExplorerEntry(id: path, name: name, kind: FileKind(extension: ExplorerArrangement.pathExtension(name)), size: 1, modified: Date(), publicPath: path,
                             publicIdentity: PublicFileIdentity.read(try model.publicStore.fileURL(path)))
    }
    private func text(_ model: AppModel, _ path: String) -> String? { (try? model.publicStore.fileURL(path)).flatMap { try? String(contentsOf: $0, encoding: .utf8) } }

    func testTwoQuickUndosRunInOrder() async throws {
        let model = try await model()
        try await model.publicStore.createText("n", path: "Documents/n.txt")
        model.rename(try entry(model, "Documents/n.txt"), to: "m.txt"); try await model.settled()
        model.transfer([try entry(model, "Documents/m.txt")], to: .publicFolder("Projects"), copy: false); try await model.settled()
        model.undo(); model.undo()
        try await model.settled()
        XCTAssertEqual(text(model, "Documents/n.txt"), "n"); XCTAssertNil(model.notice); XCTAssertNil(model.undoTitle)
    }
    func testAStepThatCannotBeUndoneDoesNotBlockOlderOnes() async throws {
        let model = try await model()
        try await model.publicStore.createText("a", path: "Documents/a.txt")
        model.rename(try entry(model, "Documents/a.txt"), to: "b.txt"); try await model.settled()
        let made = try await model.publicStore.savePublication(Data("ours".utf8), named: "new.txt", in: "Documents")
        model.recordUndo("Paste", privateLibrary: false, [.publicAdded([made.path])], publicIdentities: [made.path: made.identity])
        // Another app puts its own file in the place.
        let url = try model.publicStore.fileURL(made.path)
        try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("kept")); try Data("theirs".utf8).write(to: url)
        model.undo(); try await model.settled()
        XCTAssertNotNil(model.notice); XCTAssertEqual(model.undoTitle, "Undo Paste")
        model.undo(); try await model.settled()
        XCTAssertEqual(text(model, made.path), "theirs"); XCTAssertEqual(model.undoTitle, "Undo Rename")
        model.undo(); try await model.settled()
        XCTAssertEqual(text(model, "Documents/a.txt"), "a")
    }
    func testUndoStillKnowsATextThatWasSavedSince() async throws {
        let model = try await model()
        let made = try await model.publicStore.savePublication(Data("one".utf8), named: "note.txt", in: "Documents")
        model.recordUndo("Paste", privateLibrary: false, [.publicAdded([made.path])], publicIdentities: [made.path: made.identity])
        let file = try await model.open(try entry(model, made.path)); model.presentPreview(file)
        let draft = TextDraft(file); await draft.load(model)
        draft.text = "two"; draft.save(model); try await model.settled()
        XCTAssertEqual(text(model, made.path), "two")
        draft.text = "three"
        model.undo(); try await model.settled(); await model.center.rescues?.value
        XCTAssertNil(text(model, made.path)); XCTAssertNil(model.opened)
        XCTAssertEqual(text(model, "Documents/Recovered note.txt"), "three", "what was not saved is kept")
    }
    func testAFileThatPlaysIsFollowedWhenItIsRenamed() async throws {
        let model = try await model()
        for name in ["one.jpg", "two.jpg"] { try Data([1]).write(to: model.publicStore.fileURL("Pictures/" + name)) }
        let first = try entry(model, "Pictures/one.jpg"), second = try entry(model, "Pictures/two.jpg")
        defer { model.stage.closeAll() }
        model.stage.open(try await model.open(first), queue: [first, second], asPicture: true)
        let item = try XCTUnwrap(model.stage.items.values.first)
        model.batchRename([(entry: first, name: "eins.jpg"), (entry: second, name: "zwei.jpg")]); try await model.settled()
        XCTAssertEqual(item.file.entry.publicPath, "Pictures/eins.jpg"); XCTAssertEqual(item.file.url?.lastPathComponent, "eins.jpg")
        await model.stage.following?.value
        XCTAssertEqual(item.queue.map(\.name), ["eins.jpg", "zwei.jpg"]); XCTAssertEqual(model.stage.queuePosition(for: item), 0)
        model.stage.close(matching: { $0.id == "Pictures/eins.jpg" })
        XCTAssertTrue(model.stage.items.isEmpty, "deleted under its new name, it closes")
    }
    /// The folder is renamed, or the source deleted, while an hour's export runs.
    func testAnExportWhoseSourceIsGoneIsStillSaved() async throws {
        let model = try await model()
        let source = ExplorerEntry(id: "Documents/Gone/film.mp4", name: "film.mp4", kind: .video, size: 1, modified: Date(), publicPath: "Documents/Gone/film.mp4")
        let made = root.appendingPathComponent("made.bin"); try Data("made".utf8).write(to: made)
        try await model.saveGeneratedFile(made, name: "film new.mp4", source: source, session: nil)
        XCTAssertEqual(text(model, "Downloads/film new.mp4"), "made"); XCTAssertNotNil(model.notice)
        try await model.openTestVault()
        let folder = try await model.vault.createFolder(name: "Films", parent: nil)
        let film = try await model.vault.importData(Data([1]), name: "a.mp4", parent: folder.id)
        try await model.vault.moveToTrash([folder.id])
        try await model.saveGeneratedData(Data([2]), name: "a new.mp4", source: AppModel.entry(film), session: model.privateAlbumSession)
        let top = try await model.vault.list(parent: nil).map(\.name)
        XCTAssertEqual(top, ["a new.mp4"])
        model.lock(); await model.pendingLock?.value
    }
    /// iPadOS ends the app while it is away, first with the library open, then with it locked.
    func testUnsavedTextSurvivesTheEndOfTheApp() async throws {
        let keys = MemoryDeviceKeyStore(), first = AppModel.testing(root, keys: keys); await first.start()
        try await first.publicStore.createText("start", path: "Documents/note.txt")
        first.presentPreview(try await first.open(try entry(first, "Documents/note.txt"))); first.previewWorkspace.note = "typed"
        try await first.openTestVault()
        let item = try await first.vault.createText(name: "Diary.txt", text: "old", parent: nil)
        first.presentPreview(try await first.open(AppModel.entry(item))); first.previewWorkspace.note = "secret"
        first.privacyTimeout = .never
        first.sceneBackground(); await first.center.unsavedSave?.value
        let kept = root.appendingPathComponent("System Resources/Unsaved Text.json")
        XCTAssertEqual(UnsavedTexts.read(kept)?.texts, [.init(path: "Documents/note.txt", text: "typed")])
        XCTAssertFalse(String(decoding: try Data(contentsOf: kept), as: UTF8.self).contains("Diary"))
        first.lock(); await first.pendingLock?.value

        let second = AppModel.testing(root, keys: keys); await second.start(); await second.center.rescues?.value
        XCTAssertEqual(text(second, "Documents/Recovered note.txt"), "typed")
        await second.becomeActive(); second.sceneBackground(); await second.center.unsavedSave?.value
        XCTAssertEqual(UnsavedTexts.read(kept)?.sealed.count, 1, "the library has not been opened yet")
        await second.becomeActive()
        try await second.unlock("2468")
        let names = try await second.vault.allFiles().map(\.name)
        XCTAssertTrue(names.contains("Recovered Diary.txt"), "\(names)")
        await second.center.unsavedSave?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
        second.lock(); await second.pendingLock?.value
    }
}
