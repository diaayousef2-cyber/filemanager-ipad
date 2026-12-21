import XCTest
import Foundation
import UIKit
import VLCKit
import AVFoundation
import CryptoKit
@testable import FileManager
import FileManagerCore

/// The bytes `/dl/file` sends for (size, seed): SHA-256 of "seed:k", repeated, for each 4 KiB chunk k.
private func expectedFile(_ size: Int, seed: Int) -> Data {
    var data = Data(capacity: size)
    var chunk = 0
    while data.count < size {
        let digest = Data(SHA256.hash(data: Data("\(seed):\(chunk)".utf8)))
        for _ in 0..<128 { data.append(digest) }
        chunk += 1
    }
    return data.prefix(size)
}

@MainActor final class DownloadTests: XCTestCase {
    private let server = "http://127.0.0.1:8765"

    override func tearDown() { DownloadSettings().save(); super.tearDown() }

    /// Many connections through a server that cuts connections and is sometimes busy; the file
    /// lands in Downloads/Videos when sorting by kind is on, and nothing is left in Transfers.
    func testFileSurvivesCutConnectionsAndIsSortedByKind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        center.change { $0.organizeByKind = true; $0.connections = 12 }
        let size = 18 * 1_048_576 + 77
        let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=21&chaos=25&busy=9&ctype=video/mp4&name=lesson.mp4")!
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: url)))
        try await center.settle(timeout: 120)
        XCTAssertEqual(center.item(id)?.state, .completed)
        XCTAssertEqual(center.item(id)?.location, .publicPath("Downloads/Videos/lesson.mp4"))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/Videos/lesson.mp4")), expectedFile(size, seed: 21))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("System Resources/Transfers").path)) ?? []
        XCTAssertEqual(leftovers.filter { UUID(uuidString: $0) != nil }, [])
    }

    /// Hosts other download managers cope with: one that forbids range requests (403) and one
    /// that gzips the whole file whatever it is asked. Both arrive whole and byte-exact.
    func testHostsThatForbidRangesOrCompressStillDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        let size = 3 * 1_048_576 + 5
        let strict = try XCTUnwrap(center.enqueue(DownloadRequest(url: URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=24&norange=1&name=strict.bin")!)))
        let packed = try XCTUnwrap(center.enqueue(DownloadRequest(url: URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=25&gzip=1&name=packed.bin")!)))
        try await center.settle(timeout: 120)
        XCTAssertEqual(center.item(strict)?.state, .completed)
        XCTAssertEqual(center.item(packed)?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/strict.bin")), expectedFile(size, seed: 24))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/packed.bin")), expectedFile(size, seed: 25))
    }

    /// A download a page started goes back to WebKit when the server refuses the download engine
    /// (a 403, or a sign-in page instead of the file); its row gives way to WebKit's.
    func testRefusedPageDownloadsGoBackToWebKit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        var handed: [URL] = []
        center.webFallback = { request, _, _ in handed.append(request.url!); return true }
        let refused = URL(string: "\(server)/browser-media/authorize?run=\(UUID())")!
        let page = URL(string: "\(server)/dl/page?run=\(UUID())")!
        let gone = URL(string: "\(server)/missing/\(UUID()).bin")!
        center.enqueue(DownloadRequest(url: refused, webFallback: true))
        center.enqueue(DownloadRequest(url: page, webFallback: true))
        let missing = try XCTUnwrap(center.enqueue(DownloadRequest(url: gone, webFallback: true)))
        try await center.settle(timeout: 60)
        XCTAssertEqual(Set(handed), [refused, page])
        // A file that is gone stays here with its reason (WebKit would only save the error page).
        XCTAssertEqual(center.visible.map(\.id), [missing])
        XCTAssertEqual(center.item(missing)?.state, .expired)
    }

    /// Hosts without byte ranges: a paused download starts over and finishes (the resume check
    /// used to fail it as "too large"), and a host that forbids ranges keeps being asked plainly
    /// after its connections drop.
    func testHostsWithoutRangesResumeByStartingOver() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        let size = 12 * 1_048_576 + 3
        let plain = try XCTUnwrap(center.enqueue(DownloadRequest(url: URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=26&ranges=0&slow=6000000&name=plain.bin")!)))
        let deadline = Date().addingTimeInterval(30)
        while (center.item(plain)?.received ?? 0) < 3 * 1_048_576, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        center.pause(plain)
        try await center.settle()
        XCTAssertEqual(center.item(plain)?.state, .paused)
        center.resume(plain)
        let strict = try XCTUnwrap(center.enqueue(DownloadRequest(url: URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=27&norange=1&drop=2500000&drops=3&name=strict-drops.bin")!)))
        try await center.settle(timeout: 120)
        XCTAssertEqual(center.item(plain)?.state, .completed)
        XCTAssertEqual(center.item(strict)?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/plain.bin")), expectedFile(size, seed: 26))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/strict-drops.bin")), expectedFile(size, seed: 27))
    }

    /// A refreshed link keeps the saved pieces only for the same video: same tracks and pieces of
    /// the same kind and length. Another episode with as many segments starts over.
    func testRefreshedStreamKeepsPiecesOnlyForTheSameVideo() throws {
        func plan(_ durations: [Double]) -> StreamPlan {
            let url = URL(string: "https://cdn.example.test/v.ts")!
            let pieces = durations.enumerated().map { StreamPlanPiece(url: url, range: nil, key: nil, sequence: UInt64($0.offset), isInit: false, region: 0, duration: $0.element) }
            return StreamPlan(format: .hls, source: url, tracks: [StreamTrackPlan(role: .main, pieces: pieces)], keys: [], live: false, duration: nil, quality: nil)
        }
        let saved = plan([10.01, 10.01, 6.506])
        XCTAssertTrue(DownloadCenter.sameMedia(saved, plan([10.01, 10.01, 6.506])))
        XCTAssertFalse(DownloadCenter.sameMedia(saved, plan([10.01, 10.01, 7.2])))
        XCTAssertFalse(DownloadCenter.sameMedia(saved, plan([10.01, 10.01])))
    }

    /// A paused download continues after a relaunch from its saved checkpoint, to the same bytes.
    func testPausedDownloadContinuesAfterRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = 30 * 1_048_576
        let key = UUID().uuidString
        let center = DownloadCenter.testing(root)
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: URL(string: "\(server)/dl/file?key=\(key)&size=\(size)&seed=22&slow=8000000&name=big.bin")!)))
        let deadline = Date().addingTimeInterval(30)
        while (center.item(id)?.received ?? 0) < 6 * 1_048_576, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        center.pause(id)
        try await center.settle()
        XCTAssertEqual(center.item(id)?.state, .paused)
        let saved = center.item(id)?.received ?? 0
        XCTAssertGreaterThan(saved, 0)
        // Records are written in order off the main actor; a relaunch reads what reached the disk.
        await center.writer.flush()
        // A new app session reads the record; resuming finishes the file without starting over.
        let relaunched = DownloadCenter.testing(root)
        let loaded = Date().addingTimeInterval(10)
        while relaunched.item(id) == nil, Date() < loaded { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(relaunched.item(id)?.state, .paused)
        relaunched.resume(id)
        try await relaunched.settle(timeout: 120)
        XCTAssertEqual(relaunched.item(id)?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/big.bin")), expectedFile(size, seed: 22))
    }

    /// A master playlist with two qualities, separate audio and subtitles, served with expiring
    /// tokens and segments disguised as pictures: one MP4 (best quality, sound) with subtitles beside it.
    func testStreamWithQualitiesAudioAndSubtitlesBecomesOneMP4() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        center.change { $0.subtitles = .all }
        let url = URL(string: "\(server)/dl/stream/master/master.m3u8?run=\(UUID())&expire=2&disguise=1")!
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: url, title: "Harbour: Episode 1", kind: .stream)))
        try await center.settle(timeout: 120)
        let item = try XCTUnwrap(center.item(id))
        XCTAssertEqual(item.state, .completed, "\(item.state)")
        XCTAssertEqual(item.location, .publicPath("Downloads/Harbour Episode 1 (90p).mp4"))
        let movie = root.appendingPathComponent("Public/Downloads/Harbour Episode 1 (90p).mp4")
        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.25)
        let video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1); XCTAssertEqual(audio.count, 1)
        let size = try await video[0].load(.naturalSize)
        XCTAssertEqual(size.height, 90)
        let subtitles = try String(contentsOf: root.appendingPathComponent("Public/Downloads/Harbour Episode 1 (90p).en.vtt"), encoding: .utf8)
        XCTAssertTrue(subtitles.contains("Line 0") && subtitles.contains("Line 1"))
    }

    /// Downloads made while the private library is open stay in it: encrypted while unfinished,
    /// stopped and sealed at lock, continued after unlocking, saved in its Downloads folder.
    func testPrivateDownloadsStayInsideTheLibraryThroughALock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root)
        await model.start()
        try await model.openTestVault()
        // Rate is per connection; several connections can finish before the
        // first UI progress callback. Make the interruption deterministic.
        model.downloads.change { $0.connections = 1; $0.activeDownloads = 1 }
        let browser = try XCTUnwrap(model.privateBrowser)
        XCTAssertTrue(browser.privateLibrary)
        let size = 24 * 1_048_576
        let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=23&slow=2000000&name=secret-video.mp4&ctype=video/mp4")!
        let id = try XCTUnwrap(browser.startDownload(url, page: nil, tab: nil, mediaIntent: true))
        XCTAssertEqual(model.downloads.item(id)?.isPrivate, true)
        let deadline = Date().addingTimeInterval(30)
        while (model.downloads.item(id)?.received ?? 0) < 5 * 1_048_576, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let interrupted = try XCTUnwrap(model.downloads.item(id))
        XCTAssertTrue(interrupted.state.active, "The fixture must be in flight before locking")
        XCTAssertGreaterThanOrEqual(interrupted.received, 5 * 1_048_576)
        model.lock()
        await model.pendingLock?.value
        XCTAssertNil(model.downloads.item(id))
        XCTAssertNil(model.privateBrowser)
        // Nothing public: no record, no data, no file; the encrypted part holds no plain bytes.
        let transfers = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("System Resources/Transfers").path)) ?? []
        XCTAssertTrue(transfers.allSatisfy { UUID(uuidString: $0) == nil })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/secret-video.mp4").path))
        let incoming = root.appendingPathComponent("Private/Incoming")
        let names = try FileManager.default.contentsOfDirectory(atPath: incoming.path)
        XCTAssertTrue(names.contains { $0.hasSuffix(".state") } && names.contains { $0.hasSuffix(".dat") })
        let part = try Data(contentsOf: incoming.appendingPathComponent(try XCTUnwrap(names.first { $0.hasSuffix(".dat") })))
        XCTAssertNil(part.range(of: expectedFile(4096, seed: 23)))
        try await model.openTestVault()
        try await model.downloads.settle(timeout: 120)
        let item = try XCTUnwrap(model.downloads.item(id))
        XCTAssertEqual(item.state, .completed)
        guard case .vaultItem(let saved)? = item.location else { return XCTFail("Not saved in the private library") }
        let file = try await model.vault.item(saved)
        let parent = try await model.vault.item(try XCTUnwrap(file.parent))
        XCTAssertEqual(parent.name, "Downloads")
        let reader = try await model.vault.reader(for: saved)
        XCTAssertEqual(try reader.all(limit: 64 * 1_048_576), expectedFile(size, seed: 23))
        await model.vault.release(reader)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: incoming.path).count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/secret-video.mp4").path))
        // Download Again stays in the private library.
        model.downloads.downloadAgain(id)
        let again = try XCTUnwrap(model.downloads.items.first { $0.id != id && $0.source == url })
        XCTAssertTrue(again.isPrivate)
        model.downloads.remove(again.id)
        model.lock()
        await model.pendingLock?.value
    }

    func testGlobalMuteDoesNotChangeExportSoundPreference() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel.testing(root); await model.start()
        defer { model.muteAllMedia = false; model.stage.closeAll(); try? FileManager.default.removeItem(at: root) }
        model.muteAllMedia = true
        let fixtureSession = URLSession(configuration: .ephemeral); defer { fixtureSession.invalidateAndCancel() }
        let (data, response) = try await fixtureSession.data(from: URL(string: "http://127.0.0.1:8765/Streams/reference.mp4")!)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1_048_576 else { throw FMError.invalidData }
        let url = try model.publicStore.fileURL("Projects/muted.mp4"); try data.write(to: url)
        let entry = ExplorerEntry(id: "Projects/muted.mp4", name: "muted.mp4", kind: .video, size: 0, modified: .distantPast, publicPath: "Projects/muted.mp4")
        model.present(try await model.open(entry))
        let playback = try XCTUnwrap(model.stage.mainItem?.playback)
        let deadline = Date().addingTimeInterval(10)
        while playback.player == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(playback.player?.isMuted == true); XCTAssertFalse(playback.edits.muted)
        model.muteAllMedia = false; XCTAssertTrue(playback.player?.isMuted == false)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        let interrupted = Date().addingTimeInterval(3)
        while playback.playing, Date() < interrupted { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(playback.playing)
        playback.pause() // An explicit user pause cancels interruption auto-resume.
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue, AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        try await Task.sleep(for: .milliseconds(150)); XCTAssertFalse(playback.playing)
    }
}
