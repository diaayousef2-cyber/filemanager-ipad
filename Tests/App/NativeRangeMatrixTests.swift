import AVFoundation
import FileManagerCore
import XCTest
@testable import FileManager

/// Published fMP4 bytes are the project's synthetic AVC bars; no website needed.
@MainActor final class NativeRangeMatrixTests: XCTestCase {
    private func start(_ bench: NativeDownloadBench, _ name: String) async throws {
        bench.center.change { $0.askQuality = true }
        let address = "http://127.0.0.1:8765/native-range-matrix/\(name)/index.m3u8"
        bench.browser.downloadLink(address, mediaOnly: true)
        let request = try XCTUnwrap(bench.browser.streamRequest)
        let parsed = try await bench.browser.inspectStream(request)
        let media = try XCTUnwrap(parsed.media)
        XCTAssertEqual(media.segments.count, 2)
        XCTAssertNotNil(media.segments.first?.map)
        XCTAssertNil(parsed.extracted)
        let video = try XCTUnwrap(parsed.options.video.first)
        XCTAssertTrue(bench.browser.startStream(request, selection: .init(video:video.id), destination:nil))
    }
    func testHealthyExplicitAndImplicitRangesFromOneObjectReachTheLastFrame() async throws {
        let b=NativeDownloadBench(); defer { b.close() }
        try await start(b,"correct")
        let out=try await b.outputURL(limit:1_000_000,timeout:50)
        let record=try await NativeSiteRun.verify(out,expected:4,expectedAudio:0)
        print("NATIVE50_CONTROL | correct | \(record)")
    }
    private func mustNotPublish(_ mode:String) async throws {
        let b=NativeDownloadBench(); defer { b.close() }
        try await start(b,mode)
        try await b.center.settle(timeout:55)
        let item=try XCTUnwrap(b.center.items.first)
        guard case .failed = item.state else {
            return XCTFail("Invalid source treated as \(item.state)")
        }
        let out=b.root.appendingPathComponent("Public/Downloads").appendingPathComponent(item.name)
        XCTAssertFalse(FileManager.default.fileExists(atPath:out.path),"Invalid source must not publish a purported complete video")
        print("NATIVE50_CONTROL | \(mode) | rejected | \(item.state)")
    }
    func testShiftedRangeResponseDoesNotPublishDamagedVideo() async throws { try await mustNotPublish("wrong-range") }
    func testPublishedPlaylistWithMissingBackingObjectIsNotASuccess() async throws { try await mustNotPublish("missing") }
}
