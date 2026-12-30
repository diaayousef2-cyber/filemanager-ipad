import XCTest
@testable import FileManager
import FileManagerCore

/// Importing folders (progress, Pause, Resume, Cancel, Undo) and Replace as computers do it: folders of one name become one.
@MainActor final class ImportTests: XCTestCase {
    func testPausedOperationsOnlyPromiseRestartWhenJournaled() {
        // A Photos import can be private without a transfer journal.
        for privately in [false, true] {
            let copy = FileJob(title: "Import", symbol: "square.and.arrow.down", privateLibrary: privately, weight: .heavy)
            copy.monitor = CopyMonitor()
            XCTAssertNil(copy.pausedRecoveryHint)
            copy.markPaused()
            XCTAssertEqual(copy.pausedRecoveryHint, "Resume before closing File Manager.")
        }
        let transfer = FileJob(title: "Import", symbol: "square.and.arrow.down", privateLibrary: true, weight: .heavy)
        transfer.crossingID = UUID()
        XCTAssertNil(transfer.pausedRecoveryHint)
        transfer.markPaused()
        XCTAssertEqual(transfer.pausedRecoveryHint, "Progress is saved for the next launch. Keep the source available.")
        XCTAssertTrue(transfer.beginCrossingDiscard())
        XCTAssertNil(transfer.pausedRecoveryHint)
    }

    func testImportProgressDoesNotRetainFinishedJob() {
        weak var observed: FileJob?
        do {
            let job = FileJob(title: "Import", symbol: "folder", privateLibrary: false, weight: .heavy)
            observed = job
            job.monitor = ImportMeasure(job, []).monitor
            job.monitor?.add(10)
        }
        XCTAssertNil(observed)
    }

    func testUnavailableDriveKeepsItsResumeRecord() async throws {
        let model = try await model(vault: true)
        let folder = try outside(["Trip/a.txt": "file"])
        let urls = [folder.appendingPathComponent("Trip"), folder.appendingPathComponent("Missing")]
        let sources = try XCTUnwrap(ImportedSources(urls))
        defer { sources.finish() }
        let plan = try await sources.prepare()
        XCTAssertEqual(plan.origin.paths, ["Trip"])
        XCTAssertEqual(plan.missing, ["Missing"])
        let origin = CrossingOrigin(root: folder.path, paths: plan.paths, bookmarks: [])
        let id = try await model.vault.planIntoVault(plan.paths, publicRoot: folder, parent: nil, copy: true, destination: "Private", origin: origin)
        await model.offerInterruptedCrossings()
        let job = try XCTUnwrap(model.operations.jobs.first { $0.crossingID == id })
        XCTAssertEqual(job.state, .paused)
        let kept = await model.vault.crossings()
        XCTAssertTrue(kept.contains { $0.id == id })
        model.lock(); await model.pendingLock?.value
    }

    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("Import-" + UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func model(vault: Bool = false) async throws -> AppModel {
        let model = AppModel.testing(root); await model.start()
        if vault { try await model.openTestVault() }
        return model
    }
    private func write(_ files: [String: String], in folder: URL) throws {
        for (path, text) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }
    private func outside(_ files: [String: String]) throws -> URL {
        let folder = root.appendingPathComponent("Outside", isDirectory: true)
        try write(files, in: folder)
        return folder
    }
    private func files(in folder: URL) -> [String: String] {
        var found: [String: String] = [:]
        for case let path as String in FileManager.default.enumerator(atPath: folder.path) ?? .init() {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(path)), !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { found[path] = String(decoding: data, as: UTF8.self) }
        }
        return found
    }
    private func files(_ model: AppModel, in folder: UUID? = nil, _ path: String = "") async throws -> [String: String] {
        var found: [String: String] = [:]
        for item in try await model.vault.list(parent: folder) {
            let place = path.isEmpty ? item.name : path + "/" + item.name
            if item.folder { found.merge(try await files(model, in: item.id, place)) { $1 } }
            else { let reader = try await model.vault.reader(for: item.id); found[place] = String(decoding: try reader.all(limit: 1 << 24), as: UTF8.self); await model.vault.release(reader) }
        }
        return found
    }
    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), what)
    }
    private func replace(_ model: AppModel) async throws {
        try await wait("the question appears") { model.conflict != nil }
        model.answerConflict(.replace); try await model.settled()
    }
    private func entry(_ model: AppModel, publicly path: String) throws -> ExplorerEntry {
        ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: .folder, size: 0, modified: Date(), publicPath: path, publicIdentity: PublicFileIdentity.read(try model.publicStore.fileURL(path)))
    }
    private let coming = ["Trip/same.txt": "new", "Trip/Day/a.txt": "new a", "Trip/Day/new.txt": "n"], there = ["Trip/same.txt": "old", "Trip/Day/a.txt": "old a", "Trip/Day/kept.txt": "k"]
    private var both: [String: String] { there.merging(coming) { $1 } }

    // MARK: Replace merges

    func testMovingAFolderIntoItsNamesakeMergesThemAndUndoTakesThemApart() async throws {
        for copy in [false, true] {
            try? FileManager.default.removeItem(at: root)
            let model = try await model(), projects = try model.publicStore.fileURL("Projects"), documents = try model.publicStore.fileURL("Documents")
            try write(coming, in: documents); try write(there, in: projects)
            model.transfer([try entry(model, publicly: "Documents/Trip")], to: .publicFolder("Projects"), copy: copy)
            try await replace(model)
            XCTAssertEqual(files(in: projects), both); XCTAssertEqual(files(in: documents), copy ? coming : [:])
            XCTAssertFalse(!copy && FileManager.default.fileExists(atPath: documents.appendingPathComponent("Trip").path))
            model.undo(); try await model.settled()
            XCTAssertEqual(files(in: projects), there); XCTAssertEqual(files(in: documents), coming)
            model.redo(); try await model.settled()
            XCTAssertEqual(files(in: projects), both)
            model.notice = nil
        }
    }
    func testPrivateFoldersMergeAndUndo() async throws {
        for copy in [false, true] {
            try? FileManager.default.removeItem(at: root)
            let model = try await model(vault: true)
            func make(_ tree: [String: String], in parent: UUID) async throws -> UUID {
                let trip = try await model.vault.createFolder(name: "Trip", parent: parent), day = try await model.vault.createFolder(name: "Day", parent: trip.id)
                for (path, text) in tree { _ = try await model.vault.createText(name: (path as NSString).lastPathComponent, text: text, parent: path.contains("Day") ? day.id : trip.id) }
                return trip.id
            }
            let from = try await model.vault.createFolder(name: "From", parent: nil), to = try await model.vault.createFolder(name: "To", parent: nil)
            let moving = try await make(coming, in: from.id); _ = try await make(there, in: to.id)
            model.transfer([AppModel.entry(try await model.vault.item(moving))], to: .vaultFolder(to.id), copy: copy)
            try await replace(model)
            var target = try await files(model, in: to.id), source = try await files(model, in: from.id)
            XCTAssertEqual(target, both); XCTAssertEqual(source, copy ? coming : [:])
            model.undo(); try await model.settled()
            target = try await files(model, in: to.id); source = try await files(model, in: from.id)
            XCTAssertEqual(target, there); XCTAssertEqual(source, coming)
            model.lock(); await model.pendingLock?.value
        }
    }
    func testReplaceBetweenTheLibrariesMergesBothWays() async throws {
        let model = try await model(vault: true), documents = try model.publicStore.fileURL("Documents")
        try write(coming, in: documents)
        model.transfer([try entry(model, publicly: "Documents/Trip")], to: .vaultFolder(nil), copy: true); try await model.settled()
        try write(["Trip/same.txt": "newer", "Trip/Day/more.txt": "m"], in: documents)
        model.transfer([try entry(model, publicly: "Documents/Trip")], to: .vaultFolder(nil), copy: false)
        try await replace(model)
        let privately = try await files(model)
        XCTAssertEqual(privately, coming.merging(["Trip/same.txt": "newer", "Trip/Day/more.txt": "m"]) { $1 })
        try write(there, in: documents)
        let trip = try await model.vault.list(parent: nil).first { $0.name == "Trip" }
        model.transfer([AppModel.entry(try XCTUnwrap(trip))], to: .publicFolder("Documents"), copy: false)
        try await replace(model)
        XCTAssertEqual(files(in: documents), there.merging(privately) { $1 })
        let trashed = try await model.publicStore.trashedItems()
        XCTAssertEqual(Set(trashed.map(\.originalPath)), ["Documents/Trip/same.txt", "Documents/Trip/Day/a.txt"])
        model.lock(); await model.pendingLock?.value
    }
    func testAFolderNeverReplacesAFileAndNeverGoesIntoItself() async throws {
        let model = try await model(), projects = try model.publicStore.fileURL("Projects"), documents = try model.publicStore.fileURL("Documents")
        try write(["Name/in.txt": "in"], in: documents); try write(["Name": "a file"], in: projects)
        model.transfer([try entry(model, publicly: "Documents/Name")], to: .publicFolder("Projects"), copy: true)
        try await replace(model)
        XCTAssertEqual(files(in: projects), ["Name": "a file", "Name (1)/in.txt": "in"])
        try write(["Box/Box/deep.txt": "d", "Box/top.txt": "t"], in: documents)
        // The inner folder goes up into the one around it.
        model.transfer([try entry(model, publicly: "Documents/Box/Box")], to: .publicFolder("Documents"), copy: false)
        try await replace(model)
        XCTAssertEqual(files(in: documents.appendingPathComponent("Box")), ["deep.txt": "d", "top.txt": "t"])
        model.notice = nil
    }

    // MARK: Importing folders

    func testImportingAFolderPubliclyShowsBytesPausesAndResumes() async throws {
        let model = try await model(), big = String(repeating: "x", count: 3_000_000)
        let folder = try outside(["Trip/a.txt": big, "Trip/Day/b.txt": "b"])
        model.importURLs([folder.appendingPathComponent("Trip")], into: .publicFolder("Documents"))
        try await wait("it is listed at once") { model.operations.jobs.first?.monitor != nil }
        let job = try XCTUnwrap(model.operations.jobs.first)
        XCTAssertTrue(job.transfers)
        job.pause()
        if job.state == .paused {
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(job.state, .paused); XCTAssertTrue(job.pausedHere)
            job.resumeAction?()
        }
        try await model.settled()
        XCTAssertEqual(job.state, .finished); XCTAssertEqual(job.bytesTotal, 3_000_001); XCTAssertEqual(job.fraction, 1)
        XCTAssertEqual(files(in: try model.publicStore.fileURL("Documents"))["Trip/a.txt"]?.count, big.count)
        model.undo(); try await model.settled()
        XCTAssertEqual(files(in: try model.publicStore.fileURL("Documents")), [:])
        XCTAssertEqual(files(in: folder).count, 2, "the original is never touched")
    }
    func testCancellingAPausedImportEndsIt() async throws {
        let model = try await model()
        let folder = try outside(["Trip/a.txt": String(repeating: "x", count: 3_000_000)])
        model.importURLs([folder.appendingPathComponent("Trip")], into: .publicFolder("Documents"))
        try await wait("it runs") { model.operations.jobs.first?.monitor != nil }
        let job = try XCTUnwrap(model.operations.jobs.first)
        job.pause(); let held = job.state == .paused
        job.cancel(); try await model.settled()
        XCTAssertFalse(job.active)
        if held { XCTAssertEqual(job.state, .cancelled); XCTAssertEqual(files(in: try model.publicStore.fileURL("Documents")), [:]) }
    }
    func testImportingAFolderPrivatelyIsATransferThatMergesAndCanBeUndone() async throws {
        let model = try await model(vault: true)
        let folder = try outside(coming), trip = folder.appendingPathComponent("Trip")
        model.importURLs([trip], into: .vaultFolder(nil))
        try await wait("it can pause") { model.operations.jobs.first?.transfers == true }
        try await model.settled()
        var found = try await files(model)
        XCTAssertEqual(found, coming)
        try write(["Trip/same.txt": "third"], in: folder)
        model.importURLs([trip], into: .vaultFolder(nil)); try await replace(model)
        found = try await files(model)
        XCTAssertEqual(found, coming.merging(["Trip/same.txt": "third"]) { $1 })
        let top = try await model.vault.list(parent: nil)
        XCTAssertEqual(top.count, 1, "one folder, not two")
        model.undo(); try await model.settled()
        found = try await files(model)
        XCTAssertEqual(found, coming)
        XCTAssertEqual(files(in: folder)["Trip/same.txt"], "third")
        model.lock(); await model.pendingLock?.value
    }
    func testAPausedPrivateImportResumesAndAMissingItemIsReported() async throws {
        let model = try await model(vault: true)
        var many: [String: String] = [:]
        for index in 0..<300 { many["Trip/\(index).txt"] = String(repeating: "\(index % 10)", count: 20_000) }
        let folder = try outside(many)
        model.importURLs([folder.appendingPathComponent("Trip"), folder.appendingPathComponent("Gone.txt")], into: .vaultFolder(nil))
        try await wait("it has begun") { model.operations.jobs.first?.crossingID != nil || model.operations.jobs.first?.active == false }
        let job = try XCTUnwrap(model.operations.jobs.first)
        XCTAssertEqual(job.failures.map(\.name), ["Gone.txt"])
        job.pause(); await job.finished()
        if job.state == .paused {
            XCTAssertTrue(job.pausedHere)
            job.resumeAction?()
        }
        try await model.settled()
        let found = try await files(model)
        XCTAssertEqual(found, many); model.notice = nil
        let open = await model.vault.crossings()
        XCTAssertTrue(open.isEmpty)
        model.lock(); await model.pendingLock?.value
    }
    func testTemporaryCopiesOfAPrivateImportGoWhenItEndsOrTheLibraryLocks() async throws {
        let model = try await model(vault: true)
        let folder = try outside(["Picked.txt": "p"]), copy = folder.appendingPathComponent("Picked.txt")
        model.importURLs([copy], into: .vaultFolder(nil), cleanup: [copy]); try await model.settled()
        let found = try await files(model)
        XCTAssertEqual(found, ["Picked.txt": "p"]); XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        try write(["Picked.txt": "again"], in: folder)
        model.importURLs([copy], into: .publicFolder("Documents"), cleanup: [copy])
        model.lock(); await model.pendingLock?.value
        try await model.settled()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        model.notice = nil
    }
}
