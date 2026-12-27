import XCTest
@testable import FileManager
import FileManagerCore

/// Exercise the actual work queue, public store, vault transitions, album persistence and undo.
@MainActor final class CrossRealmPublicationTests: XCTestCase {
    func testQueuedPublicDuplicateJoinsOnlyItsPublicAlbumAndRemainsUndoable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let original = try await model.publicStore.savePublication(Data([7, 3]), named: "Source.txt", in: "Projects")
        let items = try await model.publicStore.list("Projects").map { AppModel.entry($0) }
        let entry = try XCTUnwrap(items.first { $0.publicPath == original.path })
        model.createAlbum("Public album", parent: nil, adding: [entry])
        let album = try XCTUnwrap(model.playlists.first { $0.name == "Public album" })
        model.navigateToAlbum(album.id); try await model.settled()
        let selected = try XCTUnwrap(model.visible.first { $0.publicPath == original.path })
        // Submit before the duplicate. Hold every heavy public slot until the window enters the vault.
        let started = expectation(description: "both public heavy slots acquired"); started.expectedFulfillmentCount = 2
        let first = AsyncStream<Void>.makeStream(), second = AsyncStream<Void>.makeStream()
        defer { first.continuation.finish(); second.continuation.finish() }
        model.startJob("Hold first") { _ in started.fulfill(); for await _ in first.stream { break } }
        model.startJob("Hold second") { _ in started.fulfill(); for await _ in second.stream { break } }
        await fulfillment(of: [started], timeout: 8)
        model.duplicate([selected])
        let job = try XCTUnwrap(model.operations.jobs.first { $0.title.hasPrefix("Duplicating ") })
        try await model.openTestVault()
        let privateAlbums = model.playlists
        first.continuation.finish(); second.continuation.finish()
        await job.finished()
        XCTAssertTrue(job.failures.isEmpty)
        XCTAssertEqual(model.playlists, privateAlbums)
        XCTAssertNil(model.history.lastUndo(privateLibrary: true))
        XCTAssertEqual(model.history.lastUndo(privateLibrary: false)?.action, "Duplicate")
        let updated = try XCTUnwrap(model.center.publicShelf.albums.first { $0.id == album.id })
        XCTAssertEqual(updated.entries.count, 2)
        let copy = try XCTUnwrap(updated.entries.first { $0.path != original.path })
        let copyPath = try XCTUnwrap(copy.path)
        let url = try model.publicStore.fileURL(copyPath)
        XCTAssertEqual(PublicFileIdentity.read(url), copy.identity)
        XCTAssertEqual(try Data(contentsOf: url), Data([7, 3]))
        // Keep the real post-lock album read in flight while the user presses Undo.
        // Model a pending write on that shelf only; no disk, timing or fixture delay is needed.
        let shelf = model.center.publicShelf
        await shelf.save?.value
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        shelf.save = Task {
            for await _ in release.stream { break }
            shelf.save = nil
        }
        model.lock(); await model.pendingLock?.value
        let readDeadline = ContinuousClock.now + .seconds(8)
        while !shelf.loading && ContinuousClock.now < readDeadline { await Task.yield() }
        XCTAssertTrue(shelf.loading, "Lock should revalidate the public albums")
        model.undo()
        let replay = try XCTUnwrap(model.history.replaying)
        let replayDeadline = ContinuousClock.now + .seconds(8)
        while replay.active && replay.current != "Reading albums" && ContinuousClock.now < replayDeadline { await Task.yield() }
        XCTAssertEqual(replay.current, "Reading albums", "Undo must join the real reload, not fail or change files early")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        release.continuation.finish()
        await replay.finished()
        XCTAssertEqual(replay.state, .finished, model.notice ?? "Compound Undo failed")
        XCTAssertEqual(model.center.publicShelf.albums.first { $0.id == album.id }?.entries, album.entries)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(PublicFileIdentity.read(try model.publicStore.fileURL(original.path)), original.identity)
        XCTAssertEqual(model.redoTitle, "Redo Duplicate")
        model.redo()
        let redo = try XCTUnwrap(model.history.replaying)
        await redo.finished(); await shelf.save?.value
        XCTAssertEqual(redo.state, .finished, model.notice ?? "Compound Redo failed")
        XCTAssertEqual(PublicFileIdentity.read(url), copy.identity)
        XCTAssertEqual(try Data(contentsOf: url), Data([7, 3]))
        let stored = try await model.publicPlaylists.load()
        XCTAssertEqual(stored.first { $0.id == album.id }?.entries, updated.entries)
    }

    func testDelayedAlbumArrivalCannotAdoptAnotherFileAtThePublishedPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        model.createAlbum("Incoming", parent: nil)
        let album = try XCTUnwrap(model.playlists.first { $0.name == "Incoming" })
        let receive = try XCTUnwrap(model.arrival(in: album.id))
        let file = try await model.publicStore.savePublication(Data([1]), named: "Arrival.txt", in: "Projects")
        let destination = try model.publicStore.fileURL(file.path), moved = destination.appendingPathExtension("original")
        try FileManager.default.moveItem(at: destination, to: moved); try Data([2]).write(to: destination)
        let change = await receive([file.path], [file.path: file.identity])
        XCTAssertFalse(change.isEmpty)
        let ref = try XCTUnwrap(model.playlists.first { $0.id == album.id }?.entries.first)
        XCTAssertEqual(ref.identity, file.identity)
        XCTAssertNotEqual(ref.identity, PublicFileIdentity.read(destination))
        XCTAssertEqual(try Data(contentsOf: moved), Data([1])); XCTAssertEqual(try Data(contentsOf: destination), Data([2]))
        await model.playlistSave?.value
    }

    func testPublicUndoCompletedAfterSwitchLeavesItsRedoInPublicHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let file = try await model.publicStore.savePublication(Data([5]), named: "Keep.txt", in: "Projects")
        let step = try XCTUnwrap(model.recordUndo("Import", privateLibrary: false, [.publicAdded([file.path])], publicIdentities: [file.path: file.identity]))
        let hold = AsyncStream<Void>.makeStream(); defer { hold.continuation.finish() }
        let earlier = model.startJob("Earlier replay", weight: .light) { _ in for await _ in hold.stream { break } }
        model.history.replaying = earlier
        model.undo(step: step)
        let replay = try XCTUnwrap(model.history.replaying)
        try await model.openTestVault()
        hold.continuation.finish(); await replay.finished()
        XCTAssertEqual(model.history.lastRedo(privateLibrary: false)?.action, "Import")
        XCTAssertNil(model.history.lastRedo(privateLibrary: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try model.publicStore.fileURL(file.path).path))
        model.lock(); await model.pendingLock?.value
        model.redo(); try await model.settled()
        XCTAssertEqual(PublicFileIdentity.read(try model.publicStore.fileURL(file.path)), file.identity)
    }
}
