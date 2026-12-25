import AVFoundation
import MediaPlayer
import XCTest
import VLCKit
import FileManagerCore
@testable import FileManager

@MainActor final class PlaybackLifecycleTests: XCTestCase {
    private func entry(_ name: String) -> ExplorerEntry {
        ExplorerEntry(id: name, name: name, kind: .video, size: 1, modified: .distantPast, publicPath: name)
    }

    func testThirtyShortRepeatTurnsDoNotWriteAnotherPlayingFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.json"), center = ResumeCenter()
        let movie = entry("movie.mp4"), short = entry("two-seconds.mp4")
        center.configure(publicURL: url)
        center.note(movie, position: 90, duration: 600); await center.waitForWrites()
        func stored() throws -> Double? { try ResumeBook.decode(Data(contentsOf: url)).position(for: movie.id) }
        XCTAssertEqual(try stored(), 90)
        let revision = center.revision
        for turn in 1...30 {
            center.note(movie, position: 90 + Double(turn), duration: 600, periodic: true)
            center.finished(short); center.flush(for: short)
        }
        await center.waitForWrites()
        XCTAssertEqual(center.revision, revision)
        XCTAssertEqual(try stored(), 90); XCTAssertEqual(center.position(for: movie), 120)
        center.flush(); await center.waitForWrites()
        XCTAssertEqual(try stored(), 120)
        // A regular time report can already have forgotten the watched
        // position near EOF. The real finish still must persist that deletion.
        center.note(movie, position: 599, duration: 600)
        XCTAssertNil(center.position(for: movie))
        center.finished(movie); await center.waitForWrites()
        XCTAssertNil(try stored())
    }

    func testFailedResumeSnapshotRetriesWithTheNewestPosition() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appendingPathComponent("blocked"), url = blocked.appendingPathComponent("positions.json")
        try Data([1]).write(to: blocked)
        let center = ResumeCenter(), movie = entry("movie.mp4")
        center.configure(publicURL: url)
        center.note(movie, position: 100, duration: 1000); await center.waitForWrites()
        // This is a real failed atomic write; the latest snapshot must stay retryable.
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.removeItem(at: blocked)
        center.flush(); await center.waitForWrites()
        XCTAssertEqual(try ResumeBook.decode(Data(contentsOf: url)).position(for: movie.id), 100)
        center.note(movie, position: 110, duration: 1000); center.flush()
        center.note(movie, position: 115, duration: 1000); center.flush()
        await center.waitForWrites()
        XCTAssertEqual(try ResumeBook.decode(Data(contentsOf: url)).position(for: movie.id), 115)
    }

    /// Another app's music interrupts, and the system never says that it is over: a tap on Play has to work.
    func testPlayWorksAfterAnInterruptionWithoutAnEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("movie.mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: 48)
        var state = PreviewWorkspace(); state.edits.muted = true; state.repeatMode = .one
        let playback = PlaybackController(file: OpenFile(entry: entry("movie.mp4"), url: url), state: state,
                                          vault: VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore()))
        playback.loopsItself = { true }
        defer { MediaSession.shared.systemInterruptionEnded(shouldResume: false); playback.stop(); try? FileManager.default.removeItem(at: root) }
        await playback.start()
        playback.play(); XCTAssertTrue(playback.playing)
        MediaSession.shared.systemInterruptionBegan(); XCTAssertFalse(playback.playing)
        playback.play(user: false); XCTAssertFalse(playback.playing, "by itself nothing goes on")
        playback.play(); XCTAssertTrue(playback.playing)
    }

    /// The Lock Screen says nothing about a private library.
    func testPrivateMediaShowsOnlyTheAppsNameOnTheLockScreen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let source = root.appendingPathComponent("Holiday.mp4")
        try await WorkspaceDebugFixture.makeVideo(source, frames: 48)
        let item = try await model.vault.importFile(source, name: "Holiday.mp4", parent: nil)
        defer { model.stage.closeAll(); model.lock(); try? FileManager.default.removeItem(at: root) }
        model.present(try await model.open(AppModel.entry(item)))
        let playback = try XCTUnwrap(model.stage.mainItem?.playback)
        let deadline = Date().addingTimeInterval(15)
        while playback.duration <= 0 || !playback.playing, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let shown = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(shown[MPMediaItemPropertyTitle] as? String, "File Manager")
        XCTAssertNil(shown[MPMediaItemPropertyArtist]); XCTAssertNil(shown[MPMediaItemPropertyArtwork])
    }

    func testCheckpointedPrivateResumeBookIsNotWrittenAgainAtLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let center = ResumeCenter()
        await center.openPrivate(vault: model.vault)
        let id = UUID()
        let item = ExplorerEntry(id: id.uuidString, name: "movie.mp4", kind: .video, size: 1, modified: .distantPast, vaultID: id)
        center.note(item, position: 90, duration: 1800); await center.waitForWrites()
        let persisted = try await model.vault.checkedResumeBook()
        XCTAssertEqual(persisted.position(for: id.uuidString), 90)
        let closing = center.takePrivate()
        XCTAssertNil(closing.book); XCTAssertNil(closing.pending)
        XCTAssertNil(center.position(for: item))
        model.lock()
    }

    func testPrimaryFollowsAudiblePlaybackAndDeniedInterruptionsStayPaused() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        func item(_ name: String) -> PlaybackController {
            let controller = PlaybackController(file: OpenFile(entry: entry(name)), state: .fresh, vault: vault)
            MediaSession.shared.register(controller); controller.unmute()
            return controller
        }
        let first = item("one.mp4"), second = item("two.mp4")
        defer { first.stop(); second.stop() }
        first.play(); second.play(); XCTAssertTrue(MediaSession.shared.primary === second)
        second.mute(); XCTAssertTrue(MediaSession.shared.primary === first)
        second.unmute(); XCTAssertTrue(MediaSession.shared.primary === second)
        second.pause(); XCTAssertTrue(MediaSession.shared.primary === first)
        first.setCovered(true); first.interruptionBegan(); first.interruptionEnded(shouldResume: false)
        first.setCovered(false); XCTAssertFalse(first.playing)
        first.play(); first.interruptionBegan(); first.setCovered(true); first.setCovered(false)
        XCTAssertFalse(first.playing); first.interruptionEnded(shouldResume: true); XCTAssertTrue(first.playing)
        first.setCovered(true); first.pause(); first.setCovered(false); XCTAssertFalse(first.playing)
    }

    func testQueuedVLCPlayCannotSurviveRetirement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("quick.mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: 90)
        let player = VLCMediaPlayer(); player.media = VLCMedia(url: url)
        player.play()
        // No yield here: the queued play may not have changed its cached state.
        VLCRetirement.retire(player, stream: nil)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertFalse(player.isPlaying)
        XCTAssertNotEqual(player.state, .playing)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(player.isPlaying)
    }

    func testWaveformHasOneWorkerAndAPurgeCannotRefillTheCache() async throws {
        let wave = Waveform(), probe = WaveformProbe()
        func job(_ key: String, _ value: Float) -> Task<[Float], Never> {
            Task { await wave.peaks(for: key) { await probe.decode(key, value) } }
        }
        func entered(_ key: String, times: Int = 1) async throws {
            for _ in 0..<500 {
                if await probe.count(key) >= times { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTFail("Waveform did not start " + key); throw CancellationError()
        }
        let a = job("a", 1); try await entered("a")
        let same = job("a", 9), b = job("b", 2)
        await probe.release("a")
        try await entered("b"); await probe.release("b")
        let resultA = await a.value, resultSame = await same.value, resultB = await b.value
        XCTAssertEqual(resultA, [1]); XCTAssertEqual(resultSame, [1]); XCTAssertEqual(resultB, [2])
        let maximum = await probe.maximum, countA = await probe.count("a")
        XCTAssertEqual(maximum, 1); XCTAssertEqual(countA, 1)
        let stale = job("old", 3); try await entered("old")
        wave.clear()
        // The decoder deliberately returns pixels even if cancelled.
        await probe.release("old"); let old = await stale.value; XCTAssertTrue(old.isEmpty)
        let fresh = job("old", 4); try await entered("old", times: 2)
        await probe.release("old"); let result = await fresh.value; XCTAssertEqual(result, [4])
    }
    func testLastWaveformConsumerCancelsTheRunningDecoder() async throws {
        let wave = Waveform(), probe = WaveformProbe()
        let work = Task { await wave.peaks(for: "leaving") { await probe.cancellable() } }
        for _ in 0..<500 {
            if await probe.count("leaving") > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await probe.count("leaving"); XCTAssertEqual(started, 1)
        work.cancel()
        let result = await work.value, cancelled = await probe.cancelled
        XCTAssertTrue(result.isEmpty); XCTAssertTrue(cancelled)
        let next = await wave.peaks(for: "leaving") { [7] }
        XCTAssertEqual(next, [7], "a cancelled read is not a cached result")
    }

}

private actor WaveformProbe {
    private var active = 0, counts: [String: Int] = [:]
    private(set) var maximum = 0
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]
    func decode(_ key: String, _ value: Float) async -> [Float] {
        active += 1; maximum = max(maximum, active); counts[key, default: 0] += 1
        await withCheckedContinuation { gates[key] = $0 }
        active -= 1; return [value]
    }
    private(set) var cancelled = false
    func cancellable() async -> [Float] {
        counts["leaving", default: 0] += 1
        do { try await Task.sleep(for: .seconds(3)) } catch { cancelled = Task.isCancelled }
        return [9] // Even a misbehaving reader cannot cache a cancelled job.
    }
    func count(_ key: String) -> Int { counts[key] ?? 0 }
    func release(_ key: String) { gates.removeValue(forKey: key)?.resume() }
}
