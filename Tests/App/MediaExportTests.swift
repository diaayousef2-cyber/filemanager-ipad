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
    func testEncryptedNativePlaybackAndEditedExports() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("fixture.mp4")
        try await makeVideo(original)
        let vault = VaultStore(root: root.appendingPathComponent("vault"), keys: MemoryDeviceKeyStore())
        try await vault.setup(passcode: "2468"); try await vault.importFile(original, parent: nil)
        let item = try await vault.list(parent: nil)[0], reader = try await vault.reader(for: item.id)
        let loader = EncryptedAssetLoader(reader: reader, name: "fixture.mp4")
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
    private func makeVideo(_ url: URL) async throws {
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
                for y in 0..<48 { for x in 0..<64 { let offset = y * stride + x * 4; bytes[offset] = UInt8(40 + x * 2); bytes[offset + 1] = UInt8(40 + y * 3); bytes[offset + 2] = UInt8(100 + frame * 2); bytes[offset + 3] = 255 } }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)) else { throw writer.error ?? FMError.invalidData }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FMError.invalidData }
    }
}
