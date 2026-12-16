import XCTest
import AVFoundation
import SwiftUI
import UIKit
@testable import FileManager
import FileManagerCore

@MainActor final class MediaWorkspaceTests: XCTestCase {
    func testTimelineRejectsNonfiniteAndSafelyDisplaysExtremeTimes() {
        let slider = PrecisionSlider()
        slider.setPosition(seconds: .greatestFiniteMagnitude, duration: 4)
        XCTAssertEqual(slider.value, 1); XCTAssertTrue(slider.isEnabled); XCTAssertTrue(slider.accessibilityValue?.hasSuffix("seconds") == true)
        slider.setPosition(seconds: -.infinity, duration: .nan)
        XCTAssertEqual(slider.value, 0); XCTAssertFalse(slider.isEnabled); XCTAssertEqual(slider.duration, 0)
        slider.setPosition(seconds: .nan, duration: .infinity)
        XCTAssertEqual(slider.value, 0); XCTAssertFalse(slider.isEnabled)
    }
    func testThreeNativeVideosHaveIndependentSeekMuteAndLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let url = try model.publicStore.fileURL("Projects/fixture.mp4"); try await WorkspaceDebugFixture.makeVideo(url)
        let entry = ExplorerEntry(id: "Projects/fixture.mp4", name: "fixture.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/fixture.mp4")
        model.presentPreview(try await model.open(entry))
        let session = try XCTUnwrap(model.mediaWorkspace); await session.start()
        await session.add(entry); await session.add(entry); await session.add(entry)
        XCTAssertEqual(session.panes.count, 3); XCTAssertFalse(session.canAdd)
        try await ready(session)
        let players = try session.panes.map { try XCTUnwrap($0.playback) }
        XCTAssertTrue(players[0].player !== players[1].player); XCTAssertTrue(players[1].player !== players[2].player)
        XCTAssertFalse(players[0].edits.muted); XCTAssertTrue(players[1].player?.isMuted == true); XCTAssertTrue(players[2].player?.isMuted == true)
        session.pauseAll(); try await Task.sleep(for: .milliseconds(200))
        players[0].seek(0.4); players[1].seek(1.4); players[2].seek(2.4)
        let deadline = Date().addingTimeInterval(5)
        while zip(players, [0.4, 1.4, 2.4]).contains(where: { abs(($0.0.player?.currentTime().seconds ?? -1) - $0.1) > 0.15 }) {
            guard Date() < deadline else { XCTFail("Independent seeks did not complete"); return }; try await Task.sleep(for: .milliseconds(30))
        }
        session.listen(to: session.panes[1]); XCTAssertTrue(players[0].edits.muted); XCTAssertFalse(players[1].edits.muted); XCTAssertTrue(players[2].edits.muted)
        session.playAll(); try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(players.allSatisfy(\.playing))
        session.setCovered(true); XCTAssertTrue(players.allSatisfy { !$0.playing }); XCTAssertTrue(session.covered)
        session.setCovered(false); XCTAssertTrue(players.allSatisfy(\.playing))
        let identities = players.compactMap(\.player).map(ObjectIdentifier.init)
        session.arrangement = .overlay; session.makeBackground(session.panes[2]); session.arrangement = .rows; session.browserVisible = true
        XCTAssertEqual(Set(session.panes.compactMap { $0.playback?.player }.map(ObjectIdentifier.init)), Set(identities))
        session.pauseAll(); let removed = session.panes[1]; session.remove(removed)
        XCTAssertNil(removed.playback?.player); XCTAssertEqual(session.panes.count, 2)
        model.closePreview(); XCTAssertTrue(session.closed); XCTAssertTrue(session.panes.isEmpty); XCTAssertTrue(players.allSatisfy { $0.player == nil })
    }
    func testEncryptedThreePaneWorkspaceSurvivesLockAndRevokesOldReaders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).pngData { context in UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 20, height: 30)) }
        try await model.vault.importData(image, name: "Private.png", parent: nil)
        let item = try await model.vault.list(parent: nil)[0], entry = AppModel.entry(item)
        model.presentPreview(try await model.open(entry)); let old = try XCTUnwrap(model.mediaWorkspace); await old.start()
        await old.add(entry); await old.add(entry)
        old.arrangement = .overlay; old.browserVisible = true; old.browserShare = 0.6
        old.panes[1].viewport.zoom = 3; old.panes[1].viewport.x = 0.5; old.panes[1].overlay.opacity = 0.45; old.selectedID = old.panes[1].id
        old.makeBackground(old.panes[2]); let expected = try XCTUnwrap(old.snapshot())
        let readers = old.panes.compactMap(\.file.reader)
        XCTAssertEqual(readers.count, 3); model.lock()
        XCTAssertTrue(old.closed); XCTAssertNil(model.mediaWorkspace); XCTAssertNil(model.opened)
        for reader in readers { XCTAssertThrowsError(try reader.read(offset: 0, count: 1)) }
        try await model.openTestVault()
        let resumed = try XCTUnwrap(model.mediaWorkspace); await resumed.start(); let actual = try XCTUnwrap(resumed.snapshot())
        XCTAssertEqual(resumed.panes.count, 3); XCTAssertEqual(actual.selected, expected.selected)
        XCTAssertEqual(actual.panes.map(\.id), expected.panes.map(\.id)); XCTAssertEqual(actual.arrangement, .overlay); XCTAssertTrue(actual.browserVisible); XCTAssertEqual(actual.browserShare, 0.6)
        let zoomed = try XCTUnwrap(actual.panes.first { $0.viewport.zoom == 3 }); XCTAssertEqual(zoomed.viewport.x, 0.5); XCTAssertEqual(zoomed.overlay.opacity, 0.45)
        XCTAssertFalse(resumed.panes.compactMap(\.file.reader).contains { current in readers.contains { $0 === current } })
        model.closePreview(); await model.vault.lock()
    }
    func testEncryptedVLCAndNativePlayersRunTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("fixture.mp4"); try await WorkspaceDebugFixture.makeVideo(original)
        try await model.vault.importFile(original, parent: nil)
        let item = try await model.vault.list(parent: nil)[0], entry = AppModel.entry(item)
        model.presentPreview(try await model.open(entry)); let session = try XCTUnwrap(model.mediaWorkspace)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MediaWorkspaceView(workspace: session).environmentObject(model)); window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        await session.start(); await session.add(entry); await session.add(entry); try await ready(session)
        let players = try session.panes.map { try XCTUnwrap($0.playback) }
        for player in players { player.repeatMode = .one }
        players[0].switchDecoder(); players[1].switchDecoder()
        let deadline = Date().addingTimeInterval(20)
        while (players[0].vlc?.videoSize.width ?? 0) <= 0 || (players[1].vlc?.videoSize.width ?? 0) <= 0 || (players[2].player?.currentTime().seconds ?? 0) <= 0.1 {
            guard Date() < deadline else { XCTFail("Concurrent VLC/native rendering did not initialize"); return }
            for player in players { XCTAssertNil(player.error) }; try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(players[0].usingVLC); XCTAssertTrue(players[1].usingVLC); XCTAssertFalse(players[2].usingVLC)
        session.pauseAll(); players[0].seek(0.5); players[1].seek(1.5); players[2].seek(2.5)
        let seekDeadline = Date().addingTimeInterval(5)
        while abs((players[0].vlc?.time.value?.doubleValue ?? -1000) / 1000 - 0.5) > 0.3 || abs((players[1].vlc?.time.value?.doubleValue ?? -1000) / 1000 - 1.5) > 0.3 {
            guard Date() < seekDeadline else { XCTFail("Concurrent VLC seeks did not settle independently"); return }; try await Task.sleep(for: .milliseconds(50))
        }
        model.closePreview(); for player in players { XCTAssertNil(player.player) }
        await model.vault.lock()
    }
    func testMixedImageVideoAndCancelledAddCannotReopenClosedSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.closePreview(); try? FileManager.default.removeItem(at: root) }
        let url = try model.publicStore.fileURL("Pictures/Photo.png")
        let data = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { _ in UIColor.red.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 16, height: 16)) }; try data.write(to: url)
        let entry = ExplorerEntry(id: "Pictures/Photo.png", name: "Photo.png", kind: .image, size: 0, modified: .distantPast, publicPath: "Pictures/Photo.png")
        model.presentPreview(try await model.open(entry)); let session = try XCTUnwrap(model.mediaWorkspace); await session.start()
        let videoPath = "Projects/Mixed.mp4"; try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(videoPath))
        let video = ExplorerEntry(id: videoPath, name: "Mixed.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: videoPath)
        await session.add(video); XCTAssertEqual(session.panes.count, 2); XCTAssertNil(session.panes[0].playback); XCTAssertNotNil(session.panes[1].playback)
        let pending = Task { await session.add(entry) }; model.closePreview(); await pending.value
        XCTAssertTrue(session.closed); XCTAssertTrue(session.panes.isEmpty)
    }
    private func ready(_ session: MediaWorkspaceController) async throws {
        let deadline = Date().addingTimeInterval(12)
        while session.panes.contains(where: { ($0.playback?.duration ?? 0) <= 0 }) {
            guard Date() < deadline else { XCTFail("Players did not initialize"); return }
            for pane in session.panes { XCTAssertNil(pane.playback?.error) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
