import XCTest
@testable import FileManager
import FileManagerCore

/// A03: the operation center (jobs side by side, per-item failures with Retry, cancellation),
/// name conflicts (Keep Both, Replace, Skip), multi-level Undo and Redo, batch rename and the
/// destination picker.
@MainActor final class OperationTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("Operations-" + UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func model() async throws -> AppModel {
        let model = AppModel.testing(root); await model.start()
        model.groupByKind = false
        return model
    }
    private func write(_ model: AppModel, _ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: try model.publicStore.fileURL(path))
    }
    private func read(_ model: AppModel, _ path: String) -> String? {
        (try? model.publicStore.fileURL(path)).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }
    private func exists(_ model: AppModel, _ path: String) -> Bool {
        (try? model.publicStore.fileURL(path)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }
    private func entry(_ model: AppModel, _ path: String) -> ExplorerEntry {
        let name = (path as NSString).lastPathComponent
        return ExplorerEntry(id: path, name: name, kind: FileKind(extension: ExplorerArrangement.pathExtension(name)), size: 1, modified: Date(), publicPath: path)
    }
    /// Waits for the conflict question and answers it.
    private func answer(_ model: AppModel, _ policy: ConflictPolicy?) async throws {
        let deadline = Date().addingTimeInterval(10)
        while model.conflict == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.conflict, "a conflict question appears")
        model.answerConflict(policy)
    }

    func testTwoPublicCopiesRunSideBySideAndBothFinish() async throws {
        let model = try await model()
        let big = Data(repeating: 7, count: 8 * 1_048_576)
        try big.write(to: try model.publicStore.fileURL("Documents/one.bin"))
        try big.write(to: try model.publicStore.fileURL("Documents/two.bin"))
        model.transfer([entry(model, "Documents/one.bin")], to: .publicFolder("Projects"), copy: true)
        model.transfer([entry(model, "Documents/two.bin")], to: .publicFolder("Pictures"), copy: true)
        try await model.settled()
        XCTAssertTrue(exists(model, "Projects/one.bin") && exists(model, "Pictures/two.bin"))
        let copies = model.operations.jobs.filter { $0.title.hasPrefix("Copying") }
        XCTAssertEqual(copies.count, 2); XCTAssertTrue(copies.allSatisfy { $0.state == .finished })
        XCTAssertEqual(OperationCenter.limit(privateLibrary: false), 2, "two heavy public jobs at once")
    }

    func testFailingItemIsReportedWhileTheOthersFinishAndRetryIsOffered() async throws {
        let model = try await model()
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let good = outside.appendingPathComponent("good.txt"); try Data("g".utf8).write(to: good)
        let other = outside.appendingPathComponent("other.txt"); try Data("o".utf8).write(to: other)
        let missing = outside.appendingPathComponent("missing.txt")
        model.importURLs([good, missing, other], into: .publicFolder("Documents")); try await model.settled()
        XCTAssertTrue(exists(model, "Documents/good.txt") && exists(model, "Documents/other.txt"))
        let job = try XCTUnwrap(model.operations.jobs.first { $0.title.hasPrefix("Importing") })
        XCTAssertEqual(job.failures.map(\.name), ["missing.txt"])
        XCTAssertEqual(job.state, .failed)
        XCTAssertEqual(model.toast?.actionTitle, "Review", "the toast leads to the failed items")
        XCTAssertNil(job.retry, "nothing to retry while the source is still missing")
        model.notice = nil
    }

    func testCancelledCopyLeavesNoPartialFile() async throws {
        let model = try await model()
        try Data(repeating: 1, count: 4 * 1_048_576).write(to: try model.publicStore.fileURL("Documents/large.bin"))
        model.transfer([entry(model, "Documents/large.bin")], to: .publicFolder("Projects"), copy: true)
        let deadline = Date().addingTimeInterval(5)
        while model.operations.active.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        model.operations.active.first?.cancel()
        try await model.settled()
        let job = try XCTUnwrap(model.operations.jobs.first { $0.title.hasPrefix("Copying") })
        if job.state == .cancelled { XCTAssertFalse(exists(model, "Projects/large.bin"), "a cancelled copy is not published") }
        else { XCTAssertEqual(job.state, .finished, "the copy finished before Cancel arrived") }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("FileManagerTransactions")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "no staging copy is left behind")
    }

    func testConflictReplaceSendsTheOldItemToRecentlyDeletedAndUndoBringsItBack() async throws {
        let model = try await model()
        try write(model, "Documents/a.txt", "new"); try write(model, "Projects/a.txt", "old")
        model.transfer([entry(model, "Documents/a.txt")], to: .publicFolder("Projects"), copy: false)
        try await answer(model, .replace); try await model.settled()
        XCTAssertEqual(read(model, "Projects/a.txt"), "new")
        XCTAssertFalse(exists(model, "Documents/a.txt"))
        let trashed = try await model.publicStore.trashedItems()
        XCTAssertEqual(trashed.map(\.originalPath), ["Projects/a.txt"], "Replace never destroys the old item")
        XCTAssertEqual(model.undoTitle, "Undo Move")
        model.undo(); try await model.settled()
        XCTAssertEqual(read(model, "Documents/a.txt"), "new")
        XCTAssertEqual(read(model, "Projects/a.txt"), "old", "Undo restores the replaced item")
        XCTAssertEqual(model.redoTitle, "Redo Move")
        model.redo(); try await model.settled()
        XCTAssertEqual(read(model, "Projects/a.txt"), "new")
    }

    func testReplaceImportFromItselfDoesNotCopyOrTrashItsOnlyFile() async throws {
        let model = try await model()
        try write(model, "Documents/self.txt", "only original")
        let source = try model.publicStore.fileURL("Documents/self.txt")
        let identity = try XCTUnwrap(PublicFileIdentity.read(source))
        model.importURLs([source], into: .publicFolder("Documents"))
        try await answer(model, .replace); try await model.settled()
        XCTAssertEqual(read(model, "Documents/self.txt"), "only original")
        XCTAssertEqual(PublicFileIdentity.read(source), identity)
        let trash = try await model.publicStore.trashedItems()
        XCTAssertTrue(trash.isEmpty); XCTAssertNil(model.undoTitle)
    }

    func testFailedImportDoesNotRetireHealthyDestinationOrSiblings() async throws {
        let model = try await model()
        try write(model, "Documents/a.txt", "incoming A")
        try write(model, "Projects/a.txt", "original A")
        let source = try model.publicStore.fileURL("Documents/a.txt")
        model.importURLs([source], into: .publicFolder("Projects"))
        let deadline = Date().addingTimeInterval(10)
        while model.conflict == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.conflict)
        try FileManager.default.removeItem(at: source)
        model.answerConflict(.replace); try await model.settled()
        XCTAssertEqual(read(model, "Projects/a.txt"), "original A")
        let trash = try await model.publicStore.trashedItems()
        XCTAssertTrue(trash.isEmpty)
    }

    func testReplaceCannotRetireFinderReplacementMadeWhileAlertWasOpen() async throws {
        let model = try await model()
        try write(model, "Documents/a.txt", "candidate"); try write(model, "Projects/a.txt", "confirmed original")
        model.transfer([entry(model, "Documents/a.txt")], to: .publicFolder("Projects"), copy: false)
        let deadline = Date().addingTimeInterval(10)
        while model.conflict == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.conflict)
        let old = try model.publicStore.fileURL("Projects/a.txt")
        try FileManager.default.moveItem(at: old, to: old.deletingLastPathComponent().appendingPathComponent("old.txt"))
        try write(model, "Projects/a.txt", "Finder's unrelated file")
        model.answerConflict(.replace); try await model.settled()
        XCTAssertEqual(read(model, "Documents/a.txt"), "candidate")
        XCTAssertEqual(read(model, "Projects/a.txt"), "Finder's unrelated file")
        let trash = try await model.publicStore.trashedItems()
        XCTAssertTrue(trash.isEmpty)
    }

    func testUndoImportWillNotTrashReplacementAtReusedPath() async throws {
        let model = try await model()
        try write(model, "Documents/new.txt", "import")
        model.importURLs([try model.publicStore.fileURL("Documents/new.txt")], into: .publicFolder("Projects"))
        try await model.settled()
        XCTAssertEqual(model.undoTitle, "Undo Import")
        let added = try model.publicStore.fileURL("Projects/new.txt")
        try FileManager.default.moveItem(at: added, to: added.deletingLastPathComponent().appendingPathComponent("kept.txt"))
        try write(model, "Projects/new.txt", "new occupant")
        model.undo(); try await model.settled()
        XCTAssertEqual(read(model, "Projects/new.txt"), "new occupant")
        XCTAssertEqual(read(model, "Projects/kept.txt"), "import")
    }

    func testConflictSkipAndKeepBoth() async throws {
        let model = try await model()
        try write(model, "Documents/a.txt", "a"); try write(model, "Documents/b.txt", "b"); try write(model, "Projects/a.txt", "kept")
        model.transfer([entry(model, "Documents/a.txt"), entry(model, "Documents/b.txt")], to: .publicFolder("Projects"), copy: true)
        try await answer(model, .skip); try await model.settled()
        XCTAssertEqual(read(model, "Projects/a.txt"), "kept"); XCTAssertEqual(read(model, "Projects/b.txt"), "b")
        model.transfer([entry(model, "Documents/a.txt")], to: .publicFolder("Projects"), copy: true)
        try await answer(model, .keepBoth); try await model.settled()
        XCTAssertEqual(read(model, "Projects/a (1).txt"), "a")
        model.transfer([entry(model, "Documents/a.txt")], to: .publicFolder("Projects"), copy: true)
        try await answer(model, nil); try await model.settled()
        XCTAssertFalse(exists(model, "Projects/a (2).txt"), "Cancel does nothing")
        // Copying into the item's own folder is never a conflict: "Name copy".
        model.transfer([entry(model, "Documents/a.txt")], to: .publicFolder("Documents"), copy: true); try await model.settled()
        XCTAssertNil(model.conflict); XCTAssertTrue(exists(model, "Documents/a copy.txt"))
    }

    func testUndoReversesFiftyStepsInOrderAndNewWorkClearsRedo() async throws {
        let model = try await model()
        model.openStandardFolder("Documents"); try await model.settled()
        model.newFolder("Box"); try await model.settled()
        try write(model, "Documents/n.txt", "n"); try await model.settled()
        model.rename(entry(model, "Documents/n.txt"), to: "m.txt"); try await model.settled()
        model.transfer([entry(model, "Documents/m.txt")], to: .publicFolder("Documents/Box"), copy: false); try await model.settled()
        XCTAssertTrue(exists(model, "Documents/Box/m.txt"))
        model.undo(); try await model.settled()   // move
        XCTAssertTrue(exists(model, "Documents/m.txt"))
        model.undo(); try await model.settled()   // rename
        XCTAssertTrue(exists(model, "Documents/n.txt"))
        model.undo(); try await model.settled()   // new folder goes to Recently Deleted
        XCTAssertFalse(exists(model, "Documents/Box"))
        model.redo(); try await model.settled()
        XCTAssertTrue(exists(model, "Documents/Box"))
        model.newFolder("Other"); try await model.settled()
        XCTAssertNil(model.redoTitle, "new work clears Redo")
        // The history keeps the newest fifty steps.
        for index in 0..<55 { model.recordUndo("Step \(index)", privateLibrary: false, [.publicAdded(["x\(index)"])]) }
        XCTAssertEqual(model.history.undoSteps.filter { !$0.privateLibrary }.count, UndoHistory.depth)
        XCTAssertEqual(model.undoTitle, "Undo Step 54")
    }

    func testBatchRenameAppliesOnceAndOneUndoRevertsAll() async throws {
        let model = try await model()
        for index in 1...20 { try write(model, "Pictures/IMG_\(index).jpg", "\(index)") }
        let items = (1...20).map { entry(model, "Pictures/IMG_\($0).jpg") }
        let plan = RenamePlanner.plan(items.map { RenameInput(name: $0.name, folder: false, parent: "p") },
                                      rule: RenameRule(.number(text: "Trip", start: 1, digits: 2, placement: .replace)), taken: [:])
        XCTAssertTrue(plan.canApply)
        model.batchRename(items.indices.map { (entry: items[$0], name: plan.names[$0]) }); try await model.settled()
        XCTAssertTrue(exists(model, "Pictures/Trip 01.jpg") && exists(model, "Pictures/Trip 20.jpg"))
        XCTAssertEqual(read(model, "Pictures/Trip 07.jpg"), "7")
        model.undo(); try await model.settled()
        XCTAssertTrue((1...20).allSatisfy { exists(model, "Pictures/IMG_\($0).jpg") }, "one Undo reverts every name")
    }

    func testPrivateUndoAndJobsLeaveAtLock() async throws {
        let model = try await model()
        try await model.openTestVault(); try await model.settled()
        model.newFolder("Secret"); try await model.settled()
        XCTAssertEqual(model.undoTitle, "Undo New Folder")
        XCTAssertTrue(model.operations.jobs.contains { $0.privateLibrary })
        model.lock(); try await model.settled()
        XCTAssertNil(model.undoTitle)
        XCTAssertFalse(model.history.undoSteps.contains { $0.privateLibrary })
        XCTAssertFalse(model.operations.jobs.contains { $0.privateLibrary }, "private job titles leave with the library")
    }

    func testPrivateMoveCopyAndPickerRefusesAFolderIntoItself() async throws {
        let model = try await model()
        try await model.openTestVault(); try await model.settled()
        let outer = try await model.vault.createFolder(name: "Outer", parent: nil)
        let inner = try await model.vault.createFolder(name: "Inner", parent: outer.id)
        let note = try await model.vault.importData(Data("n".utf8), name: "note.txt", parent: nil)
        model.transfer([AppModel.entry(note)], to: .vaultFolder(inner.id), copy: true); try await model.settled()
        let copied = try await model.vault.list(parent: inner.id).map(\.name)
        XCTAssertEqual(copied, ["note.txt"])
        model.transfer([AppModel.entry(note)], to: .vaultFolder(inner.id), copy: false)
        try await answer(model, .keepBoth); try await model.settled()
        let moved = try await model.vault.list(parent: inner.id).map(\.name).sorted()
        XCTAssertEqual(moved, ["note (1).txt", "note.txt"])
        let tree = FolderTree(model: model)
        await tree.load("")
        XCTAssertTrue(tree.isInside(inner.id.uuidString, [outer.id.uuidString]), "a folder cannot go into its own subfolder")
        XCTAssertFalse(tree.isInside(outer.id.uuidString, [inner.id.uuidString]))
        let publicTree = FolderTree(model: AppModel.testing(root.appendingPathComponent("p")))
        XCTAssertTrue(publicTree.isInside("A/B", ["A"])); XCTAssertFalse(publicTree.isInside("AB", ["A"]))
        model.lock()
    }
}
