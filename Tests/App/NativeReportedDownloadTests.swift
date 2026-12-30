import AVFoundation
import XCTest
import FileManagerCore
@testable import FileManager

/// All media comes from our loopback fixture: actual AVC frames, not a padded file or shared external CDN.
@MainActor final class NativeReportedDownloadTests: XCTestCase {
    private let base = URL(string: "http://127.0.0.1:8765/native-long/")!

    private func check(_ url: URL, seconds: Double, big: Bool) async throws {
        let bytes = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        if big { XCTAssertGreaterThan(bytes, 30 * 1_000_000); XCTAssertLessThan(bytes, 50 * 1_000_000) }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, seconds, accuracy: 0.2)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        let when = CMTime(seconds: seconds - 0.5, preferredTimescale: 600)
        let (image, actual) = try await generator.image(at: when)
        XCTAssertEqual(actual.seconds, when.seconds, accuracy: 0.06)
        XCTAssertEqual(image.width, 160); XCTAssertEqual(image.height, 90)
        print("Native loopback | \(url.lastPathComponent) | \(bytes) bytes | \(duration) s | decoded \(image.width)×\(image.height) at \(actual.seconds) s")
    }

    private func long(_ name: String, stream: Bool) async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let url = base.appendingPathComponent(name)
        if stream {
            bench.center.change { $0.askQuality = true }
            bench.browser.downloadLink(url.absoluteString, mediaOnly: true)
            let request = try XCTUnwrap(bench.browser.streamRequest)
            let inspected = try await bench.browser.inspectStream(request)
            XCTAssertNil(inspected.extracted)
            let choice = try XCTUnwrap(inspected.options.video.first)
            XCTAssertTrue(bench.browser.startStream(request, selection: .init(video: choice.id), destination: nil))
        } else {
            bench.browser.downloadLink(url.absoluteString, mediaOnly: true)
        }
        let file = try await bench.outputURL(limit: 50_000_000, timeout: 90)
        try await check(file, seconds: 2100, big: true)
    }

    func testLongDirectAVCDownloadsAndDecodesTheLastSecond() async throws {
        try await long("known.mp4", stream: false)
    }
    func testLongHLSWithTwoOversizedByteRangesDecodesTheLastSecond() async throws {
        try await long("movie.m3u8", stream: true)
    }
    func testLongDASHWithUnknownRangeTotalDownloadsAndDecodesTheLastSecond() async throws {
        try await long("movie.mpd", stream: true)
    }
    func testWrongProbeRangeReportsTheStreamStageRatherThanABackupError() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let id = bench.center.enqueue(.init(url: base.appendingPathComponent("wrong-range.mpd"), kind: .stream, mediaIntent: true))
        try await bench.center.settle()
        let item = try XCTUnwrap(bench.center.item(id))
        XCTAssertEqual(item.state, .failed("The stream’s playlist or byte ranges could not be read."))
    }
    func testExpiredFirstManifestFindsThePublishersNewLinkBeforeAnyBytes() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let old = URL(string: "renewed.m3u8?token=old", relativeTo: base)!.absoluteURL
        // Tap a previously discovered link. The old URL now returns 404, but the original
        // ordinary HTML page explicitly offers the same named, fresh, freely served playlist.
        let id = bench.center.enqueue(.init(url: old, page: base.appendingPathComponent("publisher"), session: bench.browser.selectedSession,
                                            kind: .stream, mediaIntent: true))
        XCTAssertNotNil(id)
        let file = try await bench.outputURL(limit: 200_000, timeout: 55)
        try await check(file, seconds: 2, big: false)
    }
}
