import AVFoundation
import SwiftUI
import XCTest
import FileManagerCore
@testable import FileManager

/// The live video of the thumbnail editor, playback speed, and loops that two Apple players share.
@MainActor final class LiveVideoTests: XCTestCase {
    private var root: URL!
    private var windows: [UIWindow] = []
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        for window in windows { window.isHidden = true; window.rootViewController = nil }
        windows = []; try? FileManager.default.removeItem(at: root)
    }

    private func file(_ url: URL) -> OpenFile {
        OpenFile(entry: ExplorerEntry(id: url.path, name: url.lastPathComponent, kind: .video, size: 1, modified: .distantPast, publicPath: url.lastPathComponent), url: url)
    }
    private var vault: VaultStore { VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore()) }
    private func show(_ view: some View) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view.frame(width: 320, height: 200))
        window.windowLevel = .alert + 1; window.isHidden = false
        windows.append(window)
    }
    private func waitUntil(_ what: String, seconds: Double = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The picture follows a drag, rests exactly where the finger lifted, steps by a frame, and leaves
    /// nothing behind: no Lock Screen entry, no remembered position.
    func testLiveVideoFollowsTheFingerAndSettlesExactly() async throws {
        let url = root.appendingPathComponent("live.mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: 96)   // 8 s at 12 fps
        let video = LiveVideo(file: file(url), vault: vault, range: 1...3)
        try show(LiveVideoView(video: video))
        await video.open(); defer { video.close() }
        try await waitUntil("ready and playing") { video.ready && video.playing && video.seconds > 1.2 }
        XCTAssertTrue(video.playback.muted)
        XCTAssertFalse(MediaSession.shared.primary === video.playback, "the Lock Screen does not know it")
        for step in 0..<30 { video.drag(to: 4 + Double(step) / 20); try await Task.sleep(for: .milliseconds(12)) }
        let moment = await video.release()
        XCTAssertEqual(moment, 5.45, accuracy: 0.05)
        XCTAssertFalse(video.playing)
        XCTAssertEqual(video.playback.playerSeconds ?? -1, 5.45, accuracy: 0.05, "the decoder itself is there")
        XCTAssertFalse(video.behind)
        let next = await video.step(1)
        XCTAssertEqual(FrameMath.frame(at: next, fps: 12), FrameMath.frame(at: 5.45, fps: 12) + 1)
        let picture = await video.picture()
        XCTAssertEqual(picture?.width, 96)
        XCTAssertNil(ResumeCenter.shared.position(for: file(url).entry))
    }

    /// One speed for every decoder: kept through a change of decoder, bounded, and stepped finely.
    func testSpeedSurvivesTheDecoderAndIsBounded() async throws {
        let url = root.appendingPathComponent("speed.mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: 240)
        let playback = PlaybackController(file: file(url), state: PreviewWorkspace(), vault: vault, preview: true)
        try show(PlaybackSurface(playback: playback))
        await playback.start(); defer { playback.stop() }
        try await waitUntil("playing") { playback.playing && playback.seconds > 0.1 }
        playback.setSpeed(9); XCTAssertEqual(playback.speed, 4)
        playback.setSpeed(0.01); XCTAssertEqual(playback.speed, 0.1)
        playback.setSpeed(2.5)
        try await waitUntil("Apple's decoder at 2.5×") { playback.player?.rate == 2.5 }
        playback.switchDecoder()
        try await waitUntil("VLC at 2.5×") { playback.vlc?.hasVideoOut == true && playback.vlc?.rate == 2.5 && playback.seconds > 0.2 }
        let from = playback.seconds, began = CACurrentMediaTime()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual((playback.timelinePosition() - from) / (CACurrentMediaTime() - began), 2.5, accuracy: 0.6, "it really runs that fast")
        playback.stepSpeed(1); XCTAssertEqual(playback.speed, 2.6)
        playback.setBoost(true); XCTAssertEqual(playback.effectiveRate, 2.6, "holding a finger never slows it down"); playback.setBoost(false)
    }

    /// A recording trimmed in Photos keeps what was cut away: it repeats with two players taking turns,
    /// each at the edit's start, and the picture never stops.
    func testEditedRecordingRepeatsWithTwoPlayers() async throws {
        let whole = root.appendingPathComponent("whole.mp4"), url = root.appendingPathComponent("trimmed.mov")
        try await WorkspaceDebugFixture.makeVideo(whole, frames: 72)
        let session = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: whole), presetName: AVAssetExportPresetPassthrough))
        session.timeRange = CMTimeRange(start: CMTime(seconds: 1.5, preferredTimescale: 600), duration: CMTime(seconds: 2, preferredTimescale: 600))
        try await session.export(to: url, as: .mov)
        guard await LoopComposer.isEdited(AVURLAsset(url: url)) else { throw XCTSkip("This export wrote no edit.") }
        var state = PreviewWorkspace(); state.repeatMode = .one
        let playback = PlaybackController(file: file(url), state: state, vault: vault, preview: true)
        playback.loopsItself = { true }
        try show(PlaybackSurface(playback: playback))
        await playback.start(); defer { playback.stop() }
        try await waitUntil("playing") { playback.playing && playback.seconds > 0.1 }
        XCTAssertTrue(playback.editedRecording)
        var players = Set<ObjectIdentifier>(), turns: [CFTimeInterval] = [], last = playback.clock.turns
        let deadline = CACurrentMediaTime() + 14
        while turns.count < 5, CACurrentMediaTime() < deadline {
            if let player = playback.player { players.insert(ObjectIdentifier(player)) }
            if playback.clock.turns != last { last = playback.clock.turns; turns.append(CACurrentMediaTime()) }
            try await Task.sleep(for: .milliseconds(8))
        }
        XCTAssertEqual(turns.count, 5); XCTAssertEqual(players.count, 2, "two players share the loop")
        for (a, b) in zip(turns.dropFirst(), turns.dropFirst(2)) { XCTAssertEqual(b - a, 2, accuracy: 0.1, "a whole pass, no wait") }
    }
}
