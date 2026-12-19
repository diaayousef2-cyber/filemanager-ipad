import XCTest
import AVFoundation
import SwiftUI
import UIKit
@testable import FileManager
import FileManagerCore

@MainActor final class MediaStageTests: XCTestCase {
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
        try await waitUntil("frame 10") { playback.currentFrame == 10 && abs((playback.player?.currentTime().seconds ?? 0) * 12 - 10.25) < 0.3 }
        playback.stepFrames(1)
        try await waitUntil("frame 11") { FrameMath.frame(at: playback.player?.currentTime().seconds ?? 0, fps: 12) == 11 }
        playback.stepFrames(-10)
        try await waitUntil("frame 1") { FrameMath.frame(at: playback.player?.currentTime().seconds ?? 0, fps: 12) == 1 }
        FrameExport.save([3, 5], playback: playback, entry: entry, model: model) { XCTFail($0) }
        try await waitUntil("frames saved") { ((try? FileManager.default.contentsOfDirectory(atPath: model.publicStore.fileURL("Projects/Frames Frames").path)) ?? []).count == 2 }
        let names = try FileManager.default.contentsOfDirectory(atPath: model.publicStore.fileURL("Projects/Frames Frames").path).sorted()
        XCTAssertEqual(names, ["Frames frame 0003.png", "Frames frame 0005.png"])
        let image = UIImage(contentsOfFile: try model.publicStore.fileURL("Projects/Frames Frames/" + names[0]).path)
        XCTAssertEqual(image?.size, CGSize(width: 96, height: 64))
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
