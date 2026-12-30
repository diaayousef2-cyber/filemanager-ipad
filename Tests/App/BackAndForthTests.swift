import AVFoundation
import SwiftUI
import XCTest
import FileManagerCore
@testable import FileManager

/// Back and Forth on Apple's player: the copy of the way back, both turns in the loop's timeline, and the clock.
@MainActor final class BackAndForthTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Back-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// 12 pictures a second; picture n is a flat color with red 80 + 3·n.
    private func movie(frames: Int) async throws -> URL {
        let url = root.appendingPathComponent("Numbered-\(frames).mp4")
        try await WorkspaceDebugFixture.makeVideo(url, frames: frames)
        return url
    }
    private func player(_ url: URL, mode: PlaybackRepeat = .backAndForth) -> PlaybackController {
        var state = PreviewWorkspace(); state.repeatMode = mode; state.edits.muted = true
        let entry = ExplorerEntry(id: url.path, name: url.lastPathComponent, kind: .video, size: 1, modified: .distantPast)
        let playback = PlaybackController(file: OpenFile(entry: entry, url: url), state: state, vault: VaultStore(root: root.appendingPathComponent("Vault"), keys: MemoryDeviceKeyStore()))
        playback.loopsItself = { true }
        return playback
    }
    private func waitUntil(_ what: String, seconds: Double = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Red in the middle of every picture, and when it is shown.
    private func pictures(_ asset: AVAsset, until end: Double = .infinity) async throws -> [(red: Int, at: Double)] {
        let tracks = try await asset.loadTracks(withMediaType: .video), track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        if end.isFinite { reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: end, preferredTimescale: 600)) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output); XCTAssertTrue(reader.startReading(), reader.error?.localizedDescription ?? "")
        var result: [(Int, Double)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(frame, .readOnly); defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
            result.append((Int(base[CVPixelBufferGetHeight(frame) / 2 * CVPixelBufferGetBytesPerRow(frame) + CVPixelBufferGetWidth(frame) / 2 * 4 + 2]),
                           CMSampleBufferGetPresentationTimeStamp(sample).seconds))
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "")
        return result
    }

    /// The copy of the stretch before must not keep the memory the next one needs.
    func testACrowdedCopyGivesWayAndIsAskedForAgain() async throws {
        var held: BackwardRoom.Share? = BackwardRoom.shared.take(BackwardRoom.shared.bytes); XCTAssertNotNil(held)
        let playback = player(try await movie(frames: 40)); defer { playback.stop() }
        await playback.start(); playback.play()
        try await waitUntil("crowded") { playback.backwardCrowded }
        XCTAssertNil(playback.backward.copy); XCTAssertTrue(playback.playing)
        held = nil
        try await waitUntil("made") { playback.backward.copy != nil }
        XCTAssertFalse(playback.backwardCrowded)
    }

    func testCopyHoldsThePicturesInTheOppositeOrder() async throws {
        let url = try await movie(frames: 40), asset = AVURLAsset(url: url), room = BackwardRoom(bytes: 64 * 1_048_576)
        let length = try await asset.load(.duration).seconds
        let original = try await pictures(asset)
        guard original.count == 40 else { return XCTFail("Expected 40 source pictures, got \(original.count)") }
        let copy = try await BackwardMaker.make(asset, from: 0, to: length, room: room)
        let made = try await pictures(copy.movie.asset)
        guard made.count == 39 else { return XCTFail("Expected all but the last picture (39), got \(made.count)") }
        for (index, picture) in made.enumerated() {
            XCTAssertEqual(picture.red, original[38 - index].red, accuracy: 4, "picture \(index)")
            XCTAssertEqual(picture.at, Double(index) / 12, accuracy: 0.001)
        }
        let back = try XCTUnwrap(copy.pictures.stretch(0, length))
        XCTAssertEqual(back.lowerBound, 1.0 / 12, accuracy: 0.001); XCTAssertEqual(back.upperBound, 39.0 / 12, accuracy: 0.001)

        // One timeline: there, back, there. No picture twice at a turn, none missing.
        let line = try XCTUnwrap(LoopTimeline(start: 0, end: length, back: back, quick: true))
        let composition = try await LoopComposer.make(asset: asset, timeline: line, audio: nil, legible: nil, backward: copy)
        let total = try await composition.load(.duration).seconds
        XCTAssertEqual(total, line.total, accuracy: 0.001)
        let order = Array(0..<40) + (1..<39).reversed() + Array(0..<40)
        // (A cut a hair inside a picture may list its neighbour for no time at all: never on screen.)
        let read = try await pictures(composition, until: line.leadIn + line.backLength + line.length - 0.01)
        let shown = read.indices.filter { $0 + 1 == read.count || read[$0 + 1].at - read[$0].at > 0.002 }.map { read[$0].red }
        XCTAssertEqual(shown.count, order.count)
        for (index, pair) in zip(shown, order).enumerated() { XCTAssertEqual(pair.0, original[pair.1].red, accuracy: 4, "place \(index)") }
    }

    func testRoomIsGivenBack() throws {
        let room = BackwardRoom(bytes: 100)
        var first = room.take(60)
        XCTAssertNotNil(first); XCTAssertNil(room.take(60), "it is taken")
        first = nil
        XCTAssertNotNil(room.take(100))
    }

    /// It runs up and down without a stop, also at another speed and between A and B; then forward again.
    func testPlayerGoesBackAndForth() async throws {
        let playback = player(try await movie(frames: 30))   // 2.5 s
        defer { playback.stop() }
        await playback.start()
        try await waitUntil("a way back") { playback.goingBackward }
        XCTAssertNil(playback.backwardProblem)
        /// Follows the clock for `seconds`: how often it turned, and the longest it stood still.
        func follow(_ seconds: Double) async throws -> (turns: Int, still: Double, range: ClosedRange<Double>) {
            var last = playback.playerSeconds ?? 0, up: Bool?, turns = 0, still = 0.0, moved = CACurrentMediaTime(), low = last, high = last
            let end = CACurrentMediaTime() + seconds
            while CACurrentMediaTime() < end {
                try await Task.sleep(for: .milliseconds(8))
                let now = playback.playerSeconds ?? 0, step = now - last
                if abs(step) > 0.001 {
                    if let up, up != (step > 0) { turns += 1 }
                    XCTAssertLessThan(abs(step), 0.4, "it never jumps")
                    up = step > 0; still = max(still, CACurrentMediaTime() - moved); moved = CACurrentMediaTime()
                    last = now; low = min(low, now); high = max(high, now)
                }
            }
            // A freeze that lasts through the end has no subsequent frame to close the interval.
            return (turns, max(still, CACurrentMediaTime() - moved), low...high)
        }
        let whole = try await follow(7)
        XCTAssertTrue((2...4).contains(whole.turns), "\(whole.turns) turns"); XCTAssertLessThan(whole.still, 0.3)
        playback.setSpeed(2)
        let fast = try await follow(5)
        XCTAssertTrue((3...5).contains(fast.turns), "\(fast.turns) turns at 2×")
        playback.setSpeed(1)
        playback.setLoop(ABLoop(start: 0.5, end: 1.5))
        try await waitUntil("between A and B") { playback.timeline?.start == 0.5 && playback.goingBackward }
        let part = try await follow(4)
        XCTAssertGreaterThanOrEqual(part.turns, 3); XCTAssertGreaterThan(part.range.lowerBound, 0.4); XCTAssertLessThan(part.range.upperBound, 1.6)

        // Frame steps follow the video, not the way back.
        try await waitUntil("on the way back") { playback.goingBackward && (playback.playerSeconds ?? 0) > 0.8 }
        playback.pause(); let frame = playback.currentFrame
        playback.step(1); await playback.settle()
        XCTAssertEqual(playback.currentFrame, frame + 1); XCTAssertFalse(playback.goingBackward)

        playback.repeatMode = .one; playback.play()
        try await waitUntil("forward only") { playback.timeline != nil && playback.timeline?.back == nil }
        XCTAssertNil(playback.backward.copy, "nothing of it stays")
        XCTAssertFalse(playback.goingBackward)
    }

    func testChoiceSaysWhyItIsOff() async throws {
        let playback = player(try await movie(frames: 24), mode: .one)
        defer { playback.stop() }
        await playback.start()
        try await waitUntil("ready") { playback.duration > 0 && playback.videoSize.width > 0 }
        XCTAssertNil(playback.backwardProblem)
        playback.editedRecording = true
        XCTAssertNotNil(playback.backwardProblem)
        XCTAssertNil(playback.backwardNote, "the mode is off")
    }
}
