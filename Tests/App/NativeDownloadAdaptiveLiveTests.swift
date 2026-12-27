import AVFoundation
import CryptoKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Independent publishers, selected explicitly on the GitHub simulator. No external bytes become fixtures.
@MainActor final class NativeDownloadAdaptiveLiveTests: XCTestCase {
    func testLoremfileSyntheticTwoRenditionHLSProducesComplete360pMovie() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        bench.center.change { $0.askQuality = true }
        // Publisher: loremfile.dev / kumarprabhashanand/loremfile, CC0 media. Source generator uses ffmpeg
        // testsrc2 + 440 Hz diagnostic sine. Five ~2 s transport-stream segments, not commercial media.
        bench.browser.downloadLink("https://loremfile.dev/hls/multi-bitrate/master.m3u8", mediaOnly: true)
        let request = try XCTUnwrap(bench.browser.streamRequest)
        let inspected = try await bench.browser.inspectStream(request)
        XCTAssertNil(inspected.extracted)
        let options = inspected.options
        guard options.format == .hls, options.drm == nil, !options.isLive,
              options.video.contains(where: { $0.height == 720 }),
              let lower = options.video.first(where: { $0.height == 360 }) else {
            return XCTFail("Expected clear two-rendition VOD at the publisher, got \(options)")
        }
        XCTAssertTrue(bench.browser.startStream(request, selection: .init(video: lower.id), destination: nil))
        let file = try await bench.outputURL(limit: 3_500_000, timeout: 65)
        try await checkMovie(file, duration: 10, height: 360, audioCount: 1, label: "loremfile HLS")
    }

    func testDASHIFVideoOnlyWAVETimelinePublishesOriginalThirtySeconds() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        bench.center.change { $0.askQuality = true }
        // EBU Croatia (2019), annotated/encoded by CTA under CC BY 4.0; DASH-IF livesim-content's
        // WAVE cfhd test vector 1. The public MPD declares ONE VIDEO representation and NO audio.
        // This is the original VOD; do not switch to the similarly named audio+video 'combined.mpd'.
        bench.browser.downloadLink("https://livesim.dashif.org/vod/WAVE/vectors/cfhd_sets/12.5_25_50/t1/2022-10-17/stream.mpd", mediaOnly: true)
        let request = try XCTUnwrap(bench.browser.streamRequest)
        let inspected = try await bench.browser.inspectStream(request)
        let options = inspected.options
        guard inspected.extracted == nil, options.format == .dash, options.drm == nil, !options.isLive,
              let duration = options.duration, abs(duration - 30) < 0.1,
              let representations = inspected.presentation?.representations, representations.count == 1,
              representations.allSatisfy({ $0.kind == .video && $0.bandwidth <= 6_000_000 }),
              options.audio.isEmpty, let chosen = options.video.first(where: { $0.height == 1080 }) else {
            return XCTFail("Publisher no longer offers the expected small video-only VOD; nothing was downloaded")
        }
        XCTAssertTrue(bench.browser.startStream(request, selection: .init(video: chosen.id), destination: nil))
        let file = try await bench.outputURL(limit: 26_000_000, timeout: 80)
        try await checkMovie(file, duration: 30, height: 1080, audioCount: 0, label: "DASH-IF / CTA WAVE Timeline (EBU)")
    }

    private func checkMovie(_ url: URL, duration seconds: Double, height: Int, audioCount: Int, label: String) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, seconds, accuracy: 0.35)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1); XCTAssertEqual(audio.count, audioCount)
        let track = try XCTUnwrap(video.first)
        let dimensions = try await track.load(.naturalSize)
        XCTAssertEqual(Int(dimensions.height), height)
        // Read an actual frame near the end, rather than trust the MP4 header's claimed duration.
        let decoder = AVAssetImageGenerator(asset: asset)
        decoder.maximumSize = CGSize(width: 160, height: 160)
        decoder.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        decoder.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        let frame = try await decoder.image(at: CMTime(seconds: seconds - 0.5, preferredTimescale: 600))
        XCTAssertGreaterThan(frame.image.width, 0)
        XCTAssertGreaterThanOrEqual(frame.actualTime.seconds, seconds - 1.55)

        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256(), bytes = 0
        while let block = try file.read(upToCount: 256 * 1024), !block.isEmpty { hash.update(data: block); bytes += block.count }
        print("Native adaptive | \(label) | \(bytes) bytes, \(duration)s, \(Int(dimensions.width))x\(Int(dimensions.height)), audio \(audio.count), last frame \(frame.actualTime.seconds)s, SHA256 \(hash.finalize().map { String(format: "%02x", $0) }.joined())")
    }
}
