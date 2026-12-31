import XCTest
import Combine
import VLCKit
import AVFoundation
import SwiftUI
import UIKit
@testable import FileManager
import FileManagerCore

@MainActor final class MediaStageTests: XCTestCase {
    func testSingleStillPhotoKeepsControlsUntilDeliberateTap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).pngData {
            UIColor.systemTeal.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }
        _ = try await model.publicStore.save(image, named: "Still.png", in: "Projects")
        let entry = ExplorerEntry(id: "Projects/Still.png", name: "Still.png", kind: .image, size: Int64(image.count), modified: .distantPast, publicPath: "Projects/Still.png")
        model.present(try await model.open(entry))
        let item = try XCTUnwrap(stage.mainItem)
        XCTAssertFalse(item.pausable)
        XCTAssertFalse(stage.live.canHide(), "a still photo isn't running transport or a slideshow")
        stage.live.keepControls(); XCTAssertTrue(stage.live.controlsVisible)
        stage.live.toggleControls(); XCTAssertFalse(stage.live.controlsVisible)
        stage.live.toggleControls(); XCTAssertTrue(stage.live.controlsVisible)
    }

    func testTimelineRejectsNonfiniteAndSafelyDisplaysExtremeTimes() {
        let slider = PrecisionSlider()
        slider.setPosition(seconds: .greatestFiniteMagnitude, duration: 4)
        XCTAssertEqual(slider.value, 1); XCTAssertTrue(slider.isEnabled); XCTAssertTrue(slider.accessibilityValue?.hasSuffix("seconds") == true)
        slider.setPosition(seconds: -.infinity, duration: .nan)
        XCTAssertEqual(slider.value, 0); XCTAssertFalse(slider.isEnabled); XCTAssertEqual(slider.duration, 0)
        slider.setPosition(seconds: .nan, duration: .infinity)
        XCTAssertEqual(slider.value, 0); XCTAssertFalse(slider.isEnabled)
    }

    /// A main player, seven pictures (no limit), full screen parking and restoring the others, the
    /// shelf pausing and resuming, docks sharing a side, and every decoder gone after closing.
    func testMainAndManyPicturesParkPauseAndResume() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = true
        let url = try model.publicStore.fileURL("Projects/fixture.mp4"); try await WorkspaceDebugFixture.makeVideo(url, frames: 480)
        let entry = ExplorerEntry(id: "Projects/fixture.mp4", name: "fixture.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/fixture.mp4")
        model.present(try await model.open(entry))
        let first = try XCTUnwrap(stage.mainItem)
        XCTAssertTrue(stage.state.covering)
        stage.toPicture(first.id)
        XCTAssertNil(stage.state.main); XCTAssertFalse(stage.state.covering)
        for _ in 0..<6 { try await openPicture(model, entry) }
        XCTAssertEqual(stage.state.pictureCount, 7, "no limit on pictures")
        model.present(try await model.open(entry))
        XCTAssertEqual(stage.items.count, 8)
        try await ready(stage)
        let pictures = stage.state.windows.filter { $0.mode != .main }.compactMap { stage.item($0.id) }
        let main = try XCTUnwrap(stage.mainItem)
        XCTAssertEqual(Set(stage.items.values.compactMap { $0.playback?.player }.map(ObjectIdentifier.init)).count, 8, "independent players")
        for item in stage.items.values { item.playback?.play() }
        try await waitUntil("all playing") { stage.items.values.allSatisfy { $0.playback?.playing == true } }

        let big = pictures[2]
        stage.expand(big.id)
        XCTAssertEqual(stage.state.expanded?.id, big.id)
        XCTAssertTrue(pictures.filter { $0 !== big }.allSatisfy { stage.state.window($0.id)?.mode.minimized == true && $0.playback?.playing == false }, "the others are put away and paused")
        XCTAssertFalse(main.playback?.playing ?? true, "the main player behind waits")
        XCTAssertTrue(big.playback?.playing == true)
        stage.restore(pictures[0].id)
        XCTAssertEqual(stage.state.window(pictures[0].id)?.mode, .shown(.floating)); XCTAssertTrue(pictures[0].playback?.playing == true)
        stage.collapse()
        XCTAssertNil(stage.state.expanded)
        XCTAssertTrue(stage.items.values.allSatisfy { $0.playback?.playing == true }, "everything put away comes back playing")

        stage.minimize(pictures[1].id)
        XCTAssertFalse(pictures[1].playback?.playing ?? true)
        stage.restore(pictures[1].id)
        XCTAssertTrue(pictures[1].playback?.playing == true)
        for picture in pictures[2...6] { stage.dock(picture.id, side: .leading) }
        XCTAssertEqual(stage.state.docked(.leading).map(\.id), pictures[2...6].map(\.id), "any number share a side")
        stage.place(pictures[6].id, at: .swap(pictures[2].id))
        XCTAssertEqual(stage.state.docked(.leading).first?.id, pictures[6].id, "swapped places")
        stage.bringToFront(pictures[3].id)
        XCTAssertEqual(stage.state.docked(.leading).map(\.id)[1], pictures[3].id, "a tap moves nothing in a dock")
        stage.minimizeDock(.leading)
        XCTAssertTrue(stage.state.docked(.leading).isEmpty)
        XCTAssertTrue(pictures[2...6].allSatisfy { stage.state.window($0.id)?.mode == .minimized(.docked(.leading)) && $0.playback?.playing == false }, "the dock went to the shelf")

        let players = stage.items.values.compactMap(\.playback)
        stage.closeAll()
        XCTAssertTrue(stage.isEmpty); XCTAssertTrue(players.allSatisfy { $0.player == nil && $0.stopped })
    }

    /// Each library keeps its own windows: opening the private one takes My Files' windows off the
    /// stage (paused); locking seals the private ones (readers revoked) and brings My Files' back;
    /// unlocking again reopens the private ones in their places.
    func testLibrariesKeepTheirOwnWindows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = true
        let publicPath = "Projects/public.mp4"
        try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(publicPath))
        let publicEntry = ExplorerEntry(id: publicPath, name: "public.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: publicPath)
        try await openPicture(model, publicEntry)
        let publicItem = try XCTUnwrap(stage.items.values.first)
        try await ready(stage)
        publicItem.playback?.play()
        try await waitUntil("public playing") { publicItem.playback?.playing == true }

        try await model.openTestVault()
        XCTAssertTrue(stage.isEmpty, "My Files' picture stepped aside")
        XCTAssertFalse(publicItem.playback?.playing ?? true, "and waits paused")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).pngData { context in UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 20, height: 30)) }
        try await model.vault.importData(image, name: "Private.png", parent: nil)
        let item = try await model.vault.list(parent: nil)[0], entry = AppModel.entry(item)
        model.present(try await model.open(entry))
        try await openPicture(model, entry)
        let privatePicture = try XCTUnwrap(stage.items.values.first { $0.id != stage.mainItem?.id }).id
        stage.dock(privatePicture, side: .trailing)
        let readers = stage.items.values.compactMap(\.file.reader)
        XCTAssertEqual(readers.count, 2)

        model.lock()
        XCTAssertEqual(Array(stage.items.keys), [publicItem.id], "My Files' picture is back")
        for reader in readers { XCTAssertThrowsError(try reader.read(offset: 0, count: 1)) }
        try await waitUntil("public playing again") { publicItem.playback?.playing == true }

        try await model.openTestVault()
        XCTAssertNil(stage.item(publicItem.id), "and steps aside again")
        XCTAssertEqual(stage.items.count, 2, "the private windows reopened")
        XCTAssertEqual(stage.state.window(privatePicture)?.mode, .shown(.docked(.trailing)))
        XCTAssertNotNil(stage.mainItem)
        model.lock(); await model.vault.lock()
    }

    /// With repeat off, a full-screen video that ends closes; a picture waits at its end.
    func testFullScreenVideoClosesAtItsEndWithoutRepeat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = true
        let path = "Projects/Short.mp4"
        try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(path), frames: 24)
        let entry = ExplorerEntry(id: path, name: "Short.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path)
        try await openPicture(model, entry)
        let picture = try XCTUnwrap(stage.items.values.first)
        model.present(try await model.open(entry))
        let main = try XCTUnwrap(stage.mainItem)
        try await ready(stage)
        for current in [main, picture] { current.playback?.repeatMode = .off; current.playback?.go(to: max(0, (current.playback?.duration ?? 1) - 0.3)); current.playback?.play() }
        try await waitUntil("the main player closes") { stage.mainItem == nil }
        XCTAssertNotNil(stage.item(picture.id), "the picture stays")
    }

    func testEncryptedVLCAndNativePlayersRunTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let stage = model.stage
        defer { stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("fixture.mp4"); try await WorkspaceDebugFixture.makeVideo(original)
        try await model.vault.importFile(original, parent: nil)
        let item = try await model.vault.list(parent: nil)[0], entry = AppModel.entry(item)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: StageHost(stage: stage) { Color.clear } preview: { EmptyView() }.environmentObject(model)); window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        model.present(try await model.open(entry))
        try await openPicture(model, entry); try await openPicture(model, entry)
        try await ready(stage)
        let players = stage.state.windows.compactMap { stage.item($0.id)?.playback }
        for player in players { player.repeatMode = .one }
        players[0].switchDecoder(); players[1].switchDecoder()
        let deadline = Date().addingTimeInterval(20)
        while (players[0].vlc?.videoSize.width ?? 0) <= 0 || (players[1].vlc?.videoSize.width ?? 0) <= 0 || (players[2].player?.currentTime().seconds ?? 0) <= 0.1 {
            guard Date() < deadline else { XCTFail("Concurrent VLC/native rendering did not initialize"); return }
            for player in players { XCTAssertNil(player.error) }; try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(players[0].usingVLC); XCTAssertTrue(players[1].usingVLC); XCTAssertFalse(players[2].usingVLC)
        stage.pauseAll(); players[0].seek(0.5); players[1].seek(1.5); players[2].seek(2.5)
        let seekDeadline = Date().addingTimeInterval(5)
        while abs((players[0].vlc?.time.value?.doubleValue ?? -1000) / 1000 - 0.5) > 0.3 || abs((players[1].vlc?.time.value?.doubleValue ?? -1000) / 1000 - 1.5) > 0.3 {
            guard Date() < seekDeadline else { XCTFail("Concurrent VLC seeks did not settle independently"); return }; try await Task.sleep(for: .milliseconds(50))
        }
        stage.closeAll(); for player in players { XCTAssertNil(player.player) }
        await model.vault.lock()
    }

    /// Moving a file to Recently Deleted closes every window showing it; opening a new main
    /// player replaces the old one and releases its reader.
    func testDeletingAFileClosesItsWindowsAndAMainReplacesTheMain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let url = try model.publicStore.fileURL("Pictures/Photo.png")
        let data = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { _ in UIColor.red.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 16, height: 16)) }; try data.write(to: url)
        let photo = ExplorerEntry(id: "Pictures/Photo.png", name: "Photo.png", kind: .image, size: 0, modified: .distantPast, publicPath: "Pictures/Photo.png")
        let videoPath = "Projects/Mixed.mp4"; try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(videoPath))
        let video = ExplorerEntry(id: videoPath, name: "Mixed.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: videoPath)
        model.present(try await model.open(photo))
        let firstMain = try XCTUnwrap(stage.mainItem)
        model.present(try await model.open(video))
        XCTAssertNil(stage.item(firstMain.id)); XCTAssertTrue(firstMain.stopped)
        XCTAssertEqual(stage.mainItem?.kind, .video)
        try await openPicture(model, photo)
        XCTAssertEqual(stage.items.count, 2)
        model.moveToTrash([photo]); try await model.settled()
        let deadline = Date().addingTimeInterval(10)
        while stage.items.count != 1, Date() < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(stage.items.values.first?.kind, .video, "only the deleted photo's window closed")
    }

    /// Frame-by-frame: exact frame jumps, single steps, and frames saved in a folder beside the video.
    func testFrameByFrameJumpsStepsAndSavesFrames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        let path = "Projects/Frames.mp4"
        try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(path), frames: 48)
        let entry = ExplorerEntry(id: path, name: "Frames.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path)
        model.present(try await model.open(entry))
        let playback = try XCTUnwrap(stage.mainItem?.playback)
        try await waitUntil("frame rate known") { playback.duration > 0 && playback.frameRate > 0 }
        XCTAssertEqual(playback.fps, 12, accuracy: 0.01); XCTAssertEqual(playback.frameCount, 48)
        playback.exactSeeking = true
        playback.go(toFrame: 10)
        try await waitUntil("frame 10") { playback.currentFrame == 10 && abs((playback.playerSeconds ?? 0) * 12 - 10.25) < 0.3 }
        playback.stepFrames(1)
        try await waitUntil("frame 11") { FrameMath.frame(at: playback.playerSeconds ?? 0, fps: 12) == 11 }
        playback.stepFrames(-10)
        try await waitUntil("frame 1") { FrameMath.frame(at: playback.playerSeconds ?? 0, fps: 12) == 1 }
        FrameExport.save([3, 5], playback: playback, entry: entry, model: model) { XCTFail($0) }
        try await waitUntil("frames saved") { ((try? FileManager.default.contentsOfDirectory(atPath: model.publicStore.fileURL("Projects/Frames Frames").path)) ?? []).count == 2 }
        let names = try FileManager.default.contentsOfDirectory(atPath: model.publicStore.fileURL("Projects/Frames Frames").path).sorted()
        XCTAssertEqual(names, ["Frames frame 0003.png", "Frames frame 0005.png"])
        let image = UIImage(contentsOfFile: try model.publicStore.fileURL("Projects/Frames Frames/" + names[0]).path)
        XCTAssertEqual(image?.size, CGSize(width: 96, height: 64))
    }

    /// Two fingers spread on a file: the picture follows them from before it opens, stays where
    /// they lift, and never opens when they came back together first. A thrown picture flies on its
    /// own (catching another changes nothing) and lands whole on the screen.
    func testSpreadPicturesFollowTheFingersAndThrowsLandWhole() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage, live = stage.live
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = true
        let url = try model.publicStore.fileURL("Projects/fixture.mp4"); try await WorkspaceDebugFixture.makeVideo(url)
        let entry = ExplorerEntry(id: "Projects/fixture.mp4", name: "fixture.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/fixture.mp4")
        let safe = StageRect(x: 0, y: 24, width: 1000, height: 700)

        let id = UUID()
        stage.spread(id, frame: CGRect(x: 100, y: 100, width: 300, height: 170), place: StageRect(x: 0.1, y: 0.1, width: 0.3, height: 0.24))
        model.openLoopingPicture(entry, id: id)
        try await waitUntil("spread picture opens") { stage.item(id) != nil }
        XCTAssertEqual(stage.state.window(id)?.mode, .shown(.floating))
        XCTAssertEqual(live.drag?.id, id, "it follows the fingers")
        stage.spread(id, frame: CGRect(x: 200, y: 150, width: 400, height: 225), place: StageRect(x: 0.2, y: 0.18, width: 0.4, height: 0.32))
        XCTAssertEqual(live.drag?.frame.width, 400)
        stage.endSpread(id, close: false)
        XCTAssertNil(live.drag)
        XCTAssertEqual(stage.state.window(id)?.frame.x ?? 0, 0.2, accuracy: 0.0001, "it stays where the fingers lifted")
        XCTAssertEqual(stage.item(id)?.playback?.repeatMode, .one, "it plays over and over")

        stage.spread(id, frame: CGRect(x: -90, y: 150, width: 400, height: 225), place: StageRect(x: -0.09, y: 0.18, width: 0.4, height: 0.32))
        stage.endSpread(id, close: false)
        XCTAssertEqual(stage.state.window(id)?.frame.x ?? -1, 0, accuracy: 0.0001, "spread at the edge, it comes wholly onto the screen")

        let closed = UUID()
        stage.spread(closed, frame: CGRect(x: 0, y: 0, width: 200, height: 120), place: StageRect(x: 0, y: 0, width: 0.2, height: 0.2))
        stage.endSpread(closed, close: true)
        model.openLoopingPicture(entry, id: closed)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(stage.item(closed), "fingers closed before it opened: it never shows")

        let second = UUID()
        stage.spread(second, frame: CGRect(x: 500, y: 400, width: 200, height: 112), place: StageRect(x: 0.5, y: 0.54, width: 0.2, height: 0.16))
        model.openLoopingPicture(entry, id: second)
        try await waitUntil("second picture opens") { stage.item(second) != nil }
        stage.endSpread(second, close: true)
        XCTAssertNil(stage.item(second), "fingers closed again: it closes")

        // Thrown hard at the trailing edge: it runs past it, comes back and rests whole against it.
        let start = CGRect(x: 600, y: 300, width: 240, height: 135)
        live.throwPicture(id, from: start, velocity: CGSize(width: 4000, height: 900), safe: safe)
        var furthest = 0.0
        try await waitUntil("the throw lands") {
            if let frame = live.glides[id] { furthest = max(furthest, Double(frame.maxX)) }
            return live.glides[id] == nil
        }
        XCTAssertGreaterThan(furthest, safe.maxX - 8, "it went past the edge")
        let landed = try XCTUnwrap(stage.state.window(id)).frame.placed(in: safe)
        XCTAssertEqual(landed.maxX, safe.maxX - 8, accuracy: 0.5, "it rests against the edge")
        XCTAssertGreaterThanOrEqual(landed.minY, safe.minY + 8 - 0.5); XCTAssertLessThanOrEqual(landed.maxY, safe.maxY - 8 + 0.5)
        XCTAssertGreaterThan(landed.minY, Double(start.minY) / 1 - 1, "a diagonal throw kept its way down")

        // Caught mid-flight, it stops where it is.
        live.throwPicture(id, from: start, velocity: CGSize(width: -3000, height: 0), safe: safe)
        try await Task.sleep(for: .milliseconds(60))
        let caught = try XCTUnwrap(live.catchPicture(id))
        XCTAssertLessThan(caught.minX, start.minX, "it had flown")
        XCTAssertNil(live.glides[id])
    }

    func testVLCPreparedLoopHandsOffAndCancelsOnSeek() async throws {
        try await runLoopFixture(frames: 120, segment: 6..<42)
    }

    func testVLCTwoSecondABLoop() async throws {
        try await runLoopFixture(frames: 60, segment: 6..<30)
    }

    func testVLCTwoSecondRepeatOne() async throws {
        try await runContinuousRepeatFixture(name: "2s", passes: 9, verifySound: false, direct: false)
    }

    func testVLCMutedAudioClipContinuousRepeat() async throws {
        try await runContinuousRepeatFixture(name: "fallback", passes: 5, verifySound: true, direct: true)
    }

    func testVLCMutedHEVCVariableFrameRateRepeat() async throws {
        try await runContinuousRepeatFixture(name: "hevc-vfr", passes: 6, verifySound: true, direct: true)
    }

    func testVLCSeventeenTenthsHEVCWithCameraTimecodeAndAAC() async throws {
        try await runContinuousRepeatFixture(name: "hevc-17", passes: 6, verifySound: false, direct: true, startsMuted: false)
    }

    /// Same 51-frame HVC1/AAC/timecode camera fixture, but in the owner's muted Repeat One configuration.
    func testVLCMutedSeventeenTenthsHEVCRepeatShowsMovingPicturesAtEveryTurn() async throws {
        try await runContinuousRepeatFixture(name: "hevc-17", passes: 6, verifySound: true, direct: true)
    }

    #if DEBUG
    /// Separate diagnostic-only observation of the VFR continuous input.
    /// The original six-turn acceptance test always runs its own real oracles.
    func testVLCMutedHEVCVariableFrameRateContinuousOutputDiagnostics() async throws {
        try await runContinuousRepeatFixture(name: "hevc-vfr", passes: 6, verifySound: true,
                                             direct: true, continuousDiagnosticsOnly: true)
    }
    #endif

    private func runContinuousRepeatFixture(name: String, passes: Int, verifySound: Bool, direct: Bool,
                                            startsMuted: Bool = true, continuousDiagnosticsOnly: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = startsMuted
        let originalLength = name == "hevc-17" ? 1.7 : 2.0
        let url = try model.publicStore.fileURL("Projects/short.mp4")
        try WorkspaceDebugFixture.copyLoopVideo(url, name: name)
        let entry = ExplorerEntry(id: "Projects/short.mp4", name: "short.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/short.mp4")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: StageHost(stage: stage) { Color.clear } preview: { EmptyView() }.environmentObject(model))
        window.windowLevel = .alert + 1; window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        if direct {
            var state = PreviewWorkspace.fresh
            state.usingVLC = true; state.repeatMode = .one; state.wasPlaying = true
            let opened = try await model.open(entry)
            XCTAssertTrue(stage.open(opened, queue: [entry], state: state))
        } else { model.present(try await model.open(entry)) }
        let p = try XCTUnwrap(stage.mainItem?.playback)
        try await waitUntil("ready") { p.duration > 0 }
        if !direct {
            p.switchDecoder()
            try await waitUntil("VLC draws") { (p.vlc?.videoSize.width ?? 0) > 0 && p.seekable && p.seconds > 0.1 }
            p.repeatMode = .one
        }
        try await waitUntil("continuous VLC input") { p.continuousRepeat && p.vlc?.hasVideoOut == true }
        if direct { XCTAssertEqual(p.vlcPlayers.count, 1, "repeat was prepared before the first VLC frame") }
        let decoder = try XCTUnwrap(p.vlc)
        try await waitUntil("first accepted clock sample") { (p.confirmedContinuousTime ?? -1) >= 0.1 && !p.waiting }
        let period = p.duration
        guard period.isFinite, period > 0 else { XCTFail("No usable VLC repeat period"); return }
        XCTAssertEqual(period, name == "hevc-vfr" ? 1.986953 : originalLength, accuracy: 0.001)
        XCTAssertEqual(p.muted, startsMuted)
        if !startsMuted {
            try await waitUntil("audible track selected on continuous input") {
                decoder.audioTracks.contains(where: \.isSelected) && decoder.audio?.isMuted == false
            }
        }
        #if DEBUG
        if continuousDiagnosticsOnly {
            try await collectContinuousVFROutputDiagnostics(p, decoder: decoder, period: period, root: root)
            return
        }
        #endif
        var lastPass = -1, cuts = 0, previousCut: CFTimeInterval?
        var previousRaw = -1.0
        let deadline = CACurrentMediaTime() + 25
        #if DEBUG
        // Preserve the strict test itself: no extra snapshots, sleeps, or
        // extended deadline. Observe its own actual input even when no next
        // boundary has been accepted. Buffer rows to avoid console I/O during
        // the timed loop, and report the cost of the native property reads.
        let traceStrictVFR = name == "hevc-vfr"
        let strictVFRStartedAt = deadline - 25
        let strictVFREpoch = p.frontSince
        let strictVFRMovie = traceStrictVFR ? p.repeated.movie : nil
        var strictVFRRows: [String] = []
        var nextStrictVFRProbe = strictVFRStartedAt
        var maxStrictVFRRead = 0.0, totalStrictVFRRead = 0.0
        func sampleStrictVFR(final: Bool = false) {
            guard traceStrictVFR, strictVFRRows.count < (final ? 26 : 25) else { return }
            let now = CACurrentMediaTime()
            guard final || now >= nextStrictVFRProbe else { return }
            nextStrictVFRProbe = now + 1
            let same = p.vlc === decoder && p.frontSince == strictVFREpoch
            let accepted = p.continuousReport
            let last = p.lastReport
            let filtered = p.repeatClock.seconds
            let phase = p.timelinePosition()
            var fields = ["elapsed=\(now - strictVFRStartedAt)", "final=\(final)", "cuts=\(cuts)",
                          "sameInput=\(same)", "epoch=\(p.frontSince)", "accepted=\(accepted.map { String($0.seconds) } ?? "-")",
                          "acceptedAge=\(accepted.map { String(now - $0.at) } ?? "-")",
                          "filtered=\(filtered.map { String($0) } ?? "-")",
                          "lastReport=\(last.map { String($0.seconds) } ?? "-")",
                          "lastReportAge=\(last.map { String(now - $0.at) } ?? "-")",
                          "timeline=\(phase)", "playing=\(p.playing)", "waiting=\(p.waiting)", "buffering=\(p.buffering)"]
            if same {
                let raw = decoder.time.value?.doubleValue
                let position = decoder.position
                let state = decoder.state.rawValue
                let nativePlaying = decoder.isPlaying
                let vout = decoder.hasVideoOut
                let cursor = p.input(of: decoder).repeated?.property(forKey: .fileCurrentOffsetKey) as? NSNumber
                fields += ["rawMS=\(raw.map { String($0) } ?? "-")", "position=\(position)", "state=\(state)",
                           "nativePlaying=\(nativePlaying)", "vout=\(vout)", "virtualCursor=\(cursor?.stringValue ?? "-")"]
                // Raw counters are diagnostic, not an assertion, and a large
                // cumulative audio count must not suppress valid video counts.
                if vout, let media = decoder.media {
                    let stats = media.statistics
                    fields += ["decodedVideo=\(stats.decodedVideo)", "displayed=\(stats.displayedPictures)",
                               "late=\(stats.latePictures)", "lost=\(stats.lostPictures)", "decodedAudio=\(stats.decodedAudio)",
                               "playedAudio=\(stats.playedAudioBuffers)", "lostAudio=\(stats.lostAudioBuffers)"]
                } else { fields.append("nativeCounters=unavailable") }
            }
            let cost = CACurrentMediaTime() - now
            maxStrictVFRRead = max(maxStrictVFRRead, cost); totalStrictVFRRead += cost
            fields.append("readMS=\(cost * 1_000)")
            strictVFRRows.append(fields.joined(separator: " "))
        }
        defer {
            if traceStrictVFR {
                if let movie = strictVFRMovie {
                    let audio = diagnosticAudioSampleDescriptions(movie.header)?.joined(separator: ",") ?? "unavailable"
                    print("VLC_VFR_STRICT_ROUTE period=\(movie.duration) sourceDuration=\(movie.sourceDuration) repeats=\(movie.repeats) omitsAudio=\(movie.omitsAudio) sampleDescriptions=\(audio) headerBytes=\(movie.header.count) payloadBytes=\(movie.payload.count) virtualLength=\(movie.length)")
                } else { print("VLC_VFR_STRICT_ROUTE unavailable") }
                for row in strictVFRRows { print("VLC_VFR_STRICT_SAMPLE \(row)") }
                print("VLC_VFR_STRICT_SUMMARY samples=\(strictVFRRows.count) maxReadMS=\(maxStrictVFRRead * 1_000) totalReadMS=\(totalStrictVFRRead * 1_000) cuts=\(cuts)")
            }
        }
        #endif
        while cuts < passes, CACurrentMediaTime() < deadline {
            #if DEBUG
            sampleStrictVFR()
            #endif
            let raw = p.confirmedContinuousTime ?? -1
            if raw >= 0 {
                guard raw.isFinite, raw / period < Double(Int.max) else { XCTFail("Invalid accepted VLC clock: \(raw)"); return }
                guard raw + 0.025 >= previousRaw else { XCTFail("Accepted VLC clock rewound: \(raw) after \(previousRaw)"); return }
                previousRaw = max(previousRaw, raw)
                let pass = Int(raw / period)
                if pass > lastPass, lastPass >= 0 {
                    let now = CACurrentMediaTime(); cuts += 1
                    XCTAssertEqual(pass, lastPass + 1, "a whole repeat disappeared between pictures")
                    if let previousCut { XCTAssertEqual(now - previousCut, period, accuracy: 0.15, "repeat cadence") }
                    previousCut = now
                    XCTAssertLessThan(p.timelinePosition(), 0.6, "the slider must reset with the actual repeat")
                    print("VLC_CONTINUOUS pass=\(pass) accepted=\(raw) decoder=\(decoder.time.value?.doubleValue ?? -1) clock=\(p.timelinePosition())")
                    // Allow the natural display time of one source frame.
                    try await Task.sleep(for: .milliseconds(verifySound ? 90 : 40))
                    let before = root.appendingPathComponent("first-\(cuts).png")
                    decoder.saveVideoSnapshot(at: before.path, withWidth: 48, andHeight: 32)
                    let first = try await checkPicture(before, first: true)
                    try await Task.sleep(for: .milliseconds(300))
                    let after = root.appendingPathComponent("motion-\(cuts).png")
                    decoder.saveVideoSnapshot(at: after.path, withWidth: 48, andHeight: 32)
                    let moved = try await checkPicture(after, first: nil)
                    XCTAssertGreaterThan(moved, first + 8, "first frame froze at repeat \(cuts)")
                    XCTAssertLessThan(p.timelinePosition(), 1.2, "no stale seek slider jump after a repeat")
                }
                lastPass = max(lastPass, pass)
            }
            guard p.vlc === decoder else { XCTFail("The decoder restarted during a continuous pass"); return }
            guard p.playing && !p.waiting && decoder.hasVideoOut else { XCTFail("Continuous VLC output stalled"); return }
            XCTAssertGreaterThanOrEqual(p.timelinePosition(), 0)
            XCTAssertLessThanOrEqual(p.timelinePosition(), period)
            try await Task.sleep(for: .milliseconds(12))
        }
        #if DEBUG
        sampleStrictVFR(final: true)
        #endif
        XCTAssertEqual(cuts, passes)
        XCTAssertEqual(p.vlcPlayers.count, 1, "only one decoder in steady state")
        p.go(to: 0.75)
        try await waitUntil("logical seek after many passes") {
            let raw = p.confirmedContinuousTime ?? -1
            return raw > 0.5 && raw < 1.15 && abs(p.seconds - 0.75) < 0.4
        }
        p.pause()
        try await waitUntil("VLC actually paused") { decoder.state == .paused && !decoder.isPlaying }
        try await Task.sleep(for: .milliseconds(100))
        let paused = p.seconds
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(p.seconds, paused, accuracy: 0.1)
        p.play()
        if verifySound {
            XCTAssertTrue(p.muted)
            // Inspect VLC, not just our model. An input with a retained audio track must
            // unmute without restarting; a video-only input instead needs a replacement.
            let retained = !decoder.audioTracks.isEmpty
            p.unmute()
            try await waitUntil("VLC actually playing a selected, unmuted audio track") {
                guard let active = p.vlc else { return false }
                return active.isPlaying && active.audio?.isMuted == false && active.audioTracks.contains(where: \.isSelected)
            }
            if retained {
                XCTAssertTrue(p.vlc === decoder, "no decoder restart for audio that was already present")
            } else {
                XCTAssertFalse(p.vlc === decoder, "a video-only source cannot provide the original audio")
            }
            if name == "fallback" {
                try await waitUntil("audible AAC padding no longer requires a seek on every pass") {
                    p.continuousRepeat && !(p.vlc?.audioTracks.isEmpty ?? true)
                }
            }
            XCTAssertFalse(p.muted)
            XCTAssertEqual(p.repeatMode, .one)
        }
        // The VFR fixture's video period is 1.986953 s; the original container is
        // 2.000 s. The latter is the oracle only when the original input is restored.
        p.repeatMode = .off
        try await waitUntil("original VLC input and container duration restored") {
            !p.continuousRepeat && p.vlc !== decoder && abs(p.duration - originalLength) < 0.01
        }
        XCTAssertEqual(p.duration, originalLength, accuracy: 0.01)
    }

    #if DEBUG
    /// Inspect the actual repeated MP4's audio sample description, not the
    /// source extension or the mute preference. The writer emits ftyp, moov,
    /// and an mdat header for virtual media; do not walk the enormous mdat.
    private func diagnosticAudioSampleDescriptions(_ header: Data) -> [String]? {
        typealias Part = (name: String, body: Range<Int>, end: Int)
        guard header.startIndex == 0 else { return nil }
        func u32(_ at: Int) -> Int? {
            guard at >= 0, at <= header.count - 4 else { return nil }
            return header[at..<(at + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        func part(at: Int, limit: Int) -> Part? {
            guard at >= 0, limit <= header.count, at <= limit - 8, let size = u32(at),
                  size >= 8, size <= limit - at else { return nil }
            let name = String(decoding: header[(at + 4)..<(at + 8)], as: UTF8.self)
            return (name, (at + 8)..<(at + size), at + size)
        }
        func parts(_ range: Range<Int>) -> [Part]? {
            var at = range.lowerBound, result: [Part] = []
            while at < range.upperBound {
                guard result.count < 128, let item = part(at: at, limit: range.upperBound) else { return nil }
                result.append(item); at = item.end
            }
            return result
        }
        func child(_ name: String, of parent: Part) -> Part? {
            parts(parent.body)?.first(where: { $0.name == name })
        }
        guard let ftyp = part(at: 0, limit: header.count), ftyp.name == "ftyp",
              let moov = part(at: ftyp.end, limit: header.count), moov.name == "moov",
              let tracks = parts(moov.body) else { return nil }
        var audio: [String] = []
        for track in tracks where track.name == "trak" {
            guard let mdia = child("mdia", of: track), let handler = child("hdlr", of: mdia),
                  handler.body.count >= 12 else { return nil }
            let at = handler.body.lowerBound + 8
            guard header[at..<(at + 4)].elementsEqual("soun".utf8) else { continue }
            guard let minf = child("minf", of: mdia), let stbl = child("stbl", of: minf),
                  let stsd = child("stsd", of: stbl), stsd.body.count >= 8,
                  let count = u32(stsd.body.lowerBound + 4),
                  let entries = parts((stsd.body.lowerBound + 8)..<stsd.body.upperBound),
                  entries.count == count else { return nil }
            audio.append(contentsOf: entries.map { $0.name })
        }
        return audio
    }

    /// Fixed wall-relative sample positions continue even if the accepted
    /// repeat clock freezes. Extra snapshots/stats are deliberately outside
    /// the six-boundary acceptance fixture; their call costs are measured.
    private func collectContinuousVFROutputDiagnostics(_ p: PlaybackController, decoder: VLCMediaPlayer,
                                                       period: Double, root: URL) async throws {
        let movie = try XCTUnwrap(p.repeated.movie)
        let audio = try XCTUnwrap(diagnosticAudioSampleDescriptions(movie.header), "actual repeated MP4 audio sample descriptions")
        let anchor = try XCTUnwrap(p.confirmedContinuousTime)
        guard anchor.isFinite, anchor >= 0, period.isFinite, period > 0 else { XCTFail("no valid continuous diagnostic anchor"); return }
        let began = CACurrentMediaTime(), epoch = p.frontSince
        let firstBoundary = (floor(anchor / period) + 1) * period
        let offsets = [0.10, 0.45, 1.25]
        let deadline = began + min(20, firstBoundary - anchor + 6 * period + 1)
        let route = audio.isEmpty ? "no-audio" : (audio.allSatisfy { $0 == "sowt" } ? "pcm-sowt" : audio.joined(separator: ","))
        let trackInfo = decoder.audioTracks.map {
            "\(PlaybackController.fourCC($0.fourcc))/\($0.isSelected)"
        }.joined(separator: ",")
        print("VLC_VFR_ROUTE moviePeriod=\(movie.duration) sourceDuration=\(movie.sourceDuration) repeats=\(movie.repeats) movieOmitsAudio=\(movie.omitsAudio) sampleDescription=\(route) nativeTracks=\(trackInfo) headerBytes=\(movie.header.count) payloadBytes=\(movie.payload.count) virtualLength=\(movie.length)")
        XCTAssertEqual(movie.omitsAudio, audio.isEmpty, "audio route must agree with the actual repeated header")
        let anchorReport = p.confirmedContinuousTime
        var rows: [String] = [], colors = 0, laterColors = 0, readSamples = 0, skipped = 0
        var positiveDisplayDeltas = 0, priorStats: [UInt64]?
        var maxRead = 0.0, maxSnapshot = 0.0, maxSample = 0.0
        func ms(_ seconds: Double) -> String {
            guard seconds.isFinite, abs(seconds) < 1e12 else { return "invalid" }
            return String(Int((seconds * 1_000).rounded()))
        }
        defer {
            for row in rows { print("VLC_VFR_PROBE \(row)") }
            print("VLC_VFR_PROBE diagnostic-only route=\(route) anchor=\(anchor) anchorAfterTrackRead=\(anchorReport.map { String($0) } ?? "-") actualReads=\(readSamples) sameInputColors=\(colors) postSecondWallPassColors=\(laterColors) positiveDisplayDeltas=\(positiveDisplayDeltas) skipped=\(skipped) maxReadMS=\(ms(maxRead)) maxSnapshotCallMS=\(ms(maxSnapshot)) maxSampleMS=\(ms(maxSample)) wallMS=\(ms(CACurrentMediaTime() - began))")
        }
        for pass in 0..<6 {
            for (index, offset) in offsets.enumerated() {
                // Wall prediction only; this is not proof of a decoder pass or PTS.
                let target = began + (firstBoundary - anchor) + Double(pass) * period + offset
                while CACurrentMediaTime() < target, CACurrentMediaTime() < deadline {
                    try await Task.sleep(for: .milliseconds(15))
                }
                let at = CACurrentMediaTime()
                guard at < deadline else { break }
                // Never bunch late snapshot calls together or relabel a missed position.
                if at - target > 0.3 {
                    skipped += 1
                    rows.append("wallPass=\(pass + 1) plannedOffsetMS=\(ms(offset)) missedMS=\(ms(at - target))")
                    continue
                }
                let same = p.vlc === decoder && p.frontSince == epoch
                guard same else {
                    rows.append("wallPass=\(pass + 1) plannedOffsetMS=\(ms(offset)) originalInputLost=true atMS=\(ms(at - began)) active=\(String(describing: p.vlc.map { ObjectIdentifier($0) }))")
                    continue
                }
                let accepted = p.confirmedContinuousTime, raw = decoder.time.value?.doubleValue
                let position = decoder.position, nativeState = decoder.state.rawValue
                let playing = decoder.isPlaying, vout = decoder.hasVideoOut, waiting = p.waiting
                let timeline = p.timelinePosition()
                // The virtual cursor is where VLC has actually read, not a media
                // timestamp; read-ahead can precede both output and native clock.
                let cursor = p.input(of: decoder).repeated?.property(forKey: .fileCurrentOffsetKey) as? NSNumber
                let values: [UInt64]? = vout ? decoder.media.map { media in
                    let stats = media.statistics
                    return [stats.decodedVideo, stats.displayedPictures, stats.latePictures, stats.lostPictures,
                            stats.decodedAudio, stats.playedAudioBuffers, stats.lostAudioBuffers]
                } : nil
                let plausible = values?.allSatisfy { $0 <= 100_000 } == true
                var delta = "-", counterStatus = "unavailable"
                if let values, plausible {
                    if let priorStats {
                        if zip(values, priorStats).allSatisfy({ $0.0 >= $0.1 }) {
                            delta = zip(values, priorStats).map { String($0.0 - $0.1) }.joined(separator: ",")
                            if values[1] > priorStats[1] { positiveDisplayDeltas += 1 }
                            counterStatus = "monotone"
                        } else { counterStatus = "decreased" }
                    } else { counterStatus = "baseline" }
                    priorStats = values
                } else { priorStats = nil }
                let readAt = CACurrentMediaTime()
                readSamples += 1; maxRead = max(maxRead, readAt - at)
                let snapshot = root.appendingPathComponent("vfr-diagnostic-\(pass)-\(index).png")
                if vout { decoder.saveVideoSnapshot(at: snapshot.path, withWidth: 48, andHeight: 32) }
                let requestedAt = CACurrentMediaTime()
                maxSnapshot = max(maxSnapshot, requestedAt - readAt)
                let until = min(deadline, requestedAt + 0.25)
                if vout {
                    while !FileManager.default.fileExists(atPath: snapshot.path), CACurrentMediaTime() < until {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let fileAt = CACurrentMediaTime()
                let sameAfter = p.vlc === decoder && p.frontSince == epoch
                var rgb = "-"
                if sameAfter, let image = UIImage(contentsOfFile: snapshot.path)?.cgImage,
                   let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    if let pixel = context.data?.assumingMemoryBound(to: UInt8.self) {
                        rgb = "\(pixel[0]),\(pixel[1]),\(pixel[2])"; colors += 1
                        if pass >= 2 { laterColors += 1 }
                    }
                }
                let finished = CACurrentMediaTime()
                maxSample = max(maxSample, finished - at)
                rows.append("wallPass=\(pass + 1) plannedOffsetMS=\(ms(offset)) observedMS=\(ms(at - began)) scheduleLagMS=\(ms(at - target)) accepted=\(accepted.map { String($0) } ?? "-") rawMS=\(raw.map { String($0) } ?? "-") position=\(position) timeline=\(timeline) state=\(nativeState) nativePlaying=\(playing) waiting=\(waiting) vout=\(vout) virtualCursor=\(cursor?.stringValue ?? "-") rgb=\(rgb) sameInput=\(sameAfter) counters=\(values?.map { String($0) }.joined(separator: ",") ?? "-") counterStatus=\(counterStatus) delta=\(delta) readMS=\(ms(readAt - at)) snapshotCallMS=\(ms(requestedAt - readAt)) fileWaitMS=\(ms(fileAt - requestedAt)) decodeMS=\(ms(finished - fileAt))")
            }
        }
        // Diagnostic collection only: no color motion or timing oracle is
        // weakened. A stalled picture is meaningful evidence, not a success.
        XCTAssertGreaterThanOrEqual(readSamples, 8, "diagnostic needs actual native reads across predicted passes")
        XCTAssertGreaterThanOrEqual(colors, 6, "diagnostic needs independent decoded pictures")
        XCTAssertGreaterThanOrEqual(laterColors, 2, "must observe output beyond the second predicted pass")
    }
    #endif

    /// Clips no endless file can be made of (and everything longer) take turns between two players.
    func testVLCTwoSecondRepeatWithWaitingPlayer() async throws {
        PlaybackController.repeatsInMemory = false
        defer { PlaybackController.repeatsInMemory = true }
        try await runLoopFixture(frames: 24, segment: 0..<24)
    }

    #if DEBUG
    /// Diagnostic collection only. The three original VLC behavior tests must
    /// still pass independently; passing this selector is not a playback pass.
    func testVLCFallbackClockAndDecodedOutputDiagnostics() async throws {
        PlaybackController.repeatsInMemory = false
        defer { PlaybackController.repeatsInMemory = true }
        try await runLoopFixture(frames: 24, segment: 0..<24, diagnosticOnly: true)
    }

    func testVLCABStartupClockAndDecodedOutputDiagnostics() async throws {
        try await runLoopFixture(frames: 60, segment: 6..<30, diagnosticOnly: true)
    }

    #endif

    /// Test the exact production predicate, without any player allocation or
    /// dependence on a simulator's timing. B and duration are media seconds.
    func testPreparedABNativeGuardRetainsHalfSecondWallAndMediaMargins() {
        var input = VLCInput()
        input.origin = 0.5
        let loop = PlaybackController.LoopRange(start: 0.5, end: 2.5, full: false)
        for (rate, margin) in [(0.25, 0.5), (0.5, 0.5), (1.0, 0.5), (2.0, 1.0), (4.0, 2.0)] {
            func omit(duration: Double) -> Bool {
                PlaybackController.usesPreparedABTurnWithoutNativeGuard(input: input, loop: loop,
                    managed: true, guarded: true, video: true, streamed: false, duration: duration, rate: rate)
            }
            XCTAssertTrue(omit(duration: loop.end + margin), "allowed exactly on margin at \(rate)x")
            XCTAssertTrue(omit(duration: loop.end + margin + 0.001), "clear of EOF at \(rate)x")
            XCTAssertFalse(omit(duration: loop.end + margin - 0.001), "retain guard just inside safety margin at \(rate)x")
            XCTAssertFalse(omit(duration: loop.end), "retain guard at physical EOF")
        }
        for rate in [Double.nan, Double.infinity, 0, -1] {
            XCTAssertFalse(PlaybackController.usesPreparedABTurnWithoutNativeGuard(input: input, loop: loop,
                managed: true, guarded: true, video: true, streamed: false, duration: 10, rate: rate))
        }
    }

    /// Standby custody and every excluded playback mode retain the existing
    /// native guard/loop behavior. Full/continuous repeat remains unchanged.
    func testPreparedABNativeGuardOnlyOmittedForMatchingLocalForwardStandby() {
        var input = VLCInput()
        input.origin = 0.5
        let normal = PlaybackController.LoopRange(start: 0.5, end: 2.5, full: false)
        func omit(_ input: VLCInput, _ loop: PlaybackController.LoopRange? = .init(start: 0.5, end: 2.5, full: false),
                  managed: Bool = true, guarded: Bool = true, video: Bool = true,
                  streamed: Bool = false, duration: Double = 10) -> Bool {
            PlaybackController.usesPreparedABTurnWithoutNativeGuard(input: input, loop: loop,
                managed: managed, guarded: guarded, video: video, streamed: streamed, duration: duration, rate: 1)
        }
        XCTAssertTrue(omit(input))
        XCTAssertFalse(omit(input, nil))
        XCTAssertFalse(omit(input, managed: false), "not the owned front, seeking or held")
        XCTAssertFalse(omit(input, guarded: false), "no waiting or leaving decoder: native exact B")
        XCTAssertFalse(omit(input, video: false), "audio uses its existing loop")
        XCTAssertFalse(omit(input, streamed: true), "streaming uses its existing guard")
        XCTAssertFalse(omit(input, duration: .nan))
        XCTAssertFalse(omit(input, duration: .infinity))
        XCTAssertFalse(omit(input, .init(start: 0.5, end: 2.5, full: true)), "full repeat")
        XCTAssertFalse(omit(input, .init(start: 0.5, end: 2.5, full: false, back: 0.5...2.5)), "reverse traversal")
        XCTAssertFalse(omit(input, .init(start: 0.5, end: 0.5, full: false)), "invalid span")
        XCTAssertTrue(omit(input, .init(start: 0.5, end: 3.5, full: false)), "3-second length boundary")
        XCTAssertFalse(omit(input, .init(start: 0.5, end: 3.501, full: false)), "longer loop")
        var continuous = input; continuous.period = 2
        XCTAssertFalse(omit(continuous), "ordinary continuous movie")
        var existing = input; existing.ownLoop = normal
        XCTAssertFalse(omit(existing), "never remove or change any existing native AB loop")
        var unprepared = input; unprepared.origin = 0
        XCTAssertFalse(omit(unprepared), "original input")
        var mismatched = input; mismatched.origin = 0.502
        XCTAssertFalse(omit(mismatched), "not prepared at the current A")
        var matching = input; matching.origin = 0.5004
        XCTAssertTrue(omit(matching), "millisecond rounding at preparation")
    }

    private func runLoopFixture(frames: Int, segment: Range<Int>, diagnosticOnly: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = frames != 24
        let url = try model.publicStore.fileURL("Projects/turn.mp4")
        try WorkspaceDebugFixture.copyLoopVideo(url, name: frames == 24 ? "fallback" : (frames == 60 ? "ab2" : "ab3"))
        let entry = ExplorerEntry(id: "Projects/turn.mp4", name: "turn.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/turn.mp4")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: StageHost(stage: stage) { Color.clear } preview: { EmptyView() }.environmentObject(model))
        window.windowLevel = .alert + 1
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        model.present(try await model.open(entry))
        let p = try XCTUnwrap(stage.mainItem?.playback)
        try await waitUntil("ready") { p.duration > 0 }
        #if DEBUG
        let handoffs = VLCLoopTrace()
        p.vlcLoopTrace = handoffs
        defer {
            p.vlcLoopTrace = nil
            for event in handoffs.records { print("VLC_LOOP_TRACE \(event)") }
            print("VLC_LOOP_TRACE omitted=\(handoffs.omitted)")
            for timing in handoffs.timings { print("VLC_LOOP_TIMING \(timing)") }
            print("VLC_LOOP_TIMING omitted=\(handoffs.timingOmitted) traceObservation \(handoffs.observationSummary)")
            if segment.lowerBound > 0 {
                print("VLC_AB_GUARD_POLICY omittedEpochs=\(handoffs.omittedABGuardEpochs.count)")
                XCTAssertGreaterThanOrEqual(handoffs.omittedABGuardEpochs.count, 3, "real prepared turns must exercise the production guard policy")
            }
        }
        #endif
        p.switchDecoder()
        try await waitUntil("VLC draws") { (p.vlc?.videoSize.width ?? 0) > 0 && p.seekable && p.seconds > 0.1 }
        let start = Double(segment.lowerBound) / 12, end = Double(segment.upperBound) / 12
        let mode = start == 0 ? "repeat" : "AB"
        let label = "\(mode)-\(segment.count)"
        // Catch even a single publication between display refreshes.
        var warnings = 0
        let indexObserver = p.$seekable.sink { if !$0 { warnings += 1 } }
        defer { indexObserver.cancel() }
        if start == 0 {
            XCTAssertEqual(p.duration, 2, accuracy: 0.01)
            p.repeatMode = .one
        } else { p.setLoop(ABLoop(start: start, end: end)) }
        #if DEBUG
        if diagnosticOnly {
            try await collectVLCOutputDiagnostics(p, start: start, end: end, label: label)
            return
        }
        #endif
        try await checkVLCBoundaries(p, start: start, end: end, label: label)
        XCTAssertEqual(warnings, 0, "an indexed clip briefly claimed that it could not seek")
        guard frames == 120 else { return }
        XCTAssertTrue(p.playing)
        p.go(to: 3.15)
        p.beginScrub(); p.scrub(to: 1.5, rate: 1); p.pause(); p.endScrub()
        let held = p.vlc
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertTrue(p.vlc === held)
        XCTAssertFalse(p.playing)
        XCTAssertEqual(p.seconds, 1.5, accuracy: 0.05)
        try await waitUntil("VLC confirms the last paused scrub frame") {
            // A fresh A–B input physically begins at A. Independently add
            // that fixture offset to VLCKit's decoder clock, not the UI clock.
            abs((held?.time.value?.doubleValue ?? -1000) / 1000 + start - 1.5) < 0.25
        }
        XCTAssertEqual(p.seconds, 1.5, accuracy: 0.05)
        p.clearLoop()
        XCTAssertEqual(p.vlcPlayers.count, 1)
        p.repeatMode = .one
        p.play()
        p.go(to: p.duration - 2.5)
        let began = CACurrentMediaTime()
        var highest = 0.0, last = 0.0, internalTurns = 0
        try await waitUntil("repeat one hands off near EOF") {
            if p.vlc != nil && p.vlc !== held && p.seconds < 1.5 { return true }
            if last - p.seconds > 2 {
                internalTurns += 1
                let clocks = p.vlcPlayers.map { "\($0.state.rawValue)@\($0.time.value?.intValue ?? -1)" }
                print("VLC_REPEAT rewind from=\(last) to=\(p.seconds) original=\(p.vlc === held) clocks=\(clocks)")
            }
            last = p.seconds
            highest = max(highest, last)
            return false
        }
        print("VLC_REPEAT elapsed=\(CACurrentMediaTime() - began) highest=\(highest) last=\(last) internalTurns=\(internalTurns) slots=\(p.vlcPlayers.count) playing=\(p.playing) waiting=\(p.waiting)")
        XCTAssertGreaterThan(highest, p.duration - 1, "plays through the last second")
        XCTAssertEqual(internalTurns, 0, "standby wins the first turn")
        XCTAssertTrue(p.playing)
        p.pause()
        p.go(to: 1.5)
        p.switchToApple()
        try await waitUntil("Apple restores paused VLC position") { abs((p.playerSeconds ?? -1) - 1.5) < 0.05 }
        XCTAssertNil(p.vlc)
        XCTAssertFalse(p.playing)
    }

    #if DEBUG
    /// Separate deliberately instrumented run: snapshots and native statistics
    /// can block, so never take these extra observations during a behavior
    /// timing interval. Phase is wall time since *that* front promotion, not
    /// the possibly broken time label. Display/decoder/audio counters are
    /// independent observations, not PTS and not a production clock.
    private func collectVLCOutputDiagnostics(_ p: PlaybackController, start: Double, end: Double, label: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let traceStart = CACurrentMediaTime(), initialEpoch = p.frontSince
        let deadline = traceStart + 28
        let offsets = [0.08, 0.35, 0.8, 1.4]
        var epochs: [CFTimeInterval] = []
        var done: [CFTimeInterval: Set<Int>] = [:]
        var countersAtEpoch: [CFTimeInterval: [UInt64]] = [:]
        var rows: [String] = []
        var validColors = 0, validCounters = 0, attempted = 0, missedSamples = 0
        var colorsAtEpoch: [CFTimeInterval: [String]] = [:]
        var greensAtEpoch: [CFTimeInterval: [Int]] = [:]
        var positiveDisplayDeltas = 0
        var maxSampleCost = 0.0, maxReadCost = 0.0, maxRequestCost = 0.0
        func append(_ row: String) { if rows.count < 40 { rows.append(row) } }
        func ms(_ seconds: Double) -> String {
            guard seconds.isFinite, abs(seconds) < 1e12 else { return "invalid" }
            return String(Int((seconds * 1000).rounded()))
        }
        defer {
            for row in rows { print("VLC_OUTPUT_PROBE \(label) \(row)") }
            for epoch in epochs {
                let colors = colorsAtEpoch[epoch] ?? []
                let greens = greensAtEpoch[epoch] ?? []
                let span = (greens.max() ?? 0) - (greens.min() ?? 0)
                print("VLC_OUTPUT_PROBE \(label) epochMS=\(ms(epoch - traceStart)) sampleColors=\(colors.joined(separator: "|")) distinctColors=\(Set(colors).count) greenSpan=\(span)")
            }
            let sampledEpochs = colorsAtEpoch.values.filter { $0.count >= 2 }.count
            let changingEpochs = greensAtEpoch.values.filter { (($0.max() ?? 0) - ($0.min() ?? 0)) > 10 }.count
            print("VLC_OUTPUT_PROBE \(label) diagnostic-only epochs=\(epochs.count) attempted=\(attempted) decodedColors=\(validColors) multiColorSamples=\(sampledEpochs) meaningfulGreenChangeEpochs=\(changingEpochs) plausibleCounterSamples=\(validCounters) positiveDisplayDeltas=\(positiveDisplayDeltas) missedSamples=\(missedSamples) maxReadMS=\(ms(maxReadCost)) maxSnapshotCallMS=\(ms(maxRequestCost)) maxSampleMS=\(ms(maxSampleCost)) wallMS=\(ms(CACurrentMediaTime() - traceStart))")
        }

        // Take at most four snapshots per promotion, for at most five actual
        // front epochs. No spinning or synchronous repeated polling of VLC.
        while CACurrentMediaTime() < deadline, attempted < 20 {
            guard let active = p.vlc, p.frontSince > initialEpoch, p.playing else {
                try await Task.sleep(for: .milliseconds(25)); continue
            }
            let epoch = p.frontSince
            if !epochs.contains(epoch) {
                if epochs.count == 5 { break }
                epochs.append(epoch)
            }
            let age = CACurrentMediaTime() - epoch
            let prior = done[epoch] ?? []
            let due = offsets.indices.filter { offsets[$0] <= age && !prior.contains($0) }
            guard let index = due.last else { try await Task.sleep(for: .milliseconds(20)); continue }
            done[epoch, default: []].formUnion(due)
            missedSamples += max(0, due.count - 1)
            attempted += 1
            let snapshotPath = root.appendingPathComponent("probe-\(attempted).png")
            let began = CACurrentMediaTime()
            let displayed = p.seconds
            let rawMS = active.time.value?.doubleValue
            let cachedPosition = active.position
            let playerState = active.state.rawValue
            let playing = active.isPlaying
            let vout = active.hasVideoOut
            let inputOrigin = p.input(of: active).origin
            // VLCMedia.statistics is the public libvlc media statistics API;
            // valid monotone counters are useful evidence of actual decoder
            // output, but the wrapper cannot report the getter's success.
            // Reject implausible values for these tiny fixture clips rather
            // than accidentally presenting unset native counters as proof.
            let values: [UInt64]? = vout && playing ? active.media.map { media in
                let stats = media.statistics
                return [stats.decodedVideo, stats.displayedPictures, stats.latePictures,
                        stats.lostPictures, stats.decodedAudio, stats.playedAudioBuffers, stats.lostAudioBuffers]
            } : nil
            let plausible = vout && playing && (values?.allSatisfy { $0 <= 10_000 } == true)
            var delta = "-", counterStatus = "unavailable"
            if plausible, let values {
                if let previous = countersAtEpoch[epoch] {
                    if zip(values, previous).allSatisfy({ $0.0 >= $0.1 }) {
                        delta = zip(values, previous).map { String($0.0 - $0.1) }.joined(separator: ",")
                        counterStatus = "monotone"; validCounters += 1
                        if values[1] > previous[1] { positiveDisplayDeltas += 1 }
                    } else { counterStatus = "decreased" }
                } else { counterStatus = "baseline" }
                countersAtEpoch[epoch] = values
            } else { countersAtEpoch[epoch] = nil }
            let afterRead = CACurrentMediaTime()
            maxReadCost = max(maxReadCost, afterRead - began)
            if vout, p.vlc === active, p.frontSince == epoch {
                active.saveVideoSnapshot(at: snapshotPath.path, withWidth: 48, andHeight: 32)
            }
            let afterRequest = CACurrentMediaTime()
            maxRequestCost = max(maxRequestCost, afterRequest - afterRead)
            // The request itself may be synchronous. The additional wait is
            // bounded; a missing file is not a successful frame sample.
            let waitUntil = min(deadline, afterRequest + 0.3)
            if vout {
                while !FileManager.default.fileExists(atPath: snapshotPath.path), CACurrentMediaTime() < waitUntil {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            let fileReady = CACurrentMediaTime()
            let sameEpoch = p.vlc === active && p.frontSince == epoch
            var rgb = "-"
            if sameEpoch, let image = UIImage(contentsOfFile: snapshotPath.path)?.cgImage,
               let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                       bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                if let pixel = context.data?.assumingMemoryBound(to: UInt8.self) {
                    rgb = "\(pixel[0]),\(pixel[1]),\(pixel[2])"; validColors += 1
                    colorsAtEpoch[epoch, default: []].append(rgb)
                    greensAtEpoch[epoch, default: []].append(Int(pixel[1]))
                }
            }
            let finished = CACurrentMediaTime()
            maxSampleCost = max(maxSampleCost, finished - began)
            // Log *when* the request and file read occurred; an image is an
            // output observation in that interval, not an exact PTS sample.
            // Never assign a completing snapshot to a newly promoted player.
            append("player=\(ObjectIdentifier(active)) epochMS=\(ms(epoch - traceStart)) traceEpochMS=\(p.vlcLoopTrace?.stamp(epoch) ?? "-") inputOriginMS=\(ms(inputOrigin)) plannedMS=\(ms(offsets[index])) observedMS=\(ms(began - epoch)) acceptedMS=\(ms(displayed)) rawMS=\(rawMS.map { String($0) } ?? "-") position=\(cachedPosition) state=\(playerState) playing=\(playing) vout=\(vout) counters=\(values?.map { String($0) }.joined(separator: ",") ?? "-") plausibleCounters=\(plausible) counterStatus=\(counterStatus) delta=\(delta) rgb=\(rgb) sameEpoch=\(sameEpoch) requestAtMS=\(ms(afterRead - epoch)) fileReadAtMS=\(ms(fileReady - epoch)) statsReadMS=\(ms(afterRead - began)) snapshotCallMS=\(ms(afterRequest - afterRead)) fileWaitMS=\(ms(fileReady - afterRequest)) decodeMS=\(ms(finished - fileReady))")
            try await Task.sleep(for: .milliseconds(15))
        }
        print("VLC_OUTPUT_PROBE \(label) counter-order=decodedVideo,displayedPictures,latePictures,lostPictures,decodedAudio,playedAudioBuffers,lostAudioBuffers expectedPassMS=\(ms(end - start))")
        // These assert diagnostic collection succeeded, not correct looping,
        // clock accuracy, audio output, or exact frame timing. The original
        // independent behavior assertions are not executed by this selector.
        XCTAssertGreaterThanOrEqual(epochs.count, 3, "diagnostic needs at least three distinct promoted inputs")
        XCTAssertGreaterThanOrEqual(validColors, 6, "diagnostic needs actual decoded output on multiple passes")
        XCTAssertGreaterThanOrEqual(colorsAtEpoch.values.filter { $0.count >= 2 }.count, 2, "diagnostic needs several positions on more than one promoted input")
        XCTAssertGreaterThan(positiveDisplayDeltas, 0, "diagnostic could not confirm a positive displayed-picture counter delta; inspect RGB evidence separately")
    }
    #endif

    /// Read the decoder output directly. A UIKit snapshot cannot see the
    /// separate video surface. The fixture uses blue before A and red from B.
    @discardableResult private func checkPicture(_ path: URL, first: Bool?) async throws -> Int {
        let deadline = CACurrentMediaTime() + 1
        while !FileManager.default.fileExists(atPath: path.path), CACurrentMediaTime() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let image = try XCTUnwrap(UIImage(contentsOfFile: path.path)?.cgImage)
        let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        pixel.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgb = try XCTUnwrap(pixel.data?.assumingMemoryBound(to: UInt8.self))
        print("VLC_PICTURE first=\(String(describing: first)) rgb=\(rgb[0]),\(rgb[1]),\(rgb[2])")
        XCTAssertGreaterThan(Int(rgb[1]), max(Int(rgb[0]), Int(rgb[2])) + 20, "picture outside the green loop")
        if first == true { XCTAssertLessThan(rgb[1], 140, "the incoming picture should be near A") }
        if first == false { XCTAssertGreaterThan(rgb[1], 170, "the outgoing picture should be near B") }
        return Int(rgb[1])
    }

    private func checkVLCBoundaries(_ p: PlaybackController, start: Double, end: Double, label: String) async throws {
        var previousCut: CFTimeInterval?
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Snapshot conversion can block the caller. Measure three handoffs
        // without it, then check the pictures in both directions.
        var intervals: [Double] = []
        var decoders = Set<ObjectIdentifier>()
        for pass in 1...5 {
            let before = root.appendingPathComponent("before-\(pass).png")
            let after = root.appendingPathComponent("after-\(pass).png")
            var requested = false
            let outgoing = try XCTUnwrap(p.vlc)
            let began = CACurrentMediaTime()
            let deadline = began + end - start + 1
            var nearEnd = false, waitingAtCut = false
            var trace = [String](), lastTime = -1.0, lastRaw = -1
            var prepared: Int?, preroll: Double?
            while p.vlc === outgoing && CACurrentMediaTime() < deadline {
                let raw = outgoing.time.value?.intValue ?? -1
                if p.seconds != lastTime || raw != lastRaw {
                    lastRaw = raw
                    lastTime = p.seconds
                    trace.append("\(Int((CACurrentMediaTime() - began) * 1000))@\(Int(lastTime * 1000))/\(raw)")
                }
                if prepared == nil, let waiting = p.standby, waiting.ready {
                    prepared = waiting.player.time.value?.intValue
                }
                if let began = p.prerolledAt { preroll = began }
                if p.seconds > end - 0.75 { nearEnd = true }
                if pass >= 4, !requested, nearEnd, p.timelinePosition() >= end - 0.21,
                   outgoing.isPlaying, outgoing.videoSize.width > 0 {
                    requested = true
                    outgoing.saveVideoSnapshot(at: before.path, withWidth: 48, andHeight: 32)
                }
                if nearEnd && (!p.playing || p.waiting) { waitingAtCut = true }
                try await Task.sleep(for: .milliseconds(nearEnd ? 8 : 40))
            }
            let now = CACurrentMediaTime()
            let incoming = try XCTUnwrap(p.vlc)
            decoders.insert(ObjectIdentifier(outgoing))
            decoders.insert(ObjectIdentifier(incoming))
            let clocks = p.vlcPlayers.map { "\($0.state.rawValue)@\($0.time.value?.intValue ?? -1)" }
            let interval = previousCut.map { now - $0 }
            print("VLC_AB \(label) pass=\(pass) interval=\(interval ?? 0) clocks=\(clocks) waiting=\(waitingAtCut)")
            print("VLC_START preparedMS=\(prepared ?? -9999) preroll=\(preroll.map { now - $0 } ?? 0) restart=\(p.resumeLatency)")
            print("VLC_TIMING \(label) \(trace.joined(separator: " "))")
            guard incoming !== outgoing else { XCTFail("No prepared handoff on \(label) pass \(pass)"); return }
            XCTAssertFalse(waitingAtCut, "playback stalled at the handoff on pass \(pass)")
            XCTAssertTrue(nearEnd, "pass \(pass) played through the last second")
            // The old picture stays a moment behind the new one: nothing black between them.
            let canvas = try XCTUnwrap(incoming.drawable as? UIView)
            XCTAssertEqual(canvas.alpha, 1)
            XCTAssertTrue(canvas.superview?.subviews.last === canvas, "the player that took over is on top")
            XCTAssertTrue(incoming.hasVideoOut, "the visible player needs a live video output")
            XCTAssertTrue((incoming.drawable as? UIView)?.window != nil)
            XCTAssertGreaterThanOrEqual(p.seconds, start - 0.001)
            XCTAssertLessThan(p.seconds, start + 0.5)
            if pass < 4, let interval { intervals.append(interval) }
            previousCut = now
            if pass >= 4 {
                guard incoming.videoSize.width > 0 else { XCTFail("No video at the cut"); return }
                incoming.saveVideoSnapshot(at: after.path, withWidth: 48, andHeight: 32)
                XCTAssertTrue(requested)
                if requested { try await checkPicture(before, first: false) }
                let green = try await checkPicture(after, first: true)
                #if DEBUG
                p.traceVLCLoop("fixture-incoming-picture", player: incoming, tracks: true, detail: "pass=\(pass) green=\(green)")
                #endif
                if start == 0 {
                    // A valid first picture can still be stuck. The ramp must
                    // have advanced several frames on the same visible player.
                    try await Task.sleep(for: .milliseconds(350))
                    let later = root.appendingPathComponent("motion-\(pass).png")
                    guard p.vlc === incoming, incoming.hasVideoOut else { XCTFail("lost output after repeat"); return }
                    incoming.saveVideoSnapshot(at: later.path, withWidth: 48, andHeight: 32)
                    let moved = try await checkPicture(later, first: nil)
                    XCTAssertGreaterThan(moved, green + 10, "the first frame froze after the repeat")
                    #if DEBUG
                    p.traceVLCLoop("fixture-motion-picture", player: incoming, detail: "pass=\(pass) green=\(moved)")
                    #endif
                }
            }
        }
        // A 12 fps fixture, sampled every 8 ms near the cut. Keep XCTest
        // failure reporting out of the following pass's measurement too.
        XCTAssertEqual(intervals.count, 2)
        if start == 0 {
            print("VLC_REPEAT players=\(decoders.count)")
            XCTAssertGreaterThanOrEqual(decoders.count, 2, "unsupported containers use prepared decoder handoffs")
        }
        for interval in intervals {
            XCTAssertEqual(interval, end - start, accuracy: 1.0 / 12 + 0.008, "a complete pass without a stop or skip")
        }
        try await Task.sleep(for: .milliseconds(200))
    }

    /// VLC dragging: the picture holds still where the finger rests (it never plays on by itself)
    /// and letting go there leaves it paused at that place.
    func testVLCScrubHoldsStillAndStaysPaused() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll(); model.muteAllMedia = false; try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = true
        let url = try model.publicStore.fileURL("Projects/scrub.mp4"); try await WorkspaceDebugFixture.makeVideo(url, frames: 240)
        let entry = ExplorerEntry(id: "Projects/scrub.mp4", name: "scrub.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/scrub.mp4")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: StageHost(stage: stage) { Color.clear } preview: { EmptyView() }.environmentObject(model)); window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        model.present(try await model.open(entry))
        let playback = try XCTUnwrap(stage.mainItem?.playback)
        try await waitUntil("ready") { playback.duration > 0 }
        playback.switchDecoder()
        try await waitUntil("VLC draws") { (playback.vlc?.videoSize.width ?? 0) > 0 && playback.duration > 0 }
        playback.pause()
        playback.beginScrub()
        for target in [1.0, 2.0, 2.5, 3.0] { playback.scrub(to: target, rate: 1); try await Task.sleep(for: .milliseconds(40)) }
        try await Task.sleep(for: .milliseconds(900))
        let vlc = try XCTUnwrap(playback.vlc)
        XCTAssertFalse(vlc.isPlaying, "held still, VLC is paused")
        let held = (vlc.time.value?.doubleValue ?? -1000) / 1000
        XCTAssertEqual(held, 3.0, accuracy: 0.4, "it shows where the finger is")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual((vlc.time.value?.doubleValue ?? -1000) / 1000, held, accuracy: 0.001, "and does not creep on")
        playback.endScrub()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(playback.playing); XCTAssertFalse(vlc.isPlaying, "let go, it stays paused")
        XCTAssertEqual(playback.seconds, 3.0, accuracy: 0.05)
    }

    private func ready(_ stage: MediaStage) async throws {
        try await waitUntil("players initialize") { stage.items.values.allSatisfy { ($0.playback?.duration ?? 1) > 0 } }
        for item in stage.items.values { XCTAssertNil(item.playback?.error) }
    }
    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); return }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
    /// Opens `entry` as a picture and checks that the stage took it.
    private func openPicture(_ model: AppModel, _ entry: ExplorerEntry, file: StaticString = #filePath, line: UInt = #line) async throws {
        let opened = try await model.open(entry)
        XCTAssertTrue(model.stage.open(opened, asPicture: true), "picture opened", file: file, line: line)
    }
}
