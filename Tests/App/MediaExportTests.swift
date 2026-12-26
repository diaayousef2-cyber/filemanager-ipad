import XCTest
import AVFoundation
import CoreVideo
import ImageIO
import VLCKit
import UIKit
@testable import FileManager
import FileManagerCore

@MainActor final class MediaExportTests: XCTestCase {
    func testReplayKeepsSpeedAndPictureAdjustments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("repeat.mp4"); try await makeVideo(original)
        let entry = ExplorerEntry(id: "repeat", name: "repeat.mp4", kind: .video, size: 0, modified: .distantPast)
        var state = PreviewWorkspace(); state.rate = 1.5; state.edits.contrast = 1.3; state.repeatMode = .one
        let playback = PlaybackController(file: OpenFile(entry: entry, url: original), state: state, vault: VaultStore(root: root.appendingPathComponent("vault"), keys: MemoryDeviceKeyStore()))
        defer { playback.stop() }
        var repeats = 0
        playback.ended = { repeats += 1; playback.replay() }
        await playback.start()
        let deadline = Date().addingTimeInterval(10)
        while repeats < 1 {
            guard Date() < deadline, playback.error == nil else { XCTFail("Repeat did not resume: \(playback.error ?? "timeout")"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(playback.rate, 1.5); XCTAssertEqual(playback.edits.contrast, 1.3); XCTAssertEqual(playback.repeatMode, .one)
        XCTAssertNotNil(playback.player?.currentItem)
    }
    func testVLCEncryptedPullStreamPlaybackAndSeek() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("fixture.mp4"); try await makeVideo(original)
        let vault = VaultStore(root: root.appendingPathComponent("vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468"); try await vault.importFile(original, parent: nil)
        let item = try await vault.list(parent: nil)[0], reader = try await vault.reader(for: item.id)
        let stream = EncryptedInputStream(reader: reader), player = VLCMediaPlayer()
        let canvas = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene), controller = UIViewController(); controller.view = canvas
        window.rootViewController = controller; window.isHidden = false
        defer { player.stop(); player.drawable = nil; stream.close(); window.isHidden = true }
        player.drawable = canvas; player.media = VLCMedia(stream: stream); player.audio?.isMuted = true; player.play()
        let deadline = Date().addingTimeInterval(20)
        while (player.time.value?.doubleValue ?? 0) < 250 {
            guard Date() < deadline, player.state != .error else { XCTFail("VLC encrypted stream did not start: \(player.state)"); await vault.release(reader); return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(player.videoSize.width, 0)
        XCTAssertTrue(player.isSeekable); player.pause(); player.position = 0.5
        let seekDeadline = Date().addingTimeInterval(5)
        while (player.time.value?.doubleValue ?? 0) < 700, Date() < seekDeadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(player.time.value?.doubleValue ?? 0, 700)
        player.stop(); await vault.release(reader); await vault.lock()
    }
    func testPrivateAppleAssetsKeepOpaquePerOpenIdentityAcrossInterleavedFrameReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = VaultStore(root: root, keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468")
        func open(_ part: String) async throws -> OpenFile {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "clip-duplicate-" + part, withExtension: "mp4", subdirectory: "WorkspaceMedia"))
            let item = try await vault.importFile(url, name: "private-\(part).mp4", parent: nil)
            let reader = try await vault.reader(for: item.id)
            return OpenFile(entry: AppModel.entry(item), reader: reader)
        }
        let first = try await open("source"), second = try await open("excerpt")
        let a = try XCTUnwrap(VideoSource(first)), b = try XCTUnwrap(VideoSource(second))
        let same = try XCTUnwrap(VideoSource(first)), reopened = try XCTUnwrap(VideoSource(OpenFile(entry: first.entry, reader: first.reader)))
        XCTAssertEqual(a.asset.url, same.asset.url); XCTAssertNotEqual(a.asset.url, b.asset.url)
        XCTAssertNotEqual(a.asset.url, reopened.asset.url); XCTAssertEqual(a.asset.url.pathExtension, "mp4")
        XCTAssertFalse(a.asset.url.absoluteString.contains("private-source"))
        let readerA = try XCTUnwrap(first.reader), readerB = try XCTUnwrap(second.reader)
        let odd = try XCTUnwrap(EncryptedAssetLoader(reader: readerA, name: "personal.secret?token#x", sourceID: UUID()))
        XCTAssertFalse(odd.asset.url.absoluteString.contains("secret")); XCTAssertNil(odd.asset.url.query); XCTAssertNil(odd.asset.url.fragment)

        let longSeconds = try await a.asset.load(.duration).seconds, shortSeconds = try await b.asset.load(.duration).seconds
        XCTAssertEqual(longSeconds, 24, accuracy: 0.1); XCTAssertEqual(shortSeconds, 6, accuracy: 0.1)
        let left = AVAssetImageGenerator(asset: a.asset), right = AVAssetImageGenerator(asset: b.asset)
        for (generator, time, width, height) in [(left, 8.0, 80, 64), (right, 3.0, 60, 48), (left, 10.0, 80, 64), (right, 1.0, 60, 48)] {
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
            XCTAssertEqual(frame.image.width, width); XCTAssertEqual(frame.image.height, height)
            XCTAssertEqual(frame.actualTime.seconds, time, accuracy: 0.05)
        }
        withExtendedLifetime((a, b)) {}
        await vault.release(readerA); await vault.release(readerB); await vault.lock()
    }

    func testEncryptedNativePlaybackAndEditedExports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("fixture.mp4")
        try await makeVideo(original)
        let vault = VaultStore(root: root.appendingPathComponent("vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468"); try await vault.importFile(original, parent: nil)
        let item = try await vault.list(parent: nil)[0], reader = try await vault.reader(for: item.id)
        let loader = try XCTUnwrap(EncryptedAssetLoader(reader: reader, name: "fixture.mp4", sourceID: UUID()))
        let playable = try await loader.asset.load(.isPlayable); XCTAssertTrue(playable)
        var edits = VideoEdits(); edits.trimStart = 0.25; edits.trimEnd = 1.25; edits.cropWidth = 0.5; edits.quarterTurns = 1; edits.contrast = 1.2; edits.speed = 0.5
        var choice = ExportChoice(); choice.format = .gif
        choice.gif.maxSide = 320; choice.gif.frameRate = 5; choice.gif.compression = .best
        let gifURL = root.appendingPathComponent("edited.gif")
        try await MediaEncoder.export(try await VideoRendering.editedJob(asset: loader.asset, edits: edits, choice: choice), to: gifURL) { _ in }
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 10)
        let firstFrame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        XCTAssertEqual(firstFrame.width, 24); XCTAssertEqual(firstFrame.height, 64)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { bytes in
            let visible = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            visible.draw(firstFrame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertGreaterThan(pixel[0], 65); XCTAssertGreaterThan(pixel[1], 15); XCTAssertEqual(pixel[3], 255)
        let output = root.appendingPathComponent("edited.mp4")
        choice.format = .video; choice.video.codec = .h264; choice.video.maxSide = 1280; choice.video.quality = .small
        try await MediaEncoder.export(try await VideoRendering.editedJob(asset: loader.asset, edits: edits, choice: choice), to: output) { _ in }
        let asset = AVURLAsset(url: output), duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.15)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(Int(size.width), 24); XCTAssertEqual(Int(size.height), 64)
        await vault.release(reader); await vault.lock()
        XCTAssertThrowsError(try reader.read(offset: 0, count: 1))
    }
    /// The reader must see the chosen cadence, not a 12 fps source overriding a 5 fps choice.
    /// Also checks the real filter/reader/writer path rather than just a display estimate.
    func testExplicitFrameRateControlsEncodedTimestamps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("source.mp4")
        try await makeVideo(input)
        for (fps, expectedFrames) in [(5.0, 10), (7.3, 15)] {
            let output = root.appendingPathComponent("cadence-\(fps).mp4")
            var choice = ExportChoice(); choice.video.codec = .h264; choice.video.frameRate = fps
            let work = try await VideoRendering.editedJob(asset: AVURLAsset(url: input), edits: VideoEdits(), choice: choice)
            try await MediaEncoder.export(work, to: output) { _ in }
            let encoded = AVURLAsset(url: output)
            let tracks = try await encoded.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let range = try await track.load(.timeRange)
            XCTAssertEqual(range.start.seconds, 0, accuracy: 0.002)
            XCTAssertEqual(range.end.seconds, 2, accuracy: 0.002)
            let reader = try AVAssetReader(asset: encoded)
            // Count actual decoded pictures in presentation order. Compressed pass-through
            // also returns dependency/marker buffers; sorting their raw PTS is not playback.
            let decoded = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ])
            let provider = reader.outputProvider(for: decoded)
            try reader.start()
            var index = 0
            while let sample = try await provider.next() {
                if sample.contentType == .markerOnly { continue }
                XCTAssertEqual(sample.contentType, .pixelBuffer)
                let time = sample.outputPresentationTimeStamp
                XCTAssertTrue(time.isNumeric)
                XCTAssertEqual(time.seconds, Double(index) / fps, accuracy: 0.002, "\(fps) fps, frame \(index)")
                index += 1
            }
            XCTAssertEqual(reader.status, .completed)
            XCTAssertEqual(index, expectedFrames)
        }
        XCTAssertEqual(VideoRendering.frameDuration(30_000 / 1001.0).seconds, 1001.0 / 30_000, accuracy: 0.000001)
        XCTAssertEqual(VideoRendering.frameDuration(30.7).seconds, 1 / 30.7, accuracy: 0.000001)
        for fps in [30.7, Double(Float(30.7))] {
            XCTAssertEqual(CMTimeMultiply(VideoRendering.frameDuration(fps), multiplier: 110_520), CMTime(value: 3_600, timescale: 1))
        }
        let broadcast = Double(Float(30_000 / 1001.0))
        XCTAssertEqual(CMTimeMultiply(VideoRendering.frameDuration(broadcast), multiplier: 30_000), CMTime(value: 1_001, timescale: 1))
    }

    /// Two simultaneous, distinguishable programs. Without a mix, the result should contain only
    /// the default program; Clip Studio's explicit mix must retain both.
    func testAlternativeAudioProgramsAreNotMixedUnlessRequested() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = AVMutableComposition()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var stems: [AVAudioMixInputParameters] = []
        for hz in [300, 1200] {
            let url = root.appendingPathComponent("tone-\(hz).caf")
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
                buffer.frameLength = buffer.frameCapacity
                let samples = try XCTUnwrap(buffer.floatChannelData)[0]
                for i in 0..<Int(buffer.frameLength) { samples[i] = Float(0.25 * sin(2 * .pi * Double(hz * i) / 48_000)) }
                try file.write(from: buffer)
            }
            let original = AVURLAsset(url: url)
            let audio = try await original.loadTracks(withMediaType: .audio)
            let source = try XCTUnwrap(audio.first)
            let track = try XCTUnwrap(asset.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 2)), of: source, at: .zero)
            let stem = AVMutableAudioMixInputParameters(track: track)
            stem.setVolume(0.5, at: .zero); stems.append(stem)
        }
        for mixed in [false, true] {
            var job = MediaEncoder.Job(asset: asset, format: .audio)
            if mixed { let mix = AVMutableAudioMix(); mix.inputParameters = stems; job.audioMix = mix }
            let output = root.appendingPathComponent("mixed-\(mixed).m4a")
            try await MediaEncoder.export(job, to: output) { _ in }
            let decoded = try AVAudioFile(forReading: output)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat, frameCapacity: 32_000))
            try decoded.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData)[0], count = Int(buffer.frameLength)
            XCTAssertGreaterThan(count, 12_000)
            func magnitude(_ hz: Int) -> Double {
                var r = 0.0, i = 0.0
                for n in 0..<count {
                    let phase = 2 * Double.pi * Double(hz * n) / decoded.processingFormat.sampleRate
                    r += Double(channel[n]) * cos(phase); i += Double(channel[n]) * sin(phase)
                }
                return hypot(r, i) / Double(max(1, count))
            }
            let first = magnitude(300), alternate = magnitude(1200)
            XCTAssertGreaterThan(first, 0.012)
            if mixed { XCTAssertGreaterThan(alternate, first * 0.65) }
            else { XCTAssertLessThan(alternate, first * 0.06) }
        }
    }
    func testGIFMergesConstantVideoAndPreservesEntireHold() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("still.mp4"), url = root.appendingPathComponent("merged.gif")
        try await makeVideo(source, constant: true)
        var choice = ExportChoice(); choice.format = .gif; choice.gif.frameRate = 30; choice.gif.compression = .smallest
        let job = try await VideoRendering.editedJob(asset: AVURLAsset(url: source), edits: VideoEdits(), choice: choice)
        let duration = try await job.asset.load(.duration).seconds
        try await MediaEncoder.export(job, to: url) { _ in }
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(gif), 1)
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        let contents = try Data(contentsOf: url)
        let control = try XCTUnwrap(contents.range(of: Data([0x21, 0xf9, 4])))
        let at = control.upperBound + 1
        XCTAssertEqual(Int(contents[at]) | Int(contents[at + 1]) << 8, Int((duration * 100).rounded()))
    }

    private func makeVideo(_ url: URL, constant: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48, kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
        writer.add(input); guard writer.startWriting() else { throw writer.error ?? FMError.invalidData }; writer.startSession(atSourceTime: .zero)
        for frame in 0..<24 {
            // A newly booted simulator starts its first encoder slowly (as in WorkspaceDebugFixture).
            let deadline = Date().addingTimeInterval(frame == 0 ? 30 : 10)
            while !input.isReadyForMoreMediaData {
                guard Date() < deadline, writer.status == .writing else { throw writer.error ?? FMError.invalidData }
                try await Task.sleep(for: .milliseconds(2))
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { throw FMError.invalidData }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let address = CVPixelBufferGetBaseAddress(buffer) {
                let bytes = address.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<48 { for x in 0..<64 { let offset = y * stride + x * 4; bytes[offset] = UInt8(40 + x * 2); bytes[offset + 1] = UInt8(40 + y * 3); bytes[offset + 2] = UInt8(100 + (constant ? 0 : frame * 2)); bytes[offset + 3] = 255 } }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)) else { throw writer.error ?? FMError.invalidData }
        }
        // Pixel-buffer append specifies the start of each frame. Supply the end of
        // frame 24 explicitly instead of depending on encoder inference in this fixture.
        writer.endSession(atSourceTime: CMTime(value: 24, timescale: 12))
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FMError.invalidData }
    }
}
