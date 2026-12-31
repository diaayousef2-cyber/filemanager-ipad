import AVFoundation
import XCTest
@testable import FileManager

@MainActor final class FrameCancellationTests: XCTestCase {
    func testCancelledStillAndFilmstripNeverPublishToAClosedEditor() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "clip-loop-2s", withExtension: "mp4", subdirectory: "WorkspaceMedia"))
        let entry = ExplorerEntry(id: "clip", name: "clip.mp4", kind: .video, size: 0, modified: .distantPast)
        let file = OpenFile(entry: entry, url: url), asset = AVURLAsset(url: url)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            let still = await VideoStill.image(of: file, asset: asset, at: 0.4)
            var delivered = 0
            await Filmstrip.make(file, asset: asset, duration: 2, count: 16, side: 160) { _, _ in delivered += 1 }
            return (still == nil, delivered)
        }
        let result = await cancelled.value
        XCTAssertTrue(result.0); XCTAssertEqual(result.1, 0)
    }
}
