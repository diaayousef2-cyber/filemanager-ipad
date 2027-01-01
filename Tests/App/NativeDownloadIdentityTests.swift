import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

@MainActor final class NativeDownloadIdentityTests: XCTestCase {
    func testTwoIdenticalFrameAddressesOwnIndependentRenditionListsInTheNativePanel() async throws {
        let bench = NativeDownloadBench(); defer { bench.close() }
        let page = URL(string: "http://127.0.0.1:8765/native-interop/players")!
        let links = try await bench.discover(page) {
            $0.filter { $0.url.path == "/native-interop/payload" && $0.height != nil && $0.group != nil }.count >= 4
        }
        let selected = links.filter { $0.url.path == "/native-interop/payload" && $0.height != nil && $0.group != nil }
        XCTAssertEqual(selected.count, 4)
        XCTAssertEqual(Set(selected.compactMap(\.group)).count, 2, "Each player document needs its own list, even with the very same address")
        let groups = PageVideoFiles.grouped(selected.map(\.item))
        XCTAssertEqual(groups.map { $0.files.count }.sorted(), [2,2])
        var ladders = Set<String>()
        for group in groups {
            let peers = Set(group.files.compactMap {
                URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "peer" }?.value
            })
            XCTAssertEqual(peers.count, 1, "One quality menu must represent one video")
            ladders.insert(group.files.compactMap(\.height).sorted().map { String($0) }.joined(separator: ","))
        }
        XCTAssertEqual(ladders, Set(["360,720","480,1080"]))
    }

    func testAutomaticPageRefreshPreservesPartialInsteadOfAdoptingDifferentQuerySelectedVideo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root), question = URL(string: "https://fixture.example/watch")!
        let old = URL(string: "https://cdn.example/get?id=original&token=old")!
        let wrong = URL(string: "https://cdn.example/get?id=other&token=new")!
        let renewed = URL(string: "https://cdn.example/get?token=new&id=original")!
        var record = DownloadRecord(id: UUID(), source: old, kind: .file, name: "original.webm")
        record.lookup = question
        var checkpoint = FileCheckpoint(url: old, name: record.name)
        checkpoint.sequential = 12; record.file = checkpoint
        let id = record.id
        center.pageReader = { _ in var found = PageFindings(); found.media = [PageMediaItem(url: wrong, kind: .video, height: 1080)]; return found }
        do {
            try await center.findOnPage(&record, id: id, cookies: [])
            XCTFail("The first new video on the page cannot take over an existing download's bytes")
        } catch let error as FileChanged { XCTAssertTrue(error.relinked) }
        XCTAssertEqual(record.source, old); XCTAssertEqual(record.file?.url, old); XCTAssertEqual(record.file?.saved, 12)
        let replacement = await center.presentAddress(record, stream: false)
        XCTAssertNil(replacement)
        center.pageReader = { _ in var found = PageFindings(); found.media = [PageMediaItem(url: wrong, kind: .video, height: 1080), PageMediaItem(url: renewed, kind: .video)]; return found }
        try await center.findOnPage(&record, id: id, cookies: [])
        XCTAssertEqual(record.source, renewed); XCTAssertEqual(record.file?.url, renewed); XCTAssertEqual(record.file?.saved, 12)
    }

    func testExpiredPartialStreamFindsItsOwnRenewedPlaylistInsteadOfAnEarlierEqualRankedOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        let base = "http://127.0.0.1:8765/Streams/clear/index.m3u8?"
        let old = URL(string: base + "asset=film&token=old")!, wrong = URL(string: base + "asset=ad&token=new")!
        let renewed = URL(string: base + "asset=film&token=new")!
        var record = DownloadRecord(id: UUID(), source: old, kind: .stream, name: "movie")
        record.lookup = URL(string: "http://127.0.0.1:8765/native-interop/players")!
        record.stream = StreamProgress(tracks: 1); record.stream?.tracks[0].appended = 1
        let id = record.id
        center.pageReader = { _ in var found = PageFindings(); found.media = [PageMediaItem(url: wrong, kind: .hls)]; return found }
        do { try await center.findOnPage(&record, id: id, cookies: []); XCTFail("A different query-selected stream cannot take over a retained segment") }
        catch let error as FileChanged { XCTAssertTrue(error.relinked) }
        XCTAssertEqual(record.source, old); XCTAssertEqual(record.stream?.tracks.first?.appended, 1)
        // Both candidates point at the same local clear fixture behind different query IDs;
        // both would have the same rank and pass format/shape inspection.
        center.pageReader = { _ in var found = PageFindings(); found.media = [PageMediaItem(url: wrong, kind: .hls), PageMediaItem(url: renewed, kind: .hls)]; return found }
        try await center.findOnPage(&record, id: id, cookies: [])
        XCTAssertEqual(record.source, renewed); XCTAssertEqual(record.stream?.tracks.first?.appended, 1)
    }
}
