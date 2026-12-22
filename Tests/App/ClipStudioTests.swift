import XCTest
import AVFoundation
@testable import FileManager
import FileManagerCore

@MainActor final class ClipStudioTests: XCTestCase {
    func testOneTimelineSuppliesPreviewAndFullGeometryAtActualRetimedCadence() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("clip.mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: 24) // 96 × 64, 12 fps
        var style = ClipStyle(); style.shape = .square; style.transition = 0.25
        let clip = ClipSpec(asset: AVURLAsset(url: url), start: 0, end: 1.5, speed: 2, muted: true)
        let result = try await VideoRendering.sequence([clip, clip], soundtrack: nil, style: style, maxSide: 48)
        XCTAssertEqual(result.video.renderSize, CGSize(width: 48, height: 48))
        XCTAssertEqual(result.fullSize, CGSize(width: 96, height: 96))
        XCTAssertEqual(result.video.frameDuration.seconds, 1 / 24.0, accuracy: 0.000_001)
        XCTAssertEqual(result.duration.seconds, 1.25, accuracy: 0.000_001)
        let duration = try await result.composition.load(.duration)
        XCTAssertEqual(duration.seconds, result.duration.seconds, accuracy: 0.000_001)
        XCTAssertNil(result.mix)
        for shape in ClipShape.allCases {
            let full = VideoRendering.sequenceSize(first: CGSize(width: 3840, height: 2160), shape: shape, maxSide: 3840)
            let preview = VideoRendering.sequenceSize(first: CGSize(width: 3840, height: 2160), shape: shape, maxSide: 1280)
            XCTAssertLessThanOrEqual(max(preview.width, preview.height), 1280)
            XCTAssertEqual(preview.width / preview.height, full.width / full.height, accuracy: 0.01)
        }
    }

    /// Audio starts after the picture and ends before it. Every selected media tick stays
    /// at the same source-relative output position; missing material is silence on either side.
    func testShortAudioTrackStaysInPlaceInsideLongerTrim() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.caf")
        let hz = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: hz, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
            buffer.frameLength = buffer.frameCapacity
            let pcm = try XCTUnwrap(buffer.floatChannelData)[0]
            for i in 0..<Int(buffer.frameLength) { pcm[i] = Float(0.3 * cos(2 * .pi * 750 * Double(i) / hz)) }
            try file.write(from: buffer)
        }
        let imported = AVURLAsset(url: url)
        let originalTracks = try await imported.loadTracks(withMediaType: .audio)
        let original = try XCTUnwrap(originalTracks.first)
        let asset = AVMutableComposition()
        let delayed = try XCTUnwrap(asset.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try delayed.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 2)), of: original, at: CMTime(value: 3, timescale: 4))
        // Extend the MOVIE without adding sound to its source track.
        let picture = root.appendingPathComponent("picture.mp4")
        try await WorkspaceDebugFixture.makeVideo(picture, frames: 24)
        let pictureSource = AVURLAsset(url: picture)
        let pictureTracks = try await pictureSource.loadTracks(withMediaType: .video)
        let video = try XCTUnwrap(pictureTracks.first)
        let target = try XCTUnwrap(asset.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        try target.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 7, timescale: 4)), of: video, at: .zero)
        var edit = VideoEdits(); edit.trimStart = 0.25; edit.trimEnd = 1.75
        let trimmed = try await VideoRendering.trimmed(asset: asset, edits: edit)
        let duration = try await trimmed.load(.duration)
        XCTAssertEqual(duration.seconds, 1.5, accuracy: 1 / hz)
        let outputs = try await trimmed.loadTracks(withMediaType: .audio)
        let out = try XCTUnwrap(outputs.first)
        // A reader can omit silent edges or synthesize zero samples. Use actual output PTS to
        // verify the non-silent interval in either case, rather than asserting container shape.
        let reader = try AVAssetReader(asset: trimmed)
        let output = AVAssetReaderTrackOutput(track: out, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: hz, AVNumberOfChannelsKey: 1,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsNonInterleaved: false
        ])
        XCTAssertTrue(reader.canAdd(output)); reader.add(output); try reader.start()
        var first: Double?, last: Double?
        while let sample = output.copyNextSampleBuffer() {
            let raw = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            let size = CMBlockBufferGetDataLength(raw)
            guard size > 1 else { continue }
            var samples = [Int16](repeating: 0, count: size / 2)
            let rc = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(raw, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            XCTAssertEqual(rc, kCMBlockBufferNoErr)
            for (i, v) in samples.enumerated() where abs(Int(v)) > 32 {
                let at = CMSampleBufferGetPresentationTimeStamp(sample).seconds + Double(i) / hz
                first = first ?? at; last = at
            }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(try XCTUnwrap(first), 0.5, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(last), 1, accuracy: 0.002)
    }

    func testRemovingLastClipCancelsBuildAndClearsStalePreview() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("clip.mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: 24)
        let model = AppModel.testing(root.appendingPathComponent("model"))
        let p = ClipProject(model: model, privateLibrary: false)
        defer { p.stop() }
        let entry = ExplorerEntry(id: "clip.mp4", name: "clip.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "clip.mp4")
        let clip = ClipProject.Clip(entry: entry, asset: AVURLAsset(url: url), duration: 2, start: 0, end: 1.5)
        p.clips = [clip]; p.schedule()
        let deadline = Date().addingTimeInterval(10)
        while p.building && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(p.problem); XCTAssertEqual(p.total, 1.5, accuracy: 0.000_001)
        XCTAssertNotNil(p.player?.currentItem)
        p.clock.seconds = 0.5; p.toggle(); p.schedule()
        XCTAssertTrue(p.building)
        p.clips = []; p.schedule()
        XCTAssertFalse(p.building); XCTAssertFalse(p.playing); XCTAssertNil(p.player?.currentItem)
        XCTAssertEqual(p.total, 0); XCTAssertEqual(p.renderSize, .zero); XCTAssertEqual(p.clock.seconds, 0)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(p.player); XCTAssertFalse(p.building); XCTAssertNil(p.problem)
    }

    func testClipReadersFollowReferencesPreviewAndExportRatherThanTheLifetimeOfTheEditor() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("clip.mp4")
        try await WorkspaceDebugFixture.makeVideo(file, frames: 12)
        let bytes = try Data(contentsOf: file), model = AppModel.testing(root.appendingPathComponent("model"))
        let session = try await model.vault.setupSession(passcode: "2468")
        model.inVault = true; model.privateAlbumSession = session
        let a = try await model.vault.importData(bytes, name: "A.mp4", parent: nil, session: session)
        let b = try await model.vault.importData(bytes, name: "B.mp4", parent: nil, session: session)
        let project = ClipProject(model: model, privateLibrary: true)
        defer { project.stop() }
        await project.add(AppModel.entry(a))
        let reader = try XCTUnwrap(project.clips.first?.lease?.loader.reader)
        let first = try XCTUnwrap(project.clips.first?.id)
        project.duplicate(first)
        XCTAssertEqual(project.clips.count, 2); XCTAssertTrue(project.clips.first?.lease === project.clips.last?.lease)
        project.clips.removeFirst(); project.schedule()
        XCTAssertEqual(try reader.read(offset: 0, count: 4), bytes.prefix(4))
        var job: MediaEncoder.Job? = try await project.job(ExportChoice())
        XCTAssertEqual(job?.sourceLeases.count, 1)
        project.clips.removeAll(); project.schedule()
        XCTAssertNil(project.player?.currentItem)
        // Removing the original and its duplicate from the edit cannot revoke an in-flight job.
        await project.add(AppModel.entry(b))
        let other = try XCTUnwrap(project.clips.first?.lease?.loader.reader)
        project.clips.removeAll(); project.schedule()
        try await waitForRelease(other)
        XCTAssertEqual(try reader.read(offset: 0, count: 4), bytes.prefix(4))
        // Assert a real live job even under optimized ARC lifetime shortening.
        withExtendedLifetime(job) {}
        // Once the final export reference leaves, the source closes without dismissing the editor.
        job = nil
        try await waitForRelease(reader)

        // A lease is not a capability to read through a lock, even with a live export.
        await project.add(AppModel.entry(a))
        let locked = try XCTUnwrap(project.clips.first?.lease?.loader.reader)
        let lockedJob = try await project.job(ExportChoice())
        await model.vault.lock()
        XCTAssertThrowsError(try locked.read(offset: 0, count: 1))
        withExtendedLifetime(lockedJob) {}
    }

    func testRemovingOrReplacingSoundtrackReleasesOnlyItsOwnLease() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root.appendingPathComponent("model"))
        let session = try await model.vault.setupSession(passcode: "2468")
        model.inVault = true; model.privateAlbumSession = session
        let url = root.appendingPathComponent("short.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
            pcm.frameLength = 256; pcm.floatChannelData?[0].update(repeating: 0, count: 256)
            try file.write(from: pcm)
        }
        let bytes = try Data(contentsOf: url)
        let a = try await model.vault.importData(bytes, name: "A.wav", parent: nil, session: session)
        let b = try await model.vault.importData(bytes, name: "B.wav", parent: nil, session: session)
        let project = ClipProject(model: model, privateLibrary: true)
        defer { project.stop() }
        await project.setSoundtrack(AppModel.entry(a))
        let first = try XCTUnwrap(project.soundtrack?.lease?.loader.reader)
        await project.setSoundtrack(AppModel.entry(b))
        let second = try XCTUnwrap(project.soundtrack?.lease?.loader.reader)
        try await waitForRelease(first)
        XCTAssertEqual(try second.read(offset: 0, count: 4), bytes.prefix(4))
        await project.setSoundtrack(nil)
        try await waitForRelease(second)
    }

    private func waitForRelease(_ reader: CryptoReader) async throws {
        for _ in 0..<100 {
            if (try? reader.read(offset: 0, count: 1)) == nil { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("A reader with no preview, clip, soundtrack or export reference stayed open.")
    }

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clip-studio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }
}
