import CryptoKit
import UIKit
import WebKit
import XCTest
import FileManagerCore
@testable import FileManager

/// A real scratch library and its production BrowserModel → DownloadCenter wiring, not an extractor mock.
@MainActor final class NativeDownloadBench {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model: AppModel
    private var window: UIWindow?
    private weak var previousKeyWindow: UIWindow?
    let prior = DownloadSettings.load()
    var browser: BrowserModel { model.browser }
    var center: DownloadCenter { model.downloads }

    init() {
        model = AppModel.testing(root)
        center.change { $0 = DownloadSettings(); $0.askBefore = false; $0.organizeByKind = false; $0.retries = false }
        // Real browsing happens in a foreground scene. A detached WKWebView can legitimately pause
        // DOM scanning/timers; do not turn that simulator harness artifact into a site failure.
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }) else {
            XCTFail("No active simulator UIWindowScene to host the web view"); return
        }
        previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene), controller = UIViewController()
        controller.view = browser.currentView
        window.rootViewController = controller; window.makeKeyAndVisible(); window.layoutIfNeeded()
        self.window = window
        browser.visitWindow = { [weak window] in window }
    }
    static func requireLive() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8765/native-interop/live-enabled")!)
        request.timeoutInterval = 3; request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let reply = try? await session.data(for: request)
        try XCTSkipUnless(reply?.0 == Data("1".utf8), "Live publisher checks require explicitly selecting this class on the GitHub bench")
    }
    func close() {
        browser.suspend()
        window?.isHidden = true
        previousKeyWindow?.makeKey()
        center.suspend()
        prior.save()
        try? FileManager.default.removeItem(at: root)
    }
    func discover(_ page: URL, timeout: TimeInterval = 30, until: ([MediaLink]) -> Bool) async throws -> [MediaLink] {
        browser.navigate(page.absoluteString)
        let view = browser.currentView
        // UIKit ordinarily attaches the selected tab, including if navigation created a replacement.
        if let window, view.window !== window { window.rootViewController?.view = view; window.layoutIfNeeded() }
        let deadline = Date().addingTimeInterval(timeout)
        var openedPanel = false
        repeat {
            // BrowserView's actual Detected Media entry calls scanMedia once when the menu opens.
            if !openedPanel, view.url != nil, !view.isLoading {
                openedPanel = true; browser.scanMedia()
            }
            let links = browser.discovered[browser.selectedTab] ?? []
            if until(links) { return links }
            try await Task.sleep(for: .milliseconds(120))
        } while Date() < deadline
        let links = browser.discovered[browser.selectedTab] ?? []
        // Diagnose publisher/renderer/bridge differences without dumping a document or URL queries.
        let script = """
            JSON.stringify({ready:document.readyState,visible:document.visibilityState,
            bridge:typeof window[\(BundledScript.literal(BrowserMediaScript.tools))]?.scan,
            videos:document.querySelectorAll('video').length,sources:document.querySelectorAll('source[src]').length,
            download:document.querySelectorAll('a[download]').length,webm:document.querySelectorAll('a[href*=".webm"]').length,
            enclosure:document.querySelectorAll('link[rel~="enclosure"]').length,frames:document.querySelectorAll('iframe').length})
            """
        let details = (try? await view.evaluateJavaScript(script)) as? String ?? "DOM unavailable"
        let final = (view.url?.host ?? "-") + (view.url?.path ?? "-")
        XCTFail("No requested media from \(page.host ?? "") at \(page.path); final=\(final) mounted=\(view.window != nil) panelScan=\(openedPanel) \(details); saw \(links.map { $0.url.lastPathComponent })")
        return links
    }
    func outputURL(limit: Int, timeout: TimeInterval = 55) async throws -> URL {
        try await center.settle(timeout: timeout)
        let item = try XCTUnwrap(center.items.first)
        XCTAssertEqual(item.state, .completed, "Downloader state: \(item.state), detail: \(item.detail ?? "-")")
        let folder = root.appendingPathComponent("Public/Downloads")
        let out = folder.appendingPathComponent(item.name)
        let size = try XCTUnwrap(out.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        guard size > 0 && size <= limit else {
            XCTFail("Expected 1...\(limit) published bytes; got \(size)")
            throw CocoaError(.fileReadCorruptFile)
        }
        return out
    }
    func output(limit: Int, timeout: TimeInterval = 55) async throws -> (URL, Data) {
        let url = try await outputURL(limit: limit, timeout: timeout)
        return (url, try Data(contentsOf: url))
    }
}

@MainActor final class NativeDownloadInteropTests: XCTestCase {
    private let base = URL(string: "http://127.0.0.1:8765/native-interop/")!
    // SHA256 of Tests/Fixtures/Streams/webm/video.webm (ffmpeg test pattern, explicitly no audio).
    private let expected = "1bec4d7633b7f1053c40e357be198ed4c5b7598cbd598268a22b8510d9b281df"

    func testDownloadFilenameTypedEnclosureLateDeclarationAndRepeatedUppercaseParameter() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let names: Set<String> = ["offered", "enclosed", "late", "opaque"]
        let links = try await bench.discover(base.appendingPathComponent("hints")) {
            names.isSubset(of: Set($0.map { $0.url.lastPathComponent }))
        }
        XCTAssertFalse(links.contains { $0.url.lastPathComponent == "not-media" })
        let explicit = try XCTUnwrap(links.first { $0.url.lastPathComponent == "offered" })
        XCTAssertEqual(explicit.kind, .video)
        bench.browser.downloadMedia(explicit, ask: false)
        let (file, data) = try await bench.output(limit: 100_000)
        XCTAssertEqual(file.pathExtension, "webm")
        XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), expected)
    }
    func testPageDiscoveryPublishesOpaqueVideoUnderItsRealFormatAndPageTitle() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let page = base.appendingPathComponent("player")
        XCTAssertEqual(bench.browser.downloadPages([PageVideoLink(url: page, title: "A.1 exhibit", picture: nil, duration: nil)]), 1)
        let (file, data) = try await bench.output(limit: 100_000)
        XCTAssertEqual(file.lastPathComponent, "A.1 exhibit.webm")
        XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), expected)
    }
    func testOpaqueAttachmentResolvesAndHTTP404DoesNotBecomeAPlayableSource() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        func visit(_ name: String) -> PageVisit {
            PageVisit(page: base.appendingPathComponent(name), session: bench.browser.selectedSession, privately: false)
        }
        let found = try await PageVisitor.read(visit("attachment"), in: bench.browser)
        XCTAssertEqual(found.media.first?.url.lastPathComponent, "attachment")
        XCTAssertEqual(found.media.first?.kind, .video)
        do {
            _ = try await PageVisitor.read(visit("missing.webm"), in: bench.browser)
            XCTFail("A 404 video response must be an error, not a discovered video")
        } catch let error as HTTPStatusError { XCTAssertEqual(error.status, 404) }
        let html = try XCTUnwrap(HTTPURLResponse(url: base.appendingPathComponent("page.webm"), statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"text/html"]))
        XCTAssertEqual(BrowserModel.responseMediaKind(html), .other)
        XCTAssertTrue(bench.center.items.isEmpty)
    }
    func testContainerNamingDistinguishesUserTitleFromMediaFormat() {
        XCTAssertEqual(DownloadPolicy.pageMediaName("Film 2.1", served: "get.php", mime: nil), "Film 2.1")
        XCTAssertEqual(DownloadPolicy.pageMediaName("Film 2.1", served: "clip.mp4", mime: "application/octet-stream", container: "webm"), "Film 2.1.webm")
        XCTAssertEqual(DownloadPolicy.pageMediaName("Talk", served: "id", mime: "audio/mp4", container: "mp4"), "Talk.m4a")
        XCTAssertEqual(DownloadPolicy.pageMediaName("Title", served: "real.ogv", mime: "application/octet-stream", container: "ogg"), "Title.ogv")
    }
}

/// On the reserved Mac: 'units FileManagerTests/NativeDownloadLiveTests'. A normal suite does not use the internet.
@MainActor final class NativeDownloadLiveTests: XCTestCase {
    private func hashBlob(_ data: Data) -> String {
        // Compare to GitHub's independently published git-blob identity, not a checksum of a second download.
        var hash = Insecure.SHA1(); hash.update(data: Data("blob \(data.count)\0".utf8)); hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func record(_ label: String, _ output: (URL, Data)) {
        print("Native download | \(label) | \(output.0.lastPathComponent) | \(output.1.count) bytes | SHA256 \(SHA256.hash(data: output.1).map { String(format: "%02x", $0) }.joined())")
    }
    func testMDNFlowerVideoFromActualHTMLSourcePicker() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        let page = URL(string: "https://interactive-examples.mdn.mozilla.net/pages/tabbed/video.html")!
        let files = try await bench.discover(page, timeout: 45) { $0.contains { $0.url.lastPathComponent == "flower.webm" } }
        let link = try XCTUnwrap(files.first { $0.url.lastPathComponent == "flower.webm" })
        bench.browser.downloadMedia(link, ask: false)
        let out = try await bench.output(limit: 2_000_000)
        record("MDN CC0 flower source", out)
        XCTAssertEqual(BrowserMediaKind.containerExtension(out.1), "webm")
        XCTAssertEqual(hashBlob(out.1), "5b8edf7d8384c057dfb13627073288cebfb54d74")
    }
    func testWPTTinySyntheticMovieFromPastedURL() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        bench.browser.downloadLink("https://wpt.live/media/2x2-green.mp4", mediaOnly: true)
        let out = try await bench.output(limit: 20_000)
        record("WPT 2×2 green", out)
        XCTAssertEqual(BrowserMediaKind.containerExtension(out.1), "mp4")
        XCTAssertEqual(hashBlob(out.1), "157361c2ddc97fc1179006ab1dfa9639fe14950f")
    }
    func testNASALunarRoverFromWikimediaFileDescription() async throws {
        try await NativeDownloadBench.requireLive()
        let bench = NativeDownloadBench(); defer { bench.close() }
        let page = URL(string: "https://commons.wikimedia.org/wiki/File:Apollo16GrandPrix.webm")!
        func original(_ link: MediaLink) -> Bool {
            link.url.host?.lowercased() == "upload.wikimedia.org" && link.url.lastPathComponent == "Apollo16GrandPrix.webm" && !link.url.path.contains("/transcoded/")
        }
        let links = try await bench.discover(page, timeout: 45) { $0.contains(where: original) }
        let chosen = try XCTUnwrap(links.first(where: original))
        bench.browser.downloadMedia(chosen, ask: false)
        let out = try await bench.output(limit: 2_100_000)
        record("Wikimedia NASA lunar rover original", out)
        XCTAssertTrue((1_600_000...1_900_000).contains(out.1.count), "Publisher lists 1.68 MB")
        XCTAssertEqual(BrowserMediaKind.containerExtension(out.1), "webm")
        if let size = chosen.size { XCTAssertEqual(Int64(out.1.count), size) }
    }
}
