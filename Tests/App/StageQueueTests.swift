import AVFoundation
import XCTest
@testable import FileManager
import FileManagerCore

/// What plays next in a window, the sleep timer, and exports that leave the original alone.
@MainActor final class StageQueueTests: XCTestCase {
    func testQueueKeepsLibraryKindAndPlaces() {
        func entry(_ n: Int, _ kind: FileKind, vault: Bool = false) -> ExplorerEntry {
            ExplorerEntry(id: "\(n)", name: "\(n)", kind: kind, size: 0, modified: .distantPast, publicPath: vault ? nil : "\(n)", vaultID: vault ? UUID() : nil)
        }
        let mixed = (0..<300).map { entry($0, $0 % 3 == 0 ? .image : .video, vault: $0 % 50 == 7) }
        let queue = PlayQueue(mixed, privateLibrary: false)
        let library = mixed.filter { $0.vaultID == nil }, films = library.filter { $0.kind == .video }
        XCTAssertEqual(queue.all.count, 300)
        XCTAssertEqual(queue.entries(.video, album: true).map(\.id), library.map(\.id))
        XCTAssertEqual(queue.entries(.video, album: false).map(\.id), films.map(\.id))
        for index in [0, 1, 150, films.count - 1, 40] {
            XCTAssertEqual(queue.place(of: films[index].id, .video, album: false), index)
            XCTAssertEqual(queue.place(of: films[index].id, .video, album: true), library.firstIndex { $0.id == films[index].id })
        }
        XCTAssertNil(queue.place(of: "7", .video, album: true), "a file of the other library")
        // Another kind of item asks the same queue.
        XCTAssertEqual(queue.entries(.image, album: false).count, library.count - films.count)
        XCTAssertNil(queue.place(of: films[3].id, .image, album: false))
    }

    func testWhatIsAnnouncedIsWhatPlaysAndPreviousGoesBackInShuffle() async throws {
        let (model, root, entries) = try await films(4)
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        var state = PreviewWorkspace(); state.shuffle = true; state.repeatMode = .all; state.wasPlaying = false
        let opened = try await model.open(entries[0])
        XCTAssertTrue(stage.open(opened, queue: entries, state: state))
        var played = [entries[0].id]
        for _ in 0..<4 {
            let item = try XCTUnwrap(stage.mainItem), next = try XCTUnwrap(stage.upcoming(item))
            XCTAssertEqual(stage.upcoming(item)?.id, next.id, "chosen once")
            stage.advance(item, direction: 1, automatic: true)
            try await waitUntil("the next one") { stage.mainItem !== item }
            XCTAssertEqual(stage.mainItem?.file.entry.id, next.id)
            played.append(next.id)
        }
        for id in played.dropLast().reversed() {
            let item = try XCTUnwrap(stage.mainItem)
            stage.advance(item, direction: -1, automatic: false)
            try await waitUntil("the one before") { stage.mainItem !== item }
            XCTAssertEqual(stage.mainItem?.file.entry.id, id)
        }
        XCTAssertFalse(stage.maintenanceClockActive, "films do not wake the app every second")
    }

    /// A timer that runs out after everything was closed must not stop what is opened later.
    func testSleepTimerEndsQuietlyWithNothingOpen() async throws {
        let (model, root, entries) = try await films(1)
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        let opened = try await model.open(entries[0])
        XCTAssertTrue(stage.open(opened, queue: entries))
        stage.setSleep(.minutes(15)); XCTAssertTrue(stage.maintenanceClockActive); XCTAssertNotNil(stage.sleepDeadline)
        stage.close(try XCTUnwrap(stage.mainItem).id, gracefully: false)
        XCTAssertNil(stage.sleep, "closing everything ends the timer"); XCTAssertFalse(stage.maintenanceClockActive)
        stage.fireSleep()
        XCTAssertNil(stage.sleep); XCTAssertNil(stage.sleepDeadline); XCTAssertFalse(stage.maintenanceClockActive); XCTAssertNotEqual(stage.live.banner, "Sleep timer ended")
        let reopened = try await model.open(entries[0])
        XCTAssertTrue(stage.open(reopened, queue: entries))
        let playback = try XCTUnwrap(stage.mainItem?.playback)
        try await waitUntil("plays") { playback.playing }
        stage.setSleep(.minutes(15)); stage.fireSleep()
        XCTAssertFalse(playback.playing); XCTAssertEqual(stage.live.banner, "Sleep timer ended")
    }

    func testExportAddsAFileAndLeavesTheOriginalAlone() async throws {
        let (model, root, entries) = try await films(1)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try model.publicStore.fileURL(try XCTUnwrap(entries[0].publicPath)), before = try Data(contentsOf: url)
        var edits = VideoEdits(); edits.trimStart = 0.5; edits.trimEnd = 1.5; edits.speed = 2; edits.quarterTurns = 1
        var choice = ExportChoice(); choice.video.codec = .h264
        let run = ExportRun()
        // An unfinished length is refused, and nothing is saved under the name.
        run.start(model, name: "Wrong.mp4", beside: entries[0], choice: choice, seconds: 60) { try await Self.job(model, entries[0], edits, choice) }
        try await waitUntil("refused") { !run.running }
        guard case .failed = run.state else { return XCTFail("a short result was kept: \(run.state)") }
        run.start(model, name: "Clip 1-edited.mp4", beside: entries[0], choice: choice, seconds: 0.5) { try await Self.job(model, entries[0], edits, choice) }
        try await waitUntil("saved") { !run.running }
        guard case .done = run.state else { return XCTFail("not saved: \(run.state)") }
        XCTAssertEqual(try Data(contentsOf: url), before)
        let names = try await model.publicStore.list("Projects").map(\.name)
        XCTAssertTrue(names.contains("Clip 1-edited.mp4")); XCTAssertFalse(names.contains("Wrong.mp4"))
    }

    private static func job(_ model: AppModel, _ entry: ExplorerEntry, _ edits: VideoEdits, _ choice: ExportChoice) async throws -> MediaEncoder.Job {
        let source = try await EditorSource.open(entry, in: model)
        return try await VideoRendering.editedJob(asset: try XCTUnwrap(source).asset, edits: edits, choice: choice)
    }

    private func films(_ count: Int) async throws -> (AppModel, URL, [ExplorerEntry]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        model.muteAllMedia = true
        var entries: [ExplorerEntry] = []
        for n in 1...count {
            let path = "Projects/Clip \(n).mp4"
            try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(path), frames: 48)
            entries.append(ExplorerEntry(id: path, name: "Clip \(n).mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path))
        }
        return (model, root, entries)
    }
    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
