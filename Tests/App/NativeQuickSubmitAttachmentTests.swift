import CryptoKit
import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// The download address bar's real BrowserModel route. Every response is loopback,
/// never a remote website or a mocked page reader; the media fixture is silent test bars.
@MainActor final class NativeQuickSubmitAttachmentTests: XCTestCase {
    private let server = "http://127.0.0.1:8765"

    private func attachment(key: String, name: String, size: Int = 4097, seed: Int = 71, mime: String? = nil) -> URL {
        var address = URLComponents(string: server + "/dl/file")!
        address.queryItems = [
            .init(name: "key", value: key), .init(name: "name", value: name),
            .init(name: "size", value: String(size)), .init(name: "seed", value: String(seed))
        ]
        if let mime { address.queryItems?.append(.init(name: "ctype", value: mime)) }
        return address.url!
    }

    private func bytes(size: Int, seed: Int) -> Data {
        var data = Data(capacity: size)
        for block in 0..<((size + 4095) / 4096) {
            let digest = Data(SHA256.hash(data: Data("\(seed):\(block)".utf8)))
            let n = min(4096, size - data.count)
            for _ in 0..<(n / digest.count) { data.append(digest) }
            data.append(digest.prefix(n % digest.count))
        }
        return data
    }

    /// The fixture counts every GET/HEAD of this particular file, not the counter query.
    private func requests(_ key: String) async throws -> Int {
        let url = URL(string: server + "/dl/requests?key=" + key)!
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(Int(String(decoding: data, as: UTF8.self)))
    }

    private func admitted(_ bench: NativeDownloadBench, _ source: URL) throws -> UUID {
        XCTAssertEqual(bench.center.items.count, 1)
        let item = try XCTUnwrap(bench.center.items.first)
        let record = try XCTUnwrap(bench.center.records[item.id])
        XCTAssertEqual(record.source, source)
        XCTAssertEqual(record.kind, .file)
        XCTAssertEqual(record.classifyTypedPage, true)
        XCTAssertEqual(record.session, bench.browser.selectedSession)
        XCTAssertEqual(record.page, bench.browser.currentPageURL)
        XCTAssertFalse(item.isPrivate)
        XCTAssertNil(record.lookup, "No presumption that a typed extensionless address is a video page")
        return item.id
    }

    private func complete(_ bench: NativeDownloadBench, _ id: UUID, relative: String) async throws -> Data {
        try await bench.center.settle(timeout: 65)
        XCTAssertEqual(bench.center.items.map(\.id), [id], "Classification must preserve the admitted row")
        let item = try XCTUnwrap(bench.center.item(id))
        XCTAssertEqual(item.state, .completed, "Stopped: \(item.name), \(item.detail ?? "-")")
        XCTAssertEqual(item.name, (relative as NSString).lastPathComponent)
        XCTAssertEqual(item.location, .publicPath(relative))
        let file = bench.root.appendingPathComponent("Public").appendingPathComponent(relative)
        let data = try Data(contentsOf: file)
        XCTAssertEqual(item.received, Int64(data.count))
        return data
    }

    func testExtensionlessQuickLinkSavesServerFilenameAndEveryByteWithoutAnExtraProbe() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let key = UUID().uuidString
        let source = attachment(key: key, name: "extensionless-attachment.bin")
        XCTAssertTrue(source.pathExtension.isEmpty)
        bench.browser.downloadLink(source.absoluteString)
        let id = try admitted(bench, source)
        let data = try await complete(bench, id, relative: "Downloads/extensionless-attachment.bin")
        XCTAssertEqual(data, bytes(size: 4097, seed: 71))
        let count = try await requests(key)
        XCTAssertEqual(count, 1, "The actual file response supplied the classification; no preliminary HTTP request")
    }

    func testNamedHTMLContentDispositionDoesNotBecomeAnUnnamedVideoPage() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        // The same deterministic attachment fixture deliberately declares an HTML MIME. Its
        // explicit attachment name remains authoritative; do not interpret MIME alone as a page.
        let key = UUID().uuidString
        let source = attachment(key: key, name: "notes.html", size: 4095, seed: 72, mime: "text/html")
        bench.browser.downloadLink(source.absoluteString)
        let id = try admitted(bench, source)
        let data = try await complete(bench, id, relative: "Downloads/notes.html")
        XCTAssertEqual(data, bytes(size: 4095, seed: 72))
        let count = try await requests(key)
        XCTAssertEqual(count, 1)
    }

    func testExtensionlessGenuineHTMLUsesNativePageReaderAndSavesTheRealVideoInSameRow() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let source = URL(string: server + "/native-interop/player")!
        bench.browser.downloadLink(source.absoluteString)
        let id = try admitted(bench, source)
        // SHA256 of the fixture's actual video-only WebM (same ordinary page route established
        // by NativeDownloadInteropTests); never save the HTML document as its video.
        let data = try await complete(bench, id, relative: "Downloads/Synthetic bars.webm")
        XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                       "1bec4d7633b7f1053c40e357be198ed4c5b7598cbd598268a22b8510d9b281df")
    }

    func testAskBeforeCancelDoesNotFetchAndSaveAsUsesChosenFolderAndName() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        bench.center.change { $0.askBefore = true }
        // Save As normally selects an existing public folder in the picker.
        try await bench.model.publicStore.prepare()
        let destination = try await bench.model.publicStore.createFolder("Review", in: "")
        XCTAssertEqual(destination, "Review")
        let folder = bench.root.appendingPathComponent("Public").appendingPathComponent(destination)
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
        let cancelled = UUID().uuidString, saved = UUID().uuidString
        let first = attachment(key: cancelled, name: "cancelled.bin")
        bench.browser.downloadLink(first.absoluteString)
        let question = try XCTUnwrap(bench.browser.saveQuestion)
        XCTAssertTrue(bench.center.items.isEmpty)
        let beforeCancel = try await requests(cancelled)
        XCTAssertEqual(beforeCancel, 0)
        bench.browser.answerSave(question.id, nil)
        XCTAssertNil(bench.browser.saveQuestion)
        XCTAssertTrue(bench.center.items.isEmpty)
        let afterCancel = try await requests(cancelled)
        XCTAssertEqual(afterCancel, 0)

        let second = attachment(key: saved, name: "server-name.bin", seed: 75)
        bench.browser.downloadLink(second.absoluteString)
        let saveAs = try XCTUnwrap(bench.browser.saveQuestion)
        XCTAssertTrue(bench.center.items.isEmpty)
        let beforeSave = try await requests(saved)
        XCTAssertEqual(beforeSave, 0)
        bench.browser.answerSave(saveAs.id, .init(name: "My copy.bin", destination: .publicFolder(destination)))
        XCTAssertNil(bench.browser.saveQuestion)
        let id = try admitted(bench, second)
        let data = try await complete(bench, id, relative: "Review/My copy.bin")
        XCTAssertEqual(data, bytes(size: 4097, seed: 75))
        let count = try await requests(saved)
        XCTAssertEqual(count, 1)
    }

    func testExplicitHLSAndDASHLinksStillOpenTheirNativeQualityChoice() throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        bench.center.change { $0.askQuality = true }
        for path in ["/Streams/a10/fmp4/index.m3u8", "/Streams/a10/dash/manifest.mpd"] {
            let source = URL(string: server + path)!
            bench.browser.downloadLink(source.absoluteString)
            let choice = try XCTUnwrap(bench.browser.streamRequest)
            XCTAssertEqual(choice.url, source)
            XCTAssertEqual(choice.session, bench.browser.selectedSession)
            XCTAssertFalse(choice.record)
            XCTAssertTrue(bench.center.items.isEmpty)
            bench.browser.streamRequest = nil
        }
    }
}
