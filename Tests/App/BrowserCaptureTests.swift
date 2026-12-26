import Foundation
import AVFoundation
import UIKit
import XCTest
@testable import FileManager
import FileManagerCore

@MainActor final class BrowserCaptureTests: XCTestCase {
    override func tearDown() { DownloadSettings().save(); super.tearDown() }
    private let fixture = "http://127.0.0.1:8765/browser-media/"

    func testTransportStreamKeepsPicturesAndTimestampsAcrossPESBoundaries() throws {
        let pat: [UInt8] = [0, 0, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xe1, 0, 0, 0, 0, 0]
        let pmt: [UInt8] = [0, 2, 0xb0, 18, 0, 1, 0xc1, 0, 0, 0xe1, 1, 0xf0, 0, 0x1b, 0xe1, 1, 0xf0, 0, 0, 0, 0, 0]
        let start: [UInt8] = [0, 0, 0, 1]
        let delimiter = start + [0x09, 0xf0]
        let sps: [UInt8] = [0x67, 0x42, 0xc0, 0x0a, 0xda, 0x18, 0x9b, 0x01, 0x10, 0, 0, 3, 0, 0x10, 0, 0, 3, 0x01, 0x88, 0xf1, 0x22, 0x6a]
        let pps: [UInt8] = [0x68, 0xce, 0x3c, 0x80]
        let header = delimiter + start + sps + start + pps
        func packet(_ pid: Int, _ continuity: UInt8, _ bytes: [UInt8]) -> [UInt8] {
            let length = 183 - bytes.count
            return [0x47, 0x40 | UInt8(pid >> 8), UInt8(truncatingIfNeeded: pid), 0x30 | continuity, UInt8(length), 0] +
                Array(repeating: 0xff, count: length - 1) + bytes
        }
        func pes(_ frame: Int, _ bytes: [UInt8]) -> [UInt8] {
            let time = frame * 3000
            let stamp = [UInt8(0x21 | (time >> 29) & 0x0e), UInt8(truncatingIfNeeded: time >> 22),
                         UInt8(truncatingIfNeeded: (time >> 14) | 1), UInt8(truncatingIfNeeded: time >> 7),
                         UInt8(truncatingIfNeeded: (time << 1) | 1)]
            return packet(257, UInt8(frame), [0, 0, 1, 0xe0, 0, 0, 0x80, 0x80, 5] + stamp + bytes)
        }
        let pictures = [[UInt8(0x65)] + Array(repeating: UInt8(0x93), count: 60),
                        [0x41, 0x89, 0x92, 0xc1], [0x41, 0x89, 0x94, 0xc2]]
        let transportHeader = packet(0, 0, pat) + packet(256, 0, pmt)
        let expected = pictures.map { Data([0, 0, 0, UInt8($0.count)] + $0) }
        for cut in 1..<pictures[0].count {
            let first = header + start + pictures[0].prefix(cut)
            let second = pictures[0].dropFirst(cut) + delimiter.prefix(cut.isMultiple(of: 2) ? 2 : delimiter.count)
            let third = (cut.isMultiple(of: 2) ? delimiter.dropFirst(2) : []) + start + pictures[1]
            // The PES after a partial delimiter carries the time of the frame that starts in it.
            let bytes = cut.isMultiple(of: 2)
                ? pes(0, first) + pes(1, Array(second)) + pes(1, Array(third)) + pes(2, delimiter + start + pictures[2])
                : pes(0, first) + pes(1, Array(second)) + pes(2, Array(third) + delimiter + start + pictures[2])
            let source = TSSampleSource(DataByteSource(Data(transportHeader + bytes)))
            var actual: [MediaSample] = []
            while let sample = try source.next() { actual.append(sample) }
            XCTAssertEqual(actual.map(\.data), expected, "cut at byte \(cut)")
            XCTAssertEqual(actual.map(\.dts), [0, 3000, 6000], "cut at byte \(cut)")
        }
    }

    func testEmbeddedPlayersDiscoverOpaqueManifestsAndSaveAuthenticatedVideo() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = browser.currentView
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        browser.navigate(fixture + "page")
        try await waitUntil {
            browser.media.contains { $0.kind == .hls && $0.url.lastPathComponent == "opaque-hls" } &&
                browser.media.contains { $0.kind == .dash && $0.url.lastPathComponent == "opaque-dash" } &&
                browser.media.contains { $0.kind == .blob } && browser.media.contains { $0.url.lastPathComponent == "authorize" }
        }
        let clip = try XCTUnwrap(browser.media.first { $0.url.lastPathComponent == "authorize" })
        XCTAssertEqual(clip.page?.lastPathComponent, "player")
        browser.downloadMedia(clip)
        try await waitUntil { center.items.first?.state == .completed }
        XCTAssertEqual(center.items.first?.location, .publicPath("Downloads/signed-video.mp4"))
        let saved = try Data(contentsOf: root.appendingPathComponent("Public/Downloads/signed-video.mp4"))
        let reference = URL(string: "http://127.0.0.1:8765/Streams/reference.mp4")!
        let expected = try await URLSession.shared.data(from: reference).0
        XCTAssertEqual(saved, expected)
        // Page media held in memory (a blob) is saved through WebKit and joins the same list.
        let blob = try XCTUnwrap(browser.media.first { $0.kind == .blob })
        browser.downloadMedia(blob)
        try await waitUntil { center.items.count == 2 && center.items.first?.state == .completed }
        let blobItem = try XCTUnwrap(center.items.first)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads").appendingPathComponent(blobItem.name)), expected)
    }

    func testPackedIframeManifestUsesThePlayersReferrer() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = browser.currentView
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        browser.navigate(fixture + "packed-page")
        try await waitUntil { browser.media.contains { $0.kind == .hls && $0.url.lastPathComponent == "packed.m3u8" } }
        let link = try XCTUnwrap(browser.media.first { $0.url.lastPathComponent == "packed.m3u8" })
        XCTAssertEqual(link.page?.host, "localhost")
        browser.downloadMedia(link)
        try await waitUntil { center.items.first?.state == .completed }
        let item = try XCTUnwrap(center.items.first)
        let movie = root.appendingPathComponent("Public/Downloads").appendingPathComponent(item.name)
        let duration = try await AVURLAsset(url: movie).load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.3)
    }

    func testStreamsRequestedByAWorkerAreFound() async throws {
        let (browser, _, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = browser.currentView
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        browser.navigate(fixture + "worker-page")
        try await waitUntil { browser.media.contains { $0.kind == .hls && $0.url.lastPathComponent == "worker-stream" } }
    }

    /// A fixed download must not masquerade as a complete movie. Keep the record for a
    /// refreshed link and ensure not even a partially published MP4 appears in Documents.
    func testFixedMovieWithMissingSegmentStaysResumableAndUnpublished() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: fixture + "gap.m3u8"))
        let id = try XCTUnwrap(browser.startDownload(url, page: nil, tab: nil, title: "Gap", kind: .stream))
        try await center.settle(timeout: 40)
        let item = try XCTUnwrap(center.item(id))
        // The other parts still arrive: it is this part that is gone, not the link.
        XCTAssertTrue(item.state.isFailure, "\(item.state)"); XCTAssertTrue(item.missingParts)
        XCTAssertNil(item.location)
        XCTAssertTrue(center.hasResumableRecord(id))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Public/Downloads").path), [])
    }

    /// Live recording, unlike fixed VOD, may salvage segments that outlast its server's window.
    func testALostSegmentDoesNotLoseTheVideo() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: fixture + "live-gap.m3u8?run=\(UUID())"))
        let id = try XCTUnwrap(browser.startDownload(url, page: nil, tab: nil, title: "Gap", kind: .stream, record: true))
        try await center.settle(timeout: 40)
        let item = try XCTUnwrap(center.item(id))
        guard item.state == .completed else { return XCTFail("Live recording ended in \(item.state): \(item.detail ?? "no note")") }
        XCTAssertEqual(item.detail?.contains("1 part was missing"), true, item.detail ?? "no note")
        guard case .publicPath(let path)? = item.location else { return XCTFail("Recording has no published location") }
        let asset = AVURLAsset(url: root.appendingPathComponent("Public").appendingPathComponent(path))
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.3, "Exactly the two surviving two-second segments must play")
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertFalse(tracks.isEmpty)
    }

    func testRefusedSignedManifestRefreshesFromThePlayerPage() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let rejected = try XCTUnwrap(URL(string: fixture + "packed.m3u8?token=expired"))
        let page = try XCTUnwrap(URL(string: "http://localhost:8765/browser-media/packed-player"))
        let request = StreamChoiceRequest(url: rejected, page: page, title: "Fresh stream", session: browser.selectedSession)
        let found = try await browser.inspectStream(request)
        XCTAssertEqual(URLComponents(url: found.source, resolvingAgainstBaseURL: false)?.query, "token=signed")
        let id = try XCTUnwrap(browser.startDownload(rejected, page: page, tab: nil, title: "Fresh stream", kind: .stream))
        try await waitUntil { center.item(id)?.state == .completed }
        let item = try XCTUnwrap(center.item(id))
        let movie = root.appendingPathComponent("Public/Downloads").appendingPathComponent(item.name)
        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.3)
    }

    /// A link the page turns into a download: a host that sends byte ranges is handed to the
    /// download engine (several connections, resumable); one that does not keeps WebKit's own
    /// transfer, so a single-use link is never requested twice. Both arrive byte-exact.
    func testPageDownloadsGoToTheEngineOnlyWhenItCanResume() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view = browser.currentView
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let size = 2 * 1_048_576 + 9
        let rangedKey = UUID().uuidString, singleKey = UUID().uuidString
        let ranged = "http://127.0.0.1:8765/dl/file?key=\(rangedKey)&size=\(size)&seed=41&name=ranged.bin"
        browser.navigate(ranged)
        try await waitUntil { center.items.contains { $0.name == "ranged.bin" && $0.state == .completed } }
        // The engine ran it: its row keeps the address (WebKit's rows have none to refresh).
        XCTAssertEqual(center.items.first { $0.name == "ranged.bin" }?.source?.absoluteString, ranged)
        let single = "http://127.0.0.1:8765/dl/file?key=\(singleKey)&size=\(size)&seed=42&ranges=0&name=once.bin"
        browser.navigate(single)
        try await waitUntil { center.items.contains { $0.name == "once.bin" && $0.state == .completed } }
        for (name, seed) in [("ranged.bin", 41), ("once.bin", 42)] {
            let saved = try Data(contentsOf: root.appendingPathComponent("Public/Downloads/\(name)"))
            let expected = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8765/dl/file?key=check\(seed)&size=\(size)&seed=\(seed)")!).0
            XCTAssertEqual(saved, expected, name)
        }
        // The resumable host was asked again by the engine; the single-use one exactly once (WebKit).
        func requests(_ key: String) async throws -> Int {
            Int(String(decoding: try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8765/dl/requests?key=\(key)")!).0, as: UTF8.self)) ?? -1
        }
        let rangedRequests = try await requests(rangedKey), singleRequests = try await requests(singleKey)
        XCTAssertGreaterThanOrEqual(rangedRequests, 2)
        XCTAssertEqual(singleRequests, 1)
        XCTAssertEqual(center.items.filter { $0.name == "once.bin" }.count, 1)
    }

    /// Addresses without an extension that turn out to be manifests are saved as one MP4 each; a
    /// server that answers with another part of the file is refused rather than saved broken.
    func testPastedOpaqueURLsBecomeMP4sAndAFragmentIsRefused() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        let hls = try XCTUnwrap(browser.startDownload(URL(string: fixture + "opaque-hls")!, page: nil, tab: nil))
        try await waitUntil { center.item(hls)?.state == .completed }
        let movie = root.appendingPathComponent("Public/Downloads/opaque-hls.mp4")
        let duration = try await AVURLAsset(url: movie).load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.3)
        // The same address again is another copy, with a number (the owner's rule of 24 December); right after the
        // first tap it would be the same tap.
        try await Task.sleep(for: .seconds(center.doubleTap + 0.1))
        let copy = try XCTUnwrap(browser.startDownload(URL(string: fixture + "opaque-hls")!, page: nil, tab: nil))
        XCTAssertNotEqual(copy, hls)
        try await waitUntil { center.item(copy)?.state == .completed }
        XCTAssertEqual(center.item(copy)?.location, .publicPath("Downloads/opaque-hls (1).mp4"))
        let dash = try XCTUnwrap(browser.startDownload(URL(string: fixture + "opaque-dash")!, page: nil, tab: nil))
        try await waitUntil { center.item(dash)?.state == .completed }
        // A stream with picture qualities is named with the one saved.
        XCTAssertEqual(center.item(dash)?.location, .publicPath("Downloads/opaque-dash (64p).mp4"))
        let tracks = try await AVURLAsset(url: root.appendingPathComponent("Public/Downloads/opaque-dash (64p).mp4")).load(.tracks)
        XCTAssertEqual(tracks.count, 2)
        let partial = try XCTUnwrap(browser.startDownload(URL(string: fixture + "fragment")!, page: nil, tab: nil))
        try await waitUntil { if case .failed = center.item(partial)?.state { return true }; return false }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Public/Downloads").path).sorted(), ["opaque-dash (64p).mp4", "opaque-hls (1).mp4", "opaque-hls.mp4"])
    }

    func testPreparedStreamKeepsOptionsOriginAndProfileAcrossQualityPicker() async throws {
        let (browser, center, root) = try makeBrowser()
        defer { try? FileManager.default.removeItem(at: root) }
        center.change { $0.askQuality = true }
        center.admissionsSuspended = true
        let model = AddDownloadsModel(center: center), original = URL(string: fixture + "worker-stream")!
        model.text = original.absoluteString; model.name = "First name"; model.destination = .publicFolder("My folder")
        model.begin = .held; model.priority = .high; model.connections = 3; model.speedLimit = 150000
        model.agent = "FixtureBrowser/1"; model.afterwards = .open; model.headers = "X-Fixture-Tag: owner"
        await model.look(session: browser.selectedSession, userAgent: nil)
        XCTAssertEqual(model.looks[original], .stream)
        let deferred = model.start(privately: false, session: browser.selectedSession, userAgent: nil, page: nil)
        let prepared = try XCTUnwrap(deferred.first)
        XCTAssertTrue(center.records.isEmpty)
        let selected = StreamSelection(video: "fixture", audio: ["audio"])
        // A redirected option is not the source URL to which the person's headers were given.
        var picker = StreamChoiceRequest(url: URL(string: "https://cdn.example.invalid/final.m3u8")!, page: nil, title: "Second name",
                                         session: browser.selectedSession, userAgent: prepared.userAgent, prepared: prepared)
        XCTAssertTrue(browser.startStream(picker, selection: selected, destination: nil))
        let row = try XCTUnwrap(center.records.values.first)
        XCTAssertEqual(row.source, original); XCTAssertEqual(row.destination, .publicFolder("My folder"))
        XCTAssertEqual(row.session, browser.selectedSession); XCTAssertEqual(row.userAgent, "FixtureBrowser/1")
        XCTAssertEqual(row.title, "Second name"); XCTAssertEqual(row.name, "Second name"); XCTAssertTrue(row.paused)
        XCTAssertEqual(row.priority, .high); XCTAssertEqual(row.speedLimit, 150000); XCTAssertEqual(row.connections, 3)
        XCTAssertEqual(row.afterwards, .open); XCTAssertEqual(row.selection, selected); XCTAssertEqual(row.secrets?.headersOrigin, original)
        picker.session = UUID()
        XCTAssertFalse(browser.startStream(picker, selection: selected, destination: nil))
        XCTAssertEqual(center.records.count, 1)
        XCTAssertEqual(center.item(row.id)?.connectionChoice, 3)
        center.setConnections(7, for: row.id); center.setAfterwards(.nothing, for: row.id)
        XCTAssertEqual(center.item(row.id)?.connectionChoice, 7); XCTAssertEqual(center.item(row.id)?.afterwards, DownloadAfterwards.nothing)
        center.remove(row.id)
    }

    private func makeBrowser() throws -> (BrowserModel, DownloadCenter, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Public/Downloads"), withIntermediateDirectories: true)
        // A scratch snapshot and a small list: never the app's own Browser.json or a full list compile.
        let browser = BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root))
        let center = DownloadCenter.testing(root)
        center.change { $0.askQuality = false }
        browser.downloads = center
        center.cookies = { [weak browser] session in await browser?.cookies(for: session) ?? [] }
        center.webFallback = { [weak browser] request, session, media in browser?.startWebKitDownload(request, session: session, media: media) ?? false }
        retained.append(center)
        return (browser, center, root)
    }
    private var retained: [DownloadCenter] = []

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(40)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertTrue(ready(), "Browser operation did not complete before the deadline")
    }
}
