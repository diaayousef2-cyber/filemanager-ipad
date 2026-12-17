import XCTest
import AVFoundation
import WebKit
@testable import FileManager
import FileManagerCore

/// Advanced Detection inside the app: Python starts, its native modules load from their frameworks,
/// requests go through the system, and what it finds is saved by the download engine.
@MainActor final class DetectionTests: XCTestCase {
    private let server = "http://127.0.0.1:8765"
    override func tearDown() { DownloadSettings().save(); super.tearDown() }

    func testBothExtractorsLoad() async throws {
        let versions = try await MediaExtractor.shared.versions()
        XCTAssertFalse(versions.ytdlp.isEmpty)
        XCTAssertFalse(versions.gallery.isEmpty)
    }

    /// YouTube's challenge solver (two bundled scripts) loads in WebKit and answers.
    func testChallengeScriptsRunInWebKit() async throws {
        let folder = Bundle.main.bundleURL.appendingPathComponent("python/packages/yt_dlp_ejs/yt/solver")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".js") }
        let library = try String(contentsOf: folder.appendingPathComponent(XCTUnwrap(names.first { $0.contains("lib") })), encoding: .utf8)
        let core = try String(contentsOf: folder.appendingPathComponent(XCTUnwrap(names.first { $0.contains("core") })), encoding: .utf8)
        let code = library + "\nfunction require(name) { return (lib?.lib ?? lib)[name]; }\n" + core + "\nconsole.log(typeof jsc.default, 'ready');"
        let job = ExtractorHost.shared.begin { _ in }
        defer { ExtractorHost.shared.end(job) }
        let answer = try await BackgroundWork.run { try ExtractorHost.shared.evaluate(job, code) }
        XCTAssertEqual(answer, "function ready")
    }

    /// A page with one plain video: found, then saved under the page's name, byte for byte.
    func testPageVideoIsSavedAsItIs() async throws {
        let (center, root) = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "\(server)/detect/video.html")!
        let page = try await MediaExtractor.shared.page(url, as: .init())
        let video = try XCTUnwrap(page.videos.first)
        XCTAssertEqual(video.title, "Reference clip")
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: url, title: video.title, kind: .stream, mediaIntent: true, extracted: true, found: video)))
        try await center.settle(timeout: 60)
        XCTAssertEqual(center.item(id)?.state, .completed)
        XCTAssertEqual(center.item(id)?.location, .publicPath("Downloads/Reference clip.mp4"))
        let expected = try await URLSession.shared.data(from: URL(string: "\(server)/Streams/reference.mp4")!).0
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Library/Downloads/Reference clip.mp4")), expected)
    }

    /// A playlist entry: only its page is known, so the page is read when the download starts.
    /// Picture and sound are separate and end up in one playable file.
    func testSeparatePictureAndSoundAreJoined() async throws {
        let (center, root) = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "\(server)/detect/stream.html")!
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: url, title: "Separate sound", kind: .stream, mediaIntent: true, extracted: true)))
        try await center.settle(timeout: 90)
        XCTAssertEqual(center.item(id)?.state, .completed)
        guard case .publicPath(let path)? = center.item(id)?.location else { return XCTFail("not saved: \(String(describing: center.item(id)?.state))") }
        XCTAssertTrue(path.hasPrefix("Downloads/Separate sound"), path)
        let asset = AVURLAsset(url: root.appendingPathComponent("Library").appendingPathComponent(path))
        let video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
    }

    func testFailuresAndCancelling() async throws {
        do {
            _ = try await MediaExtractor.shared.page(URL(string: "\(server)/webpage.html")!, as: .init())
            XCTFail("a page without media has nothing to find")
        } catch let failure as MediaExtractor.Failure { XCTAssertTrue(failure.unsupported, failure.errorDescription ?? "") }
        let task = Task { try await MediaExtractor.shared.page(URL(string: "\(server)/detect/stream.html")!, as: .init()) }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do { _ = try await task.value; XCTFail("cancelled") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let gallery = try await MediaExtractor.shared.gallery(URL(string: "\(server)/webpage.html")!, as: .init())
        XCTAssertNil(gallery.site)
    }

    private func scratch() -> (DownloadCenter, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (DownloadCenter.testing(root), root)
    }
}
