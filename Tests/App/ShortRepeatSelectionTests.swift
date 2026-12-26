import AVFoundation
import FileManagerCore
import XCTest
@testable import FileManager

@MainActor final class ShortRepeatSelectionTests: XCTestCase {
    func testMutedHEVCSkipsUnneededAudioConversionAndAudibleKeepsIt() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "clip-loop-hevc-17", withExtension: "mp4", subdirectory: "WorkspaceMedia"))
        let entry = ExplorerEntry(id: "hevc", name: "hevc.mp4", kind: .video, size: 0, modified: .distantPast)
        let file = OpenFile(entry: entry, url: url), asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let muted = await PlaybackController.buildRepeatMovie(file, asset: asset, length: duration, silent: true)
        let audible = await PlaybackController.buildRepeatMovie(file, asset: asset, length: duration, silent: false)
        let quiet = try XCTUnwrap(muted), sound = try XCTUnwrap(audible)
        XCTAssertTrue(quiet.omitsAudio)
        XCTAssertFalse(sound.omitsAudio)
        XCTAssertEqual(quiet.duration, 1.7, accuracy: 0.001)
        XCTAssertEqual(sound.duration, 1.7, accuracy: 0.001)
        XCTAssertLessThan(quiet.payload.count, sound.payload.count)
    }

    func testVideoOnlyFixtureStillUsesExactTrackWithoutReplacement() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "clip-loop-2s", withExtension: "mp4", subdirectory: "WorkspaceMedia"))
        let entry = ExplorerEntry(id: "clip", name: "clip.mp4", kind: .video, size: 0, modified: .distantPast)
        let file = OpenFile(entry: entry, url: url), asset = AVURLAsset(url: url)
        let movie = await PlaybackController.buildRepeatMovie(file, asset: asset, length: 2, silent: true)
        let exact = try XCTUnwrap(movie)
        XCTAssertFalse(exact.omitsAudio, "There is no sound track to omit, so unmuting must not force a replacement.")
        XCTAssertEqual(exact.duration, 2, accuracy: 0.001)
    }
}
