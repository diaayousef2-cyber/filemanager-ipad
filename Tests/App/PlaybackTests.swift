import XCTest
import AVFoundation
import CoreVideo
import CryptoKit
import UIKit
@testable import FileManager
import FileManagerCore

/// Saved streams through the loopback server, seeking with a visible frame, subtitles,
/// resume positions, A–B loops, the editor's time mapping and linked panes.
@MainActor final class PlaybackTests: XCTestCase {
    private let fixtures = "http://127.0.0.1:8765/Streams/"

    func testExternalCaptionWindowSurvivesClockTicksButNotSeekDelayOrFileReplacement() throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let playback = PlaybackController(file: OpenFile(entry: entry("Film.mp4")), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        playback.subtitleChoice = "external:Film.srt"
        playback.externalSubtitles = SubtitleTrack(cues: [.init(start: 1, end: 4, text: "Long"),
                                                          .init(start: 2, end: 3, text: "Short")])
        func tick(_ time: Double) { playback.clock.seconds = time; playback.updateSubtitle() }
        tick(1.1); XCTAssertEqual(playback.subtitleText, "Long")
        let first = try XCTUnwrap(playback.externalSubtitleWindow)
        for i in 0..<500 { tick(1.1 + Double(i) / 1000) }
        XCTAssertEqual(playback.externalSubtitleWindow, first, "stable playback must not query every tick")
        tick(2); XCTAssertEqual(playback.subtitleText, "Long\nShort")
        tick(3); XCTAssertEqual(playback.subtitleText, "Long")
        tick(0.5); XCTAssertNil(playback.subtitleText)
        tick(2.5); playback.setSubtitleDelay(1); XCTAssertEqual(playback.subtitleText, "Long")
        playback.setSubtitleDelay(-1); XCTAssertEqual(playback.subtitleText, "Long")
        playback.setSubtitleDelay(0); XCTAssertEqual(playback.subtitleText, "Long\nShort")
        playback.externalSubtitles = SubtitleTrack(cues: [.init(start: 0, end: 20, text: "Other")])
        XCTAssertNil(playback.externalSubtitleWindow)
        playback.updateSubtitle(); XCTAssertEqual(playback.subtitleText, "Other")
        tick(20); XCTAssertNil(playback.subtitleText)
        playback.selectSubtitle("off"); XCTAssertNil(playback.externalSubtitleWindow)
    }

    // MARK: Seeking (B-80, B-81)

    func testSavedStreamsAndReferenceSeekTenTimesWithAVisibleFrame() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let streams = ["clear": ["index.m3u8", "seg000.ts", "seg001.ts"], "aes": ["index.m3u8", "key.bin", "seg000.ts", "seg001.ts"],
                       "fmp4": ["index.m3u8", "init.mp4", "seg000.m4s", "seg001.m4s"]]
        var random = SeededRandom(seed: 0xA07_5EE4)
        for (name, files) in streams.sorted(by: { $0.key < $1.key }) {
            let folder = root.appendingPathComponent(name + "-offline")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in files { try await download(name + "/" + file, to: folder.appendingPathComponent(file)) }
            try await assertSeeks(OpenFile(entry: entry("index.m3u8"), url: folder.appendingPathComponent("index.m3u8")), label: name, streamed: true, random: &random)
        }
        let reference = root.appendingPathComponent("reference.mp4")
        try await download("reference.mp4", to: reference)
        try await assertSeeks(OpenFile(entry: entry("reference.mp4"), url: reference), label: "reference", streamed: false, random: &random)
    }

    func testEncryptedRangeNeverAcknowledgesSyntheticEOF() throws {
        let mib = UInt64(CryptoReader.chunkSize), size = 43 * mib + 217
        for readAhead in [false, true] {
            let start: Int64 = 811, current: Int64 = 1_009
            let requested = 35 * Int(mib) + 21
            var range = try XCTUnwrap(EncryptedAssetLoader.Range(size: size, requested: start, current: current,
                                                                  length: readAhead ? 0 : requested, toEnd: readAhead))
            let expected = readAhead ? size : UInt64(start) + UInt64(requested)
            var consumed = UInt64(current)
            while !range.complete {
                XCTAssertEqual(range.offset, consumed)
                let slice = range.nextCount
                XCTAssertGreaterThan(slice, 0); XCTAssertLessThanOrEqual(slice, Int(mib))
                XCTAssertEqual(consumed / mib, (consumed + UInt64(slice) - 1) / mib)
                try range.accept(slice); consumed += UInt64(slice)
                if consumed >= 24 * mib && consumed < expected { XCTAssertFalse(range.complete) }
            }
            XCTAssertEqual(consumed, expected); XCTAssertEqual(range.nextCount, 0)
            XCTAssertThrowsError(try range.accept(1))
        }
        XCTAssertNil(EncryptedAssetLoader.Range(size: 17, requested: 20, current: 20, length: 47, toEnd: true))
    }

    /// Unlike a movie with trailing padding, every byte after the old 24 MiB
    /// ceiling is playable audio. Read through its final, distinctive PCM sample.
    func testEntirePrivatePCMStreamDecodesBeyond24MiB() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("long.wav"), sealed = root.appendingPathComponent("long.dat")
        let bytes = 26 * 1_048_576 + 2, frames = bytes / 2
        var header = Data("RIFF".utf8)
        func little<T: FixedWidthInteger>(_ value: T) {
            var x = value.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) }
        }
        little(UInt32(36 + bytes)); header.append(Data("WAVEfmt ".utf8)); little(UInt32(16))
        little(UInt16(1)); little(UInt16(1)); little(UInt32(48_000)); little(UInt32(96_000))
        little(UInt16(2)); little(UInt16(16)); header.append(Data("data".utf8)); little(UInt32(bytes))
        try header.write(to: source)
        let handle = try FileHandle(forWritingTo: source)
        do {
            try handle.seekToEnd()
            let packet = Data((0..<65_536).map { UInt8(truncatingIfNeeded: $0 / 16) })
            for _ in 0..<(26 * 1_048_576 / packet.count) { try handle.write(contentsOf: packet) }
            try handle.write(contentsOf: Data([0x57, 0x13])); try handle.close()
        } catch { try? handle.close(); throw error }
        let key = SymmetricKey(size: .bits256), id = UUID()
        try await BackgroundWork.run { try CryptoReader.write(from: source, to: sealed, master: key, id: id) }
        let file = try CryptoReader(url: sealed, master: key, expectedID: id)
        let loader = try XCTUnwrap(EncryptedAssetLoader(reader: file, name: "long.wav", sourceID: UUID()))
        defer { withExtendedLifetime(loader) {}; file.revoke() }
        let tracks = try await loader.asset.loadTracks(withMediaType: .audio), track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: loader.asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        XCTAssertTrue(reader.canAdd(output)); reader.add(output)
        XCTAssertTrue(reader.startReading(), reader.error?.localizedDescription ?? "")
        var count = 0, tail = [UInt8](repeating: 0, count: 2)
        while let sample = output.copyNextSampleBuffer() {
            count += CMSampleBufferGetNumSamples(sample)
            if let block = CMSampleBufferGetDataBuffer(sample) {
                let n = CMBlockBufferGetDataLength(block)
                if n >= 2 {
                    let result = tail.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: n - 2, dataLength: 2, destination: $0.baseAddress!) }
                    XCTAssertEqual(result, kCMBlockBufferNoErr)
                }
            }
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "")
        XCTAssertEqual(count, frames); XCTAssertEqual(tail, [0x57, 0x13])
    }

    /// AVFoundation opens a movie by asking for all of it. A private video larger than any one
    /// answer still plays with Apple's decoder, at once, and seeks.
    func testLargePrivateVideoPlaysAndSeeks() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var movie = try await URLSession.shared.data(from: URL(string: fixtures + "reference.mp4")!).0
        // 90 MB of padding the player skips.
        let padding = 90 * 1_048_576
        movie.append(contentsOf: withUnsafeBytes(of: UInt32(padding).bigEndian, Array.init) + Array("free".utf8))
        movie.append(Data(count: padding - 8))
        let key = SymmetricKey(size: .bits256), id = UUID(), file = root.appendingPathComponent("large.dat")
        try CryptoReader.write(data: movie, to: file, master: key, id: id)
        let reader = try CryptoReader(url: file, master: key, expectedID: id)
        let loader = try XCTUnwrap(EncryptedAssetLoader(reader: reader, name: "large.mp4", sourceID: UUID()))
        let begun = Date()
        let playable = try await loader.asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let duration = try await loader.asset.load(.duration).seconds
        XCTAssertLessThan(Date().timeIntervalSince(begun), 5)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: loader.asset))
        try await waitUntil(10, "ready") { player.currentItem?.status == .readyToPlay }
        for part in [0.8, 0.1, 0.5] {
            let finished = await player.seek(to: CMTime(seconds: duration * part, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(finished)
            XCTAssertEqual(player.currentTime().seconds, duration * part, accuracy: 0.1)
        }
        player.replaceCurrentItem(with: nil)
    }

    func testPrivateSavedStreamPlaysFromTheLibraryWithoutPlaintext() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        defer { model.closePreview() }
        let folder = try await model.vault.createFolder(name: "clip-offline", parent: nil)
        var playlist: FileManagerCore.LibraryItem?
        for file in ["index.m3u8", "key.bin", "seg000.ts", "seg001.ts"] {
            let data = try await URLSession.shared.data(from: URL(string: fixtures + "aes/" + file)!).0
            let item = try await model.vault.importData(data, name: file, parent: folder.id)
            if file == "index.m3u8" { playlist = item }
        }
        let item = try XCTUnwrap(playlist)
        let before = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).count
        let playback = PlaybackController(file: try await model.open(AppModel.entry(item)), state: PreviewWorkspace(), vault: model.vault)
        defer { playback.stop() }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(20, "private stream plays") { playback.seconds > 0.3 && playback.videoSize.width > 0 }
        XCTAssertTrue(playback.streamed); XCTAssertFalse(playback.usingVLC)
        playback.pause(); playback.go(to: 3)
        try await waitUntil(5, "private stream seeks") { abs((playback.player?.currentTime().seconds ?? 0) - 3) < 0.3 }
        // Segments are decrypted in memory per request: no new temporary files.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).count, before)
        await model.vault.lock()
    }

    func testLoopbackServerServesRangesAndRefusesEverythingElse() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Stream"), outside = root.appendingPathComponent("secret.txt")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let body = Data((0..<10_000).map { UInt8($0 % 251) })
        try body.write(to: folder.appendingPathComponent("sub/seg 1.ts")); try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.ts"), withDestinationURL: outside)
        let server = LocalStreamServer(files: FolderStreamFiles(root: folder))
        defer { server.stop() }
        let url = try await server.start(path: ["sub", "seg 1.ts"])
        XCTAssertEqual(url.host, "127.0.0.1")
        let session = URLSession(configuration: .ephemeral)
        let (whole, response) = try await session.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200); XCTAssertEqual(whole, body)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "video/mp2t")
        var ranged = URLRequest(url: url); ranged.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        let (part, partial) = try await session.data(for: ranged)
        XCTAssertEqual((partial as? HTTPURLResponse)?.statusCode, 206); XCTAssertEqual(part, body.subdata(in: 100..<200))
        var suffix = URLRequest(url: url); suffix.setValue("bytes=-10", forHTTPHeaderField: "Range")
        let suffixed = try await session.data(for: suffix).0
        XCTAssertEqual(suffixed, body.suffix(10))
        var beyond = URLRequest(url: url); beyond.setValue("bytes=20000-", forHTTPHeaderField: "Range")
        let refused = try await session.data(for: beyond).1 as? HTTPURLResponse
        XCTAssertEqual(refused?.statusCode, 416)
        var head = URLRequest(url: url); head.httpMethod = "HEAD"
        let headResponse = try await session.data(for: head)
        XCTAssertEqual((headResponse.1 as? HTTPURLResponse)?.expectedContentLength, 10_000); XCTAssertTrue(headResponse.0.isEmpty)
        let base = url.absoluteString.replacingOccurrences(of: "/sub/seg%201.ts", with: "")
        for path in ["/link.ts", "/..%2Fsecret.txt", "/sub/..%2F..%2Fsecret.txt", "/%2e%2e/secret.txt", "/sub%2Fseg%201.ts", "/missing.ts"] {
            let response = try await session.data(from: URL(string: base + path)!).1 as? HTTPURLResponse
            XCTAssertEqual(response?.statusCode, 404, path)
        }
        let wrongToken = url.absoluteString.replacingOccurrences(of: server.token, with: String(repeating: "A", count: server.token.count))
        let wrong = try await session.data(from: URL(string: wrongToken)!).1 as? HTTPURLResponse
        XCTAssertEqual(wrong?.statusCode, 404)
        server.stop()
        do { _ = try await session.data(from: url); XCTFail("A stopped server must not answer") } catch {}
    }

    // MARK: Subtitles, resume, loop

    func testExternalSubtitlesBesideTheVideoFollowTimeAndDelay() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Film.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 120)
        try Data("1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hello</i> there\r\n\r\n2\r\n00:00:04,000 --> 00:00:05,000\r\nSecond\r\n".utf8).write(to: root.appendingPathComponent("Film.en.srt"))
        // Arabic in Windows-1256, as many subtitle sites still publish.
        let arabic = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsArabic.rawValue)))
        try XCTUnwrap("00:00:01.000 --> 00:00:03.000\nمرحبا بالعالم\n".data(using: arabic)).write(to: root.appendingPathComponent("Film.ar.srt"))
        let playback = PlaybackController(file: OpenFile(entry: entry("Film.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        await playback.start()
        try await waitUntil(10, "subtitle files found") { playback.subtitleChoices.count == 3 }
        playback.selectSubtitle("external:Film.en.srt")
        playback.go(to: 1.5)
        try await waitUntil(5, "cue shown") { playback.subtitleText == "Hello there" }
        playback.setSubtitleDelay(-1)
        XCTAssertNil(playback.subtitleText, "a cue one second earlier has ended at 2.5 s")
        playback.setSubtitleDelay(0)
        playback.selectSubtitle("external:Film.ar.srt"); playback.go(to: 2)
        try await waitUntil(5, "Windows-1256 decoded") { playback.subtitleText == "مرحبا بالعالم" }
        playback.selectSubtitle("off"); XCTAssertNil(playback.subtitleText)
    }

    func testResumePositionsRememberLongMediaAndForgetFinishedOnes() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Positions.json")
        let center = ResumeCenter.shared
        center.configure(publicURL: file)
        let film = ExplorerEntry(id: "Movies/Film.mp4", name: "Film.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Movies/Film.mp4")
        center.note(film, position: 30, duration: 3600)
        XCTAssertNil(center.position(for: film), "too early to remember")
        center.note(film, position: 1234, duration: 3600); center.flush()
        try await waitUntil(5, "positions written") { FileManager.default.fileExists(atPath: file.path) }
        center.configure(publicURL: root.appendingPathComponent("Other.json")); center.configure(publicURL: file)
        XCTAssertEqual(center.position(for: film), 1234)
        for tick in 1...30 { center.note(film, position: 1234 + Double(tick) / 4, duration: 3600, periodic: true) }
        center.note(film, position: 1241.5, duration: 3600)
        center.flush()
        try await waitUntil(5, "small updates persist through a pause") {
            guard let data = try? Data(contentsOf: file), let saved = try? ResumeBook.decode(data) else { return false }
            return saved.position(for: film.id) == 1241.5
        }
        center.relocate(using: PublicPathMap([("Movies", "Films")]))
        let moved = ExplorerEntry(id: "Films/Film.mp4", name: "Film.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Films/Film.mp4")
        XCTAssertNil(center.position(for: film)); XCTAssertEqual(center.position(for: moved), 1241.5)
        XCTAssertEqual(center.recent(privateLibrary: false).first?.key, "Films/Film.mp4")
        center.note(moved, position: 3590, duration: 3600)
        XCTAssertNil(center.position(for: moved), "near the end counts as watched")
        // Private positions live only while the library is open.
        let model = AppModel.testing(root.appendingPathComponent("Library")); await model.start(); try await model.openTestVault()
        let secret = ExplorerEntry(id: "x", name: "Secret.mp4", kind: .video, size: 0, modified: .distantPast, vaultID: UUID())
        center.note(secret, position: 500, duration: 4000)
        XCTAssertEqual(center.position(for: secret), 500)
        model.lock()
        XCTAssertNil(center.position(for: secret))
        try await model.openTestVault()
        try await waitUntil(5, "private positions sealed and reopened") { center.position(for: secret) == 500 }
        model.lock()
    }

    func testABLoopReturnsToItsStartWhilePlaying() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Loop.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 96)
        let playback = PlaybackController(file: OpenFile(entry: entry("Loop.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(10, "ready") { playback.duration > 0 }
        playback.go(to: 1); playback.toggleLoop(); XCTAssertEqual(playback.loop?.start ?? -1, 1, accuracy: 0.01)
        playback.go(to: 2); playback.toggleLoop(); XCTAssertEqual(playback.loop?.end ?? -1, 2, accuracy: 0.01)
        playback.go(to: 1.2); playback.play()
        var wrapped = false, highest = 0.0
        let deadline = Date().addingTimeInterval(3)
        var last = playback.seconds
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let now = playback.seconds
            highest = max(highest, now); if now < last - 0.5 { wrapped = true }; last = now
        }
        XCTAssertTrue(wrapped, "playback jumped back to A"); XCTAssertLessThan(highest, 2.4)
        playback.clearLoop(); XCTAssertNil(playback.loop)
    }

    /// B is set where playback already is: it goes back to A at once (the playing copy's end can
    /// no longer hold it), then loops; a seek past B lands at A; fine-tuning keeps it looping.
    func testABLoopSetWherePlaybackIsGoesBackAtOnceAndHolds() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Hold.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 96)
        let playback = PlaybackController(file: OpenFile(entry: entry("Hold.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(10, "ready") { playback.duration > 0 }
        playback.go(to: 1); playback.toggleLoop()
        playback.play()
        try await waitUntil(5, "played past 2 s") { playback.seconds >= 2.2 }
        playback.toggleLoop()
        let end = try XCTUnwrap(playback.loop?.end)
        try await waitUntil(2, "back at A") { playback.seconds < 1.6 }
        var highest = 0.0
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            highest = max(highest, playback.seconds)
        }
        XCTAssertLessThan(highest, end + 0.35, "the loop holds at B"); XCTAssertTrue(playback.playing)
        playback.pause(); playback.go(to: end + 2)
        XCTAssertEqual(playback.seconds, 1, accuracy: 0.01, "a seek past B lands at A")
        playback.placeLoop(end: end - 0.5)
        XCTAssertEqual(playback.loop?.end ?? 0, end - 0.5, accuracy: 0.001)
        playback.placeLoop(start: end)
        XCTAssertEqual(playback.loop?.start ?? 0, end - 0.5 - ABLoop.minimumLength, accuracy: 0.001, "A stops short of B")
    }

    /// An item that repeats itself plays on from its start at its end: never ended, still playing.
    func testWholeItemRepeatPlaysOnWithoutEnding() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Again.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 36)
        let playback = PlaybackController(file: OpenFile(entry: entry("Again.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        var endings = 0
        playback.ended = { endings += 1 }
        playback.loopsItself = { true }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(10, "ready") { playback.duration > 0 }
        playback.go(to: max(0, playback.duration - 1)); playback.play()
        var wrapped = false, last = playback.duration
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let now = playback.seconds
            if now < last - 1 { wrapped = true }; last = now
        }
        XCTAssertTrue(wrapped, "played on from the start"); XCTAssertEqual(endings, 0); XCTAssertTrue(playback.playing)
        // The loop is one copy of the file playing on: no switch between copies at the turn.
        XCTAssertEqual(playback.player?.currentItem?.asset is AVComposition, true)
        // Dragged to the very end, it starts over and the clock follows it from there.
        playback.beginScrub(); playback.scrub(to: playback.duration, rate: 1); playback.endScrub()
        XCTAssertLessThan(playback.seconds, 0.1, "the end of a repeating item is its start")
        try await waitUntil(3, "the clock follows again") { playback.seconds > 0.4 && playback.playing }
    }

    /// Non-frame-aligned audio cuts must not gain or lose samples on each pass.
    func testLoopCompositionKeepsAudioSampleBoundaries() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Samples.caf")
        let hz = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: hz, channels: 1))
        do {
            let audio = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
            buffer.frameLength = 44_100
            let samples = try XCTUnwrap(buffer.floatChannelData)[0]
            for i in 0..<44_100 { samples[i] = Float(i % 100) / 200 }
            try audio.write(from: buffer)
        }
        let first = 4_103, last = 22_317
        let line = try XCTUnwrap(LoopTimeline(start: Double(first) / hz, end: Double(last) / hz,
                                              lead: Double(first) / hz, quick: true))
        let composition = try await LoopComposer.make(asset: AVURLAsset(url: url), timeline: line, audio: nil, legible: nil)
        let tracks = try await composition.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let segments = try await track.load(.segments)
        XCTAssertEqual(segments.count, line.repeats + 1)
        for (pass, segment) in segments.enumerated() {
            let mapping = segment.timeMapping
            XCTAssertFalse(segment.isEmpty)
            XCTAssertEqual(mapping.source.start.seconds * hz, Double(first), accuracy: 0.001)
            XCTAssertEqual(mapping.source.end.seconds * hz, Double(last), accuracy: 0.001)
            XCTAssertEqual(mapping.target.start.seconds * hz, Double(pass * (last - first)), accuracy: 0.001)
            XCTAssertEqual(mapping.target.end.seconds * hz, Double((pass + 1) * (last - first)), accuracy: 0.001)
        }
    }

    func testNewestScrubWinsAcrossLoopBuildAndPause() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Burst.mp4")
        try await WorkspaceDebugFixture.makeVideo(video, frames: 72)
        let p = PlaybackController(file: OpenFile(entry: entry("Burst.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { p.stop() }
        await p.start()
        try await waitUntil(5, "asset") { p.duration > 5 }
        p.play()
        p.setLoop(ABLoop(start: 2, end: 4))
        p.beginScrub()
        for i in 0..<80 { p.scrub(to: Double((i * 37) % 58) / 10, rate: 1) }
        p.scrub(to: 0.75, rate: 0.05)
        p.endScrub()
        p.pause()
        try await waitUntil(4, "final seek adopts a new composition") {
            p.currentItem?.asset is AVComposition && abs((p.playerSeconds ?? -1) - 0.75) < 0.02
        }
        XCTAssertFalse(p.playing)
        XCTAssertEqual(p.seconds, 0.75, accuracy: 0.02)
        p.play()
        try await waitUntil(3, "running from final position") { p.timelinePosition() > 1.1 }
        p.beginScrub()
        p.scrub(to: 2.8, rate: 1)
        p.endScrub()
        p.pause()
        try await waitUntil(3, "paused seek") { abs((p.playerSeconds ?? -1) - 2.8) < 0.02 }
        XCTAssertFalse(p.playing)
        XCTAssertEqual(p.player?.rate, 0)
    }

    func testPausedRepeatLastFrameAndLiveSlider() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Last.mp4")
        try await WorkspaceDebugFixture.makeVideo(video, frames: 36)
        let p = PlaybackController(file: OpenFile(entry: entry("Last.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { p.stop() }
        p.loopsItself = { true }
        await p.start()
        try await waitUntil(5, "asset") { p.duration > 2 }
        p.beginScrub(); p.scrub(to: p.duration, rate: 1); p.endScrub()
        try await waitUntil(3, "last frame") { (p.playerSeconds ?? 0) > p.duration - 0.01 }
        XCTAssertFalse(p.playing)
        p.play()
        let slider = PrecisionSlider()
        slider.sample = p.timelinePosition
        slider.setPosition(seconds: p.duration, duration: p.duration, rate: p.timelineRate)
        try await waitUntil(3, "first pass restarted") { p.timelinePosition() > 0.2 && p.timelinePosition() < 1.5 }
        slider.glide()
        XCTAssertEqual(slider.value * p.duration, p.playerSeconds ?? -1, accuracy: 0.05)
        slider.setPosition(seconds: 0, duration: p.duration, rate: p.timelineRate)
        XCTAssertEqual(slider.value * p.duration, p.playerSeconds ?? -1, accuracy: 0.05, "redraw ignores stale view time")
        p.pause()
        XCTAssertEqual(p.seconds, p.playerSeconds ?? -1, accuracy: 0.05)
    }

    /// The picture is the frame the clock says: every frame of the video carries its own number
    /// in its colour, read back from what the player shows — during an A–B loop that took over
    /// behind playback, and after seeks in an item that repeats itself.
    func testPictureMatchesTheClockInLoopsAndAfterSeeks() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        // The fixture's frame n is a flat colour with red 80 + 3·n (56 frames: 4.7 s at 12 fps).
        let video = root.appendingPathComponent("Numbered.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 56)
        // The colours as the decoder gives them back (encoding shifts them a little): frame by frame.
        let reference = try await decodedReds(video)
        XCTAssertEqual(reference.count, 56)
        let playback = PlaybackController(file: OpenFile(entry: entry("Numbered.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        var repeating = false
        playback.loopsItself = { repeating }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(10, "ready") { playback.duration > 0 }
        playback.go(to: 1); playback.toggleLoop(); playback.play()
        try await waitUntil(5, "past B") { playback.seconds >= 3.1 }
        playback.toggleLoop()
        try await waitUntil(3, "back at A") { (playback.playerSeconds ?? 9) < (playback.loop?.end ?? 0) - 0.3 }
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(170))
            try await assertShownFrame(playback, reference: reference, label: "A–B loop")
        }
        playback.clearLoop(); repeating = true; playback.syncLoop(); playback.pause()
        for target in [3.2, 4.1, 0.6, 3.7] {
            playback.go(to: target)
            try await waitUntil(3, "seek to \(target)") { abs((playback.playerSeconds ?? -9) - target) < 0.05 }
            try await assertShownFrame(playback, reference: reference, label: "repeating, paused at \(target)")
        }
    }

    /// The frame shown now against the frame the player's place is in (two frames of slack).
    private func assertShownFrame(_ playback: PlaybackController, reference: [Int], label: String) async throws {
        let player = try XCTUnwrap(playback.player), item = try XCTUnwrap(player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output); defer { item.remove(output) }
        // Paused, nothing new is drawn for a new output: drawn again where it is.
        if player.rate == 0 { _ = await player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) }
        var buffer: CVPixelBuffer?
        let deadline = Date().addingTimeInterval(2)
        var media = 0.0
        while buffer == nil, Date() < deadline {
            let time = player.currentTime()
            media = playback.playerSeconds ?? 0
            buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
            if buffer == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let frame = try XCTUnwrap(buffer, label + ": no picture")
        CVPixelBufferLockBaseAddress(frame, .readOnly); defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(frame), middle = CVPixelBufferGetHeight(frame) / 2 * row + CVPixelBufferGetWidth(frame) / 2 * 4
        let red = Int(base[middle + 2])
        let shown = reference.indices.min { abs(reference[$0] - red) < abs(reference[$1] - red) } ?? -1, expected = Int(media * 12)
        XCTAssertLessThanOrEqual(abs(shown - expected), 2, "\(label): shows frame \(shown), the clock says \(expected)")
    }

    /// Every frame's red, decoded from the file itself.
    private func decodedReds(_ url: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output); XCTAssertTrue(reader.startReading())
        var reds: [Int] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(frame)?.assumingMemoryBound(to: UInt8.self) {
                reds.append(Int(base[CVPixelBufferGetHeight(frame) / 2 * CVPixelBufferGetBytesPerRow(frame) + CVPixelBufferGetWidth(frame) / 2 * 4 + 2]))
            }
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        }
        return reds
    }

    /// A two-second clip that repeats plays at once (its loop's timeline is short enough to open
    /// right away), and a full-size timeline opens quickly too (built ahead while another plays).
    func testShortRepeatingClipStartsAtOnce() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Short.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 24)
        var state = PreviewWorkspace(); state.wasPlaying = true
        let playback = PlaybackController(file: OpenFile(entry: entry("Short.mp4"), url: video), state: state, vault: unusedVault(root))
        defer { playback.stop() }
        playback.loopsItself = { true }
        playback.setGlobalMute(true)
        let begun = Date()
        await playback.start()
        try await waitUntil(3, "moving picture") { (playback.playerSeconds ?? 0) > 0.2 }
        let opened = Date().timeIntervalSince(begun)
        print("SHORT_LOOP_START seconds=\(opened)")
        XCTAssertLessThan(opened, 2.5)
        // A full-size timeline, as built ahead of a turn.
        let asset = AVURLAsset(url: video)
        let line = try XCTUnwrap(LoopTimeline(start: 0, end: 2))
        let built = Date()
        let composition = try await LoopComposer.make(asset: asset, timeline: line, audio: nil, legible: nil)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: composition))
        try await waitUntil(5, "full timeline ready") { player.currentItem?.status == .readyToPlay }
        print("FULL_LOOP_OPEN repeats=\(line.repeats) seconds=\(Date().timeIntervalSince(built))")
        player.replaceCurrentItem(with: nil)
    }

    /// The clock follows the player after every kind of seek: with only A set, after a scrub,
    /// after jumps, and after a seek that cannot land where asked.
    func testClockFollowsAfterSeeksWithALoopStartSet() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Follow.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 120)
        let playback = PlaybackController(file: OpenFile(entry: entry("Follow.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(10, "ready") { playback.duration > 0 }
        playback.go(to: 1); playback.toggleLoop(); XCTAssertNil(playback.loop?.end)
        playback.play()
        playback.beginScrub(); playback.scrub(to: 4, rate: 1); playback.scrub(to: 5, rate: 1); playback.endScrub()
        try await waitUntil(3, "follows after a scrub") { playback.seconds > 5.4 }
        playback.jump(-3)
        try await waitUntil(3, "follows after a jump") { playback.seconds > 2.4 && playback.seconds < 4.5 }
        let before = playback.seconds
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertGreaterThan(playback.seconds, before + 0.3, "still moving")
        playback.toggleLoop()
        let end = try XCTUnwrap(playback.loop?.end)
        try await waitUntil(3, "loop set behind playback goes back to A") { playback.seconds < 1.8 }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertLessThanOrEqual(playback.seconds, end + 0.35); XCTAssertTrue(playback.playing)
    }

    // MARK: Editor (B-85, F-102)

    func testEditorPreviewShowsTheEditedTimelineAndSize() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("Edit.mp4"); try await WorkspaceDebugFixture.makeVideo(video, frames: 72)
        let playback = PlaybackController(file: OpenFile(entry: entry("Edit.mp4"), url: video), state: paused(), vault: unusedVault(root))
        defer { playback.stop() }
        await playback.start()
        try await waitUntil(10, "ready") { playback.duration > 0 }
        let preview = EditorPreview(playback: playback)
        defer { preview.stop() }
        var edits = VideoEdits(); edits.trimStart = 1; edits.trimEnd = 5; edits.speed = 2; edits.quarterTurns = 1; edits.cropWidth = 0.5
        await preview.open()
        preview.update(edits)
        try await waitUntil(10, "composition built") { preview.player?.currentItem?.videoComposition != nil }
        XCTAssertEqual(preview.duration, playback.duration, accuracy: 0.01, "times are the recording's own")
        XCTAssertEqual(preview.span.start, 1, accuracy: 0.01); XCTAssertEqual(preview.span.end, 5, accuracy: 0.01)
        preview.drag(to: 3.5); preview.release(at: 4)
        XCTAssertEqual(preview.clock.seconds, 4, accuracy: 0.01)
        try await waitUntil(5, "the exact picture") { abs((preview.player?.currentTime().seconds ?? 0) - 4) < 0.05 }
        let size = try XCTUnwrap(preview.player?.currentItem?.videoComposition?.renderSize)
        // 96×64 turned a quarter: 64×96, then half the width: 32×96.
        XCTAssertEqual(size.width, 32); XCTAssertEqual(size.height, 96)
        XCTAssertTrue(preview.canCompare)
        XCTAssertNil(preview.original, "the default edited-only view must not reserve an unused decoder")
        preview.setComparing(true)
        let reference = try XCTUnwrap(preview.original)
        XCTAssertTrue(reference.isMuted); XCTAssertNotNil(reference.currentItem)
        preview.setComparing(true); XCTAssertTrue(preview.original === reference)
        preview.setComparing(false)
        XCTAssertNil(preview.original); XCTAssertNil(reference.currentItem, "the hidden comparison releases its decoder")
        preview.stop(); preview.setComparing(true)
        XCTAssertNil(preview.original, "a late view callback cannot reopen a stopped preview")
        XCTAssertFalse(edits.visualIdentity)
        XCTAssertEqual(playback.edits, VideoEdits(), "the pane's own edits are untouched until the editor changes them")
    }

    func testOutputSizeForEveryRotationAndCrop() {
        let upright = CGSize(width: 1920, height: 1080)
        for turns in 0..<4 {
            for crop in [1.0, 0.5, 0.1] {
                var edits = VideoEdits(); edits.quarterTurns = turns; edits.cropWidth = crop; edits.cropHeight = crop
                let size = VideoRendering.outputSize(upright: upright, edits: edits, maxSide: 3840)
                let base = turns % 2 == 0 ? upright : CGSize(width: 1080, height: 1920)
                XCTAssertEqual(size.width, floor(base.width * crop / 2) * 2); XCTAssertEqual(size.height, floor(base.height * crop / 2) * 2)
                XCTAssertEqual(Int(size.width) % 2, 0); XCTAssertEqual(Int(size.height) % 2, 0)
            }
        }
        var edits = VideoEdits(); edits.quarterTurns = 1
        let fitted = VideoRendering.outputSize(upright: CGSize(width: 7680, height: 4320), edits: edits, maxSide: 1280)
        XCTAssertEqual(max(fitted.width, fitted.height), 1280)
    }

    // MARK: Workspace

    func testSyncedWindowsSeekPauseAndChangeSpeedTogether() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll() }
        let path = "Projects/Linked.mp4"
        try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(path), frames: 240)
        let video = ExplorerEntry(id: path, name: "Linked.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: path)
        model.present(try await model.open(video))
        try await openPicture(model, video)
        let main = try XCTUnwrap(stage.mainItem), picture = try XCTUnwrap(stage.items.values.first { $0.id != main.id })
        try await waitUntil(12, "windows ready") { stage.items.values.allSatisfy { ($0.playback?.duration ?? 0) > 0 } }
        let first = try XCTUnwrap(main.playback), second = try XCTUnwrap(picture.playback)
        stage.pauseAll(); first.go(to: 2); second.go(to: 7)
        try await waitUntil(5, "offset set") { abs(second.seconds - 7) < 0.2 && abs(first.seconds - 2) < 0.2 }
        stage.setSync(picture.id, true); stage.setSync(main.id, true); XCTAssertEqual(stage.synced, [main.id, picture.id])
        first.go(to: 5)
        try await waitUntil(5, "linked seek keeps the 5 s offset") { abs((second.playerSeconds ?? 0) - 10) < 0.25 }
        first.setRate(1.5); XCTAssertEqual(second.rate, 1.5)
        first.play(); XCTAssertTrue(second.playing)
        first.pause(); XCTAssertFalse(second.playing)
        stage.setSync(picture.id, false); first.go(to: 1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(second.seconds, 9, "unsynced windows move alone")
    }

    func testSleepTimerAtEndOfItemPausesInsteadOfAdvancing() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let stage = model.stage
        defer { stage.closeAll() }
        var entries: [ExplorerEntry] = []
        for name in ["One.mp4", "Two.mp4"] {
            let path = "Projects/" + name
            try await WorkspaceDebugFixture.makeVideo(try model.publicStore.fileURL(path), frames: 12)
            entries.append(ExplorerEntry(id: path, name: name, kind: .video, size: 0, modified: .distantPast, publicPath: path))
        }
        model.present(try await model.open(entries[0]), queue: entries)
        stage.setSleep(.endOfItem)
        let playback = try XCTUnwrap(stage.mainItem?.playback); playback.setGlobalMute(true)
        try await waitUntil(10, "ready") { playback.duration > 0 }
        playback.play()
        try await waitUntil(8, "first item ended") { stage.sleep == nil }
        XCTAssertEqual(stage.mainItem?.file.entry.name, "One.mp4", "the queue did not advance")
        XCTAssertFalse(stage.mainItem?.playback?.playing ?? true)
    }

    // MARK: Helpers

    private func assertSeeks(_ file: OpenFile, label: String, streamed: Bool, random: inout SeededRandom) async throws {
        let playback = PlaybackController(file: file, state: paused(), vault: unusedVault(scratch()))
        defer { playback.stop() }
        playback.setGlobalMute(true)
        await playback.start()
        try await waitUntil(15, label + " ready") { playback.player?.currentItem?.status == .readyToPlay && playback.duration > 0 }
        XCTAssertEqual(playback.streamed, streamed, label); XCTAssertFalse(playback.usingVLC, label)
        let player = try XCTUnwrap(playback.player), item = try XCTUnwrap(player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        for index in 0..<10 {
            let target = Double(random.next() % 1000) / 1000 * max(0.1, playback.duration - 0.3)
            playback.go(to: target)
            try await waitUntil(5, "\(label) seek \(index) to \(target)") { abs(player.currentTime().seconds - target) < 0.3 && item.status == .readyToPlay }
            XCTAssertFalse(playback.playing)
            var buffer: CVPixelBuffer?
            let deadline = Date().addingTimeInterval(3)
            while buffer == nil, Date() < deadline {
                buffer = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil)
                if buffer == nil { try await Task.sleep(for: .milliseconds(40)) }
            }
            let frame = try XCTUnwrap(buffer, "\(label): no frame after seek \(index)")
            XCTAssertGreaterThan(brightness(frame), 8, "\(label): black frame after seek \(index) to \(target)")
        }
    }

    private func brightness(_ buffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        var total = 0.0, count = 0.0
        for y in Swift.stride(from: 0, to: height, by: max(1, height / 16)) {
            for x in Swift.stride(from: 0, to: width, by: max(1, width / 16)) {
                let pixel = base.advanced(by: y * stride + x * 4).assumingMemoryBound(to: UInt8.self)
                total += (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / 3; count += 1
            }
        }
        return count > 0 ? total / count : 0
    }

    private func download(_ path: String, to url: URL) async throws {
        let (data, response) = try await URLSession.shared.data(from: URL(string: fixtures + path)!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, path)
        try data.write(to: url)
    }
    private func scratch() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Playback-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func unusedVault(_ root: URL) -> VaultStore { VaultStore(root: root.appendingPathComponent("unused-vault"), keys: MemoryDeviceKeyStore()) }
    private func entry(_ name: String) -> ExplorerEntry { ExplorerEntry(id: name, name: name, kind: FileKind(extension: (name as NSString).pathExtension) == .audio ? .audio : .video, size: 0, modified: .distantPast) }
    private func paused() -> PreviewWorkspace { var state = PreviewWorkspace(); state.wasPlaying = false; return state }
    private func waitUntil(_ seconds: Double, _ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + what); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
    /// Opens `entry` as a picture and checks that the stage took it.
    private func openPicture(_ model: AppModel, _ entry: ExplorerEntry, file: StaticString = #filePath, line: UInt = #line) async throws {
        let opened = try await model.open(entry)
        XCTAssertTrue(model.stage.open(opened, asPicture: true), "picture opened", file: file, line: line)
    }
}

struct SeededRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
