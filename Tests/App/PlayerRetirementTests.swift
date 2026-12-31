import AVFoundation
import FileManagerCore
import MediaPlayer
import XCTest
@testable import FileManager

@MainActor final class PlayerRetirementTests: XCTestCase {
    func testLockRevokesAReverseMovieEvenDuringItsClosingAnimation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root), stage = model.stage, source = UUID()
        let entry = ExplorerEntry(id: source.uuidString, name: "clip.mp4", kind: .video, size: 1, modified: .distantPast, vaultID: source)
        let item = MediaItem(file: OpenFile(entry: entry), state: .fresh, vault: model.vault, queue: [entry], playlistID: nil)
        let p = try XCTUnwrap(item.playback), room = BackwardRoom(bytes: 128)
        var windows = try XCTUnwrap(BackwardWindows(from: 0, to: 1, fps: 30, room: 120))
        _ = windows.took([0, 32_000, 64_000])
        let copy = BackwardCopy(movie: MemoryMovie(Data([1, 2])), pictures: try XCTUnwrap(windows.pictures), share: try XCTUnwrap(room.take(128)))
        p.backward.copy = copy; p.backward.generations = [.init(value: copy)]
        stage.items[item.id] = item; stage.state.openPicture(item.id)
        stage.close(item.id, gracefully: true)
        XCTAssertFalse(item.stopped, "the last picture survives an ordinary closing animation")
        XCTAssertTrue(stage.openPrivateSourceIDs.contains(source))
        stage.closePrivate() // Do not wait for any animation callback.
        XCTAssertTrue(item.stopped); XCTAssertFalse(stage.openPrivateSourceIDs.contains(source))
        XCTAssertNil(copy.movie.bytes.count, "lock synchronously revokes every retained movie generation")
        XCTAssertNotNil(room.take(128))
    }

    func testReplacingAFileAtTheSamePathCannotPublishTheOldLockScreenPicture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root), session = MediaSession.shared
        let url = try XCTUnwrap(Bundle.main.url(forResource: "clip-loop-2s", withExtension: "mp4", subdirectory: "WorkspaceMedia"))
        let entry = ExplorerEntry(id: "same.mp4", name: "same.mp4", kind: .video, size: 1, modified: .distantPast, publicPath: "same.mp4")
        let first = PlaybackController(file: OpenFile(entry: entry, url: url), state: .fresh, vault: model.vault)
        let replacement = PlaybackController(file: OpenFile(entry: entry), state: .fresh, vault: model.vault)
        defer { replacement.stop(); first.stop() }
        first.asset = AVURLAsset(url: url); first.duration = 2
        session.register(first); first.play()
        let center = MPNowPlayingInfoCenter.default()
        let deadline = Date().addingTimeInterval(10)
        while center.nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(session.primary === first)
        XCTAssertNotNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        first.pause()
        replacement.duration = 2; session.register(replacement); replacement.play()
        XCTAssertTrue(session.primary === replacement)
        XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork], "replacement is missing its own picture, not entitled to the retired source's picture")
    }
}
