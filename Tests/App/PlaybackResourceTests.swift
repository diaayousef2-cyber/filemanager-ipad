import AVFoundation
import CryptoKit
import FileManagerCore
import UIKit
import XCTest
@testable import FileManager

@MainActor final class PlaybackResourceTests: XCTestCase {
    private func pixel() throws -> CGImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let result = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image {
            UIColor.green.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return try XCTUnwrap(result.cgImage)
    }

    func testVirtualMovieRolloverCannotExceedAppWideStandbyLimit() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let entry = ExplorerEntry(id: "clip", name: "clip.mp4", kind: .video, size: 1, modified: .distantPast)
        let player = PlaybackController(file: OpenFile(entry: entry), state: .fresh, vault: model.vault)
        player.vlc = player.makeVLCPlayer(start: nil, paused: true)
        let before = PlaybackController.standbyCount
        defer { player.stop(); PlaybackController.standbyCount = before }
        PlaybackController.standbyCount = PlaybackController.standbyLimit
        XCTAssertFalse(player.openStandby(at: 0))
        XCTAssertTrue(player.standbys.isEmpty)
        XCTAssertEqual(PlaybackController.standbyCount, PlaybackController.standbyLimit)
    }

    func testChapterMarkersCoverLongRecordingAndRemainBounded() {
        let chapters = (0..<10_001).map { MediaChapter(start: Double($0), title: "") }
        let marks = PlaybackController.timelineMarks(chapters)
        XCTAssertEqual(marks.count, 200); XCTAssertEqual(marks.first, 0); XCTAssertEqual(marks.last, 10_000)
        XCTAssertEqual(Set(marks).count, 200)
        XCTAssertEqual(PlaybackController.timelineMarks(Array(chapters.prefix(3))), [0, 1, 2])
    }

    func testPosterNeverRegistersForLiveTicksAndLiveStopsAsSoonAsCovered() throws {
        let frame = try pixel(), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let tile = FlipbookSurface(frame: window.bounds)
        let still = FrameSet(frames: [frame], interval: 0.016), live = FrameSet(frames: [frame, frame], interval: 0.5)
        tile.set(still); window.addSubview(tile)
        XCTAssertNotNil(tile.layer.contents); XCTAssertFalse(tile.clockRegistered)
        tile.set(live); XCTAssertTrue(tile.clockRegistered)
        tile.presentationVisible = false; XCTAssertFalse(tile.clockRegistered)
        tile.presentationVisible = true; XCTAssertTrue(tile.clockRegistered)
        tile.set(still); XCTAssertFalse(tile.clockRegistered)
        tile.set(live); tile.removeFromSuperview(); XCTAssertFalse(tile.clockRegistered)
    }

    func testQueuedClipExportUsesSubmittedEditAfterStudioCloses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root), url = try XCTUnwrap(Bundle.main.url(forResource: "clip-loop-fallback", withExtension: "mp4", subdirectory: "WorkspaceMedia"))
        let project = ClipProject(model: model, privateLibrary: false), asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let entry = ExplorerEntry(id: "clip", name: "clip.mp4", kind: .video, size: 8, modified: .distantPast)
        project.clips = [.init(entry: entry, asset: asset, duration: duration, start: 0, end: 1)]
        let build = project.prepareExport(ExportChoice())
        project.clips[0].start = 0.5; project.clips[0].muted = true; project.stop()
        let work = try await build(), seconds = try await work.asset.load(.duration).seconds
        XCTAssertEqual(seconds, 1, accuracy: 0.01); XCTAssertFalse(work.silent)
    }

    func testExportRequiresRealSoundWhenRequestedAndOriginalIsUntouched() async throws {
        func fixture(_ name: String) throws -> URL {
            try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "mp4", subdirectory: "WorkspaceMedia"))
        }
        let original = try fixture("clip-loop-fallback"), withoutSound = try fixture("clip-loop-2s")
        let before = SHA256.hash(data: try Data(contentsOf: original))
        let source = AVURLAsset(url: original), silent = AVURLAsset(url: withoutSound)
        let silentSeconds = try await silent.load(.duration).seconds
        var choice = ExportChoice(); choice.video.codec = .h264
        let work = try await VideoRendering.editedJob(asset: source, edits: VideoEdits(), choice: choice)
        do {
            try await ExportRun.check(withoutSound, job: work, seconds: silentSeconds)
            XCTFail("A correct duration without the requested sound must not be published")
        } catch let error as FMError { if case .unsupported = error {} else { XCTFail(String(describing: error)) } }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        try await MediaEncoder.export(work, to: out) { _ in }
        let duration = try await source.load(.duration).seconds
        try await ExportRun.check(out, job: work, seconds: duration)
        let audio = try AVAudioFile(forReading: out)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 48_000))
        try audio.read(into: buffer)
        XCTAssertGreaterThan(buffer.frameLength, 0)
        let samples = try XCTUnwrap(buffer.floatChannelData)
        XCTAssertTrue((0..<Int(buffer.frameLength)).contains { abs(samples[0][$0]) > 0.001 })
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: original)), before)
    }

    func testTruncatedGIFIsRejectedWithoutDecodingTheAnimation() async throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: out) }
        // A valid 1x1 GIF minus the final delimiter.
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        try Data(gif.dropLast()).write(to: out)
        let work = MediaEncoder.Job(asset: AVMutableComposition(), format: .gif)
        do { try await ExportRun.check(out, job: work, seconds: 1); XCTFail("Incomplete GIF accepted") }
        catch let error as FMError { if case .unsupported = error {} else { XCTFail(String(describing: error)) } }
        try gif.write(to: out)
        try await ExportRun.check(out, job: work, seconds: 1)
    }

    func testSplitDockSlotAlwaysAnimatesFromItsRealSide() {
        let bounds = CGRect(x: 20, y: 50, width: 900, height: 600)
        let frame = CGRect(x: 330, y: 420, width: 110, height: 210)
        for side in StageDockSide.allCases {
            let edge = SnapLanding(frame: frame, side: side).edge(in: bounds)
            switch side {
            case .leading: XCTAssertEqual(edge.minX, bounds.minX); XCTAssertEqual(edge.height, frame.height)
            case .trailing: XCTAssertEqual(edge.maxX, bounds.maxX); XCTAssertEqual(edge.height, frame.height)
            case .top: XCTAssertEqual(edge.minY, bounds.minY); XCTAssertEqual(edge.width, frame.width)
            case .bottom: XCTAssertEqual(edge.maxY, bounds.maxY); XCTAssertEqual(edge.width, frame.width)
            case .middle: XCTAssertEqual(edge.midX, frame.midX); XCTAssertEqual(edge.height, frame.height)
            }
        }
    }

    func testRetirementClosesParkedAndPreparedReadersWithoutDisturbingUnrelatedMedia() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let stage = model.stage
        func item(_ path: String) -> MediaItem {
            let e = ExplorerEntry(id: path, name: path, kind: .image, size: 8, modified: .distantPast, publicPath: path)
            return MediaItem(file: OpenFile(entry: e), state: .fresh, vault: stage.vault, queue: [e], playlistID: nil)
        }
        let parked = item("gone/inner/parked.png"), retained = item("gone2/retained.png")
        stage.items[parked.id] = parked; stage.state.openPicture(parked.id)
        stage.items[retained.id] = retained; stage.state.openPicture(retained.id)
        stage.stepAside()
        let current = item("gone/now.png"), queued = item("gone/next.png")
        stage.items[current.id] = current; stage.state.openPicture(current.id)
        stage.prepared = (current.id, queued.file.entry, queued)
        let queuedTicket = stage.beginQueueRead(queued.file.entry), otherTicket = stage.beginQueueRead(retained.file.entry)
        let paths = PublicPathMap([("gone", nil)])
        stage.close(matching: { $0.publicPath.map { paths.resolve($0) == nil } == true })
        XCTAssertTrue(parked.stopped); XCTAssertTrue(current.stopped); XCTAssertTrue(queued.stopped)
        XCTAssertFalse(retained.stopped); XCTAssertNil(stage.queueReads[queuedTicket]); XCTAssertNotNil(stage.queueReads[otherTicket])
        XCTAssertNil(stage.away?.items[parked.id]); XCTAssertTrue(stage.away?.items[retained.id] === retained)
        XCTAssertNil(stage.prepared); XCTAssertTrue(stage.items.isEmpty)
        stage.closeAll()
    }

    func testTimerDoesNotCaptureNewResumedOrReplacementWindows() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root), album = UUID()
        let stage = model.stage
        func picture(_ name: String, id: UUID = UUID()) -> MediaItem {
            let e = ExplorerEntry(id: name, name: name, kind: .image, size: 8, modified: .distantPast, publicPath: name)
            let item = MediaItem(id: id, file: OpenFile(entry: e), state: .fresh, vault: stage.vault, queue: [e], playlistID: album)
            stage.items[id] = item
            if stage.state.window(id) == nil { stage.state.openPicture(id) }
            return item
        }
        let original = picture("first.jpg"), paused = picture("paused.jpg"), removed = picture("before.jpg")
        paused.imagePaused = true
        stage.setSleep(.minutes(15))
        let late = picture("late.jpg"), replacement = picture("after.jpg", id: removed.id)
        paused.imagePaused = false
        stage.fireSleep()
        XCTAssertTrue(original.imagePaused)
        XCTAssertFalse(late.imagePaused); XCTAssertFalse(paused.imagePaused); XCTAssertFalse(replacement.imagePaused)
        stage.setSleep(.endOfItem, from: late)
        XCTAssertTrue(stage.sleepEndItem === late)
        stage.advance(late, direction: 1, automatic: true)
        XCTAssertNil(stage.sleep); XCTAssertTrue(late.imagePaused)
        late.imagePaused = true; original.imagePaused = false
        stage.setSleep(.endOfItem, from: late)
        XCTAssertFalse(stage.sleepTargets.contains { $0.item === late })
        late.imagePaused = false; stage.fireSleep()
        XCTAssertTrue(original.imagePaused); XCTAssertFalse(late.imagePaused)

    }

    func testOlderReverseGenerationsDiscardBytesAndReturnReservationExactlyOnce() throws {
        let room = BackwardRoom(bytes: 128)
        var windows = try XCTUnwrap(BackwardWindows(from: 0, to: 1, fps: 30, room: 120))
        _ = windows.took([0, 32_000, 64_000])
        let positions = try XCTUnwrap(windows.pictures)
        let first = BackwardCopy(movie: MemoryMovie(Data([1, 2])), pictures: positions, share: try XCTUnwrap(room.take(64)))
        let second = BackwardCopy(movie: MemoryMovie(Data([3, 4])), pictures: positions, share: try XCTUnwrap(room.take(64)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        let entry = ExplorerEntry(id: "a", name: "a.mp4", kind: .video, size: 1, modified: .distantPast, publicPath: "a.mp4")
        let player = PlaybackController(file: OpenFile(entry: entry), state: .fresh, vault: model.vault)
        player.repeatMode = .backAndForth
        player.backward.generations = [.init(value: first), .init(value: second)]; player.backward.copy = second
        XCTAssertNil(room.take(1))
        player.releaseBackwardForPressure()
        XCTAssertNil(first.movie.bytes.count); XCTAssertNil(second.movie.bytes.count)
        XCTAssertTrue(player.backward.pressureLimited); XCTAssertNil(player.backward.copy)
        first.discard(); second.discard()   // idempotent including later deinit
        let all = try XCTUnwrap(room.take(128))
        withExtendedLifetime(all) { XCTAssertNil(room.take(1)) }
        player.repeatMode = .one
        XCTAssertFalse(player.backward.pressureLimited)
        player.stop()
    }

    func testActualEncoderBytesMustFitAcrossAllCopiesAndReturnSlack() throws {
        let room = BackwardRoom(bytes: 100)
        let a = try XCTUnwrap(room.take(45)), b = try XCTUnwrap(room.take(40))
        XCTAssertTrue(a.accommodate(60)); XCTAssertFalse(b.accommodate(41))
        XCTAssertFalse(a.accommodate(.max)); XCTAssertNil(room.take(1))
        a.trim(to: 12)
        XCTAssertTrue(b.accommodate(80)); XCTAssertNotNil(room.take(8)); XCTAssertNil(room.take(9))
        a.trim(to: -1)
        withExtendedLifetime((a, b)) { XCTAssertNil(room.take(9)) }
    }

    func testRecoveredDecoderAssetsShareRevocationAndNonzeroDataSlice() throws {
        let data = Data([10, 20, 30, 40, 50])[2..<5]
        let before = MemoryMovie(data), recovered = before.again()
        XCTAssertNotEqual(before.asset.url, recovered.asset.url)
        XCTAssertEqual(before.bytes.chunk(0..<2), Data([30, 40]))
        XCTAssertEqual(recovered.bytes.chunk(2..<3), Data([50]))
        recovered.empty()
        XCTAssertNil(before.bytes.count); XCTAssertNil(before.bytes.chunk(0..<1))
        XCTAssertNil(recovered.again().bytes.count)
    }

    func testAVReadWindowsClipEOFAndDoNotOverflow() {
        for offset in 0...32 {
            for current in offset...40 {
                for length in 0...35 {
                    let end = min(32, offset + length)
                    XCTAssertEqual(MemoryMovie.readRange(size: 32, offset: Int64(offset), current: Int64(current),
                                                         length: length, toEnd: false), min(current, end)..<end)
                }
            }
        }
        XCTAssertEqual(MemoryMovie.readRange(size: 7, offset: 5, current: 5, length: .max, toEnd: false), 5..<7)
        XCTAssertEqual(MemoryMovie.readRange(size: 7, offset: .max, current: .max, length: .max, toEnd: false), 7..<7)
        XCTAssertEqual(MemoryMovie.readRange(size: 7, offset: 2, current: 3, length: 0, toEnd: true), 3..<7)
        XCTAssertEqual(MemoryMovie.readRange(size: 7, offset: 3, current: 0, length: 2, toEnd: false), 3..<5)
        XCTAssertNil(MemoryMovie.readRange(size: 7, offset: 3, current: -1, length: 1, toEnd: false))
    }

    func testDiscardedBatchStopsAfterInFlightFrameAndNextItemStillWrites() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = CodecGate(), store = ThumbnailStore(root: folder)
        let writer = ThumbnailWriter(store: store, quiet: 0, encode: gate.encode)
        let frame = try pixel()
        func item(_ name: String, _ count: Int) -> ThumbnailWriter.Item {
            .init(key: ThumbnailSlot(item: name, slot: "test", variant: "a"), space: .shared,
                  frames: Array(repeating: frame, count: count), duration: nil,
                  owner: ThumbnailOwner(space: "public", item: name, variant: "a"))
        }
        defer { gate.release() }
        let dropped = item("dropped", 75), kept = item("kept", 1)
        writer.add("dropped", dropped)
        let deadline = Date().addingTimeInterval(10)
        while gate.calls == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(gate.calls, 1)
        writer.cancel { $0.item == "dropped" }
        writer.add("kept", kept)
        gate.release()
        await writer.finish("kept")
        XCTAssertEqual(gate.calls, 2, "one already running and one from the next item; not the other 74")
        XCTAssertNil(store.read(dropped.key, in: .shared)); XCTAssertNotNil(store.read(kept.key, in: .shared))
    }
}

private final class CodecGate: @unchecked Sendable {
    private let lock = NSLock(), latch = DispatchSemaphore(value: 0)
    private var n = 0
    var calls: Int { lock.withLock { n } }
    func release() { latch.signal() }
    func encode(_ frame: CGImage) -> Data? {
        let first = lock.withLock { n += 1; return n == 1 }
        if first { _ = latch.wait(timeout: .now() + 12) }
        return Data([1, 2, 3])
    }
}
