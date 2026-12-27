import AVFoundation
import CryptoKit
import XCTest
import FileManagerCore
@testable import FileManager

/// Independent publishers offering authorized, generated calibration clips (no music) or silent video.
/// Exercises shipping native routes; no production site-specific code or advanced extraction.
@MainActor final class NativeDownloadExpandedLiveTests: XCTestCase {
    func testTrueFileSizePastedSilentMatchesPublishedSHA256() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        // https://truefilesize.com/video/mp4/ — CC0, generated silent test clip.
        // Its catalog labels the pinned asset 15s/720p, but the exact published SHA-256
        // and byte count match a 30-second 854x480 video-only file; verify the real movie.
        bench.browser.downloadLink("https://cdn.truefilesize.com/mp4/sample-silent.mp4", mediaOnly: true)
        try await check(bench, "TrueFileSize", limit: 4_500_000, expectedBytes: 4_334_089,
                        digest: "2692004ebaca2c24c7056a1ef049657702431c85044822dde88fe207b618b539",
                        seconds: 30, pixels: CGSize(width: 854, height: 480), audio: 0)
    }
    func testSampleFilesActualAttachmentAnchorMatchesPublishedSHA256() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        // CC0 timecode/beep at 24fps. Actual download anchor is distinct from inline player.
        let page = URL(string: "https://samplefiles.com/video/mp4/sample-1080p-5s-24fps/")!
        let exact = URL(string: "https://samplefiles-cdn.com/video/mp4/sample-1080p-5s-24fps.mp4?download")!
        let link = try await find(exact, on: page, bench: bench)
        bench.browser.downloadLinked(link.url, page: page, tab: bench.browser.selectedTab)
        try await check(bench, "SampleFiles attachment anchor", limit: 3_700_000, expectedBytes: 3_560_469,
                        digest: "00670b5c35a3b72704143310bbf5323b39c78b9878fe09b9062dafe0e424ee4d",
                        seconds: 5, pixels: CGSize(width: 1920, height: 1080), audio: 1)
    }
    func testLoremSpaceNativeFileSelectionFromActualRelativeAnchor() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        // The publisher explicitly lists this relative HTML anchor as having no audio.
        let page = URL(string: "https://lorem.space/sample-video/")!
        let exact = URL(string: "https://lorem.space/sample-video/sample-10s-720p-no-audio.mp4")!
        let link = try await find(exact, on: page, bench: bench)
        let list = try XCTUnwrap(PageVideoFiles.grouped([link.item]).first)
        bench.browser.downloadFiles(list)
        try await check(bench, "lorem.space relative anchor", limit: 1_200_000,
                        seconds: 10, pixels: CGSize(width: 1280, height: 720), audio: 0)
    }
    func testQAbleDetectedMediaSavesSyntheticSyncPattern() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        // Publisher allows test use; ready-made timestamp pattern + 1kHz sync beep, no music.
        let page = URL(string: "https://www.qable.io/utilities/sample-video-file")!
        let exact = URL(string: "https://www.qable.io/samples/video/qable-sample-360p-10s.mp4")!
        let link = try await find(exact, on: page, bench: bench)
        bench.browser.downloadMedia(link, ask: false)
        try await check(bench, "QAble native detected file", limit: 1_800_000,
                        seconds: 10, pixels: CGSize(width: 640, height: 360), audio: 1)
    }
    func testToolPeasyPublicCC0PastedFile() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        // https://toolpeasy.com/downloads/sample-video-files/ — CC0 generated pattern + 440Hz tone.
        bench.browser.downloadLink("https://toolpeasy.com/files/samples/sample-video-480p.mp4", mediaOnly: true)
        try await check(bench, "ToolPeasy sample file", limit: 1_400_000,
                        seconds: 10, pixels: CGSize(width: 854, height: 480), audio: 1)
    }
    func testExampleFileDetectedCreatorOriginalStereoCalibration() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        // Issuer's two generated channel-isolation tones, explicitly published to download.
        let page = URL(string: "https://example-file.com/en/stereo-left-right-test-video/")!
        let exact = URL(string: "https://cdn.example-file.com/video-assets/stereo-left-right-test.mp4")!
        let link = try await find(exact, on: page, bench: bench)
        bench.browser.downloadMedia(link, ask: false)
        try await check(bench, "Example-File creator original", limit: 500_000, seconds: 10, audio: 1)
    }

    private func find(_ exact: URL, on page: URL, bench: NativeDownloadBench) async throws -> MediaLink {
        let links = try await bench.discover(page, timeout: 30) { $0.contains { $0.url == exact } }
        return try XCTUnwrap(links.first { $0.url == exact }, "Publisher's actual video was not detected")
    }
    private func check(_ bench: NativeDownloadBench, _ label: String, limit: Int, expectedBytes: Int? = nil,
                       digest: String? = nil, seconds: Double, pixels: CGSize? = nil, audio audioCount: Int) async throws {
        let url = try await bench.outputURL(limit: limit, timeout: 55)
        let movie = AVURLAsset(url: url)
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(duration, seconds, accuracy: 0.4)
        let tracks = try await movie.loadTracks(withMediaType: .video)
        let sound = try await movie.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1); XCTAssertEqual(sound.count, audioCount)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        if let pixels { XCTAssertEqual(size, pixels) }
        let generator = AVAssetImageGenerator(asset: movie)
        generator.maximumSize = CGSize(width: 128, height: 128)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        let picture = try await generator.image(at: CMTime(seconds: seconds - 0.5, preferredTimescale: 600))
        XCTAssertGreaterThan(picture.image.width, 0)
        XCTAssertGreaterThanOrEqual(picture.actualTime.seconds, seconds - 1.55)
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256(), bytes = 0
        while let block = try file.read(upToCount: 256 * 1024), !block.isEmpty { hash.update(data: block); bytes += block.count }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedBytes { XCTAssertEqual(bytes, expectedBytes) }
        if let digest { XCTAssertEqual(actual, digest) }
        print("Native expanded | \(label) | \(bytes) bytes | \(duration)s | \(Int(size.width))x\(Int(size.height)) | audio \(sound.count) | end frame \(picture.actualTime.seconds)s | SHA256 \(actual)")
    }
}
