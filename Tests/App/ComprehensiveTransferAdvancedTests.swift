import AVFoundation
import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// These tests explicitly select Advanced Detection only, against the in-tree synthetic publisher.
@MainActor final class ComprehensiveTransferAdvancedTests: XCTestCase {
    private let base = URL(string: "http://127.0.0.1:8765/")!

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Advanced-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func output(_ center: DownloadCenter, _ id: UUID) throws -> URL {
        let row = try XCTUnwrap(center.item(id))
        XCTAssertEqual(row.state, .completed, "\(row.name): \(row.state)")
        guard case .publicPath(let path)? = row.location else {
            XCTFail("No output path recorded for Advanced Detection"); throw CocoaError(.fileNoSuchFile)
        }
        return try center.publicStore.fileURL(path)
    }

    func testDiscoveredDirectVideoQueuedWhilePausedRefindsSameFileAfterRelaunch() async throws {
        let root = try temporary(), before = DownloadSettings.load()
        defer { before.save(); try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root), pageURL = base.appendingPathComponent("detect/video.html")
        let found = try await MediaExtractor.shared.page(pageURL, as: .init())
        let video = try XCTUnwrap(found.videos.first)
        let id = try XCTUnwrap(center.enqueue(.init(url: pageURL, title: video.title, kind: .stream, mediaIntent: true,
                                                   extracted: true, found: video, paused: true)))
        try await center.settle()
        XCTAssertEqual(center.item(id)?.state, .paused)
        XCTAssertNil(center.item(id)?.location)
        center.suspend()
        let restarted = DownloadCenter.testing(root)
        defer { restarted.suspend() }
        let deadline = Date().addingTimeInterval(10)
        while restarted.item(id) == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(restarted.item(id)?.state, .paused)
        restarted.resume(id)
        try await restarted.settle(timeout: 90)
        let saved = try output(restarted, id)
        let (reference, response) = try await URLSession.shared.data(from: base.appendingPathComponent("Streams/reference.mp4"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(reference.isEmpty)
        XCTAssertEqual(try Data(contentsOf: saved), reference)
        XCTAssertEqual(saved.lastPathComponent, "Reference clip.mp4")
        XCTAssertEqual(restarted.items.map(\.id), [id])
    }

    func testTwoExplicitQualitiesOfOnePageCreateIndependentFilesWithRequestedResolutionSoundAndPlayableTails() async throws {
        let root = try temporary(), before = DownloadSettings.load()
        let center = DownloadCenter.testing(root)
        defer { center.suspend(); before.save(); try? FileManager.default.removeItem(at: root) }
        center.change { $0.activeDownloads = 2; $0.retries = false }
        let url = base.appendingPathComponent("detect/stream.html")
        let page = try await MediaExtractor.shared.page(url, as: .init())
        let clip = try XCTUnwrap(page.videos.first)
        let choices = [54, 90].map { clip.defaultSelection(maximumHeight: $0, languages: ["en"]) }
        XCTAssertNotNil(choices[0].video); XCTAssertNotNil(choices[1].video)
        XCTAssertNotEqual(choices[0].video, choices[1].video)
        let ids = try choices.map { choice in
            try XCTUnwrap(center.enqueue(.init(url: url, title: clip.title, kind: .stream, mediaIntent: true,
                                               selection: choice, extracted: true, found: clip)))
        }
        XCTAssertNotEqual(ids[0], ids[1], "Queue identity includes the selected quality")
        try await center.settle(timeout: 110)
        var published = Set<URL>()
        for (i, id) in ids.enumerated() {
            let saved = try output(center, id)
            XCTAssertTrue(published.insert(saved).inserted)
            let asset = AVURLAsset(url: saved)
            let duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, 4, accuracy: 0.25)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertEqual(tracks.count, 1)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
            gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
            let (frame, when) = try await gen.image(at: CMTime(value: 105, timescale: 30))
            XCTAssertEqual(when.seconds, 3.5, accuracy: 0.06)
            XCTAssertEqual(frame.width, [96,160][i]); XCTAssertEqual(frame.height, [54,90][i])
        }
    }
}
