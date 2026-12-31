import AVFoundation
import CryptoKit
import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// Ordinary controls on active (not merely queued) downloads, bulk paste and caption sidecars.
@MainActor final class ComprehensiveTransferQueueTests: XCTestCase {
    private let host = "http://127.0.0.1:8765"

    private func check(_ run: @MainActor (DownloadCenter, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Queue-" + UUID().uuidString)
        let prior = DownloadSettings.load()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let center = DownloadCenter.testing(root)
        center.change { $0.connections = 1; $0.retries = false; $0.notifyWhenDone = false }
        defer { center.suspend(); prior.save(); try? FileManager.default.removeItem(at: root) }
        try await run(center, root)
    }

    private func waitForData(_ id: UUID, center: DownloadCenter, size: Int64) async throws {
        let end = Date().addingTimeInterval(25)
        while Date() < end {
            if let item = center.item(id), item.state.active && item.received > 0 && item.received < size { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Never saw a positive, incomplete active transfer before invoking its control")
        throw CocoaError(.fileReadUnknown)
    }

    func testCancelAfterActualProgressLeavesNoPartialFileAfterRelaunchAndKeepsCompletedNeighbour() async throws {
        try await check { center, root in
            let size: Int64 = 12_000_013
            let slow = URL(string: "\(host)/dl/file?size=\(size)&seed=55&slow=1600000&key=\(UUID())&name=discard.bin")!
            let small = URL(string: "\(host)/dl/file?size=23&seed=56&key=\(UUID())&name=retain.bin")!
            let discard = try XCTUnwrap(center.enqueue(.init(url: slow))), keep = try XCTUnwrap(center.enqueue(.init(url: small)))
            try await waitForData(discard, center: center, size: size)
            center.remove(discard)
            try await center.settle(timeout: 45)
            XCTAssertNil(center.item(discard))
            XCTAssertEqual(center.item(keep)?.state, .completed)
            let staged = center.writer.folder(discard), until = Date().addingTimeInterval(12)
            while FileManager.default.fileExists(atPath: staged.path), Date() < until { try await Task.sleep(for: .milliseconds(40)) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
            center.suspend()
            let reopened = DownloadCenter.testing(root)
            defer { reopened.suspend() }
            let deadline = Date().addingTimeInterval(10)
            while reopened.item(keep) == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(40)) }
            XCTAssertNil(reopened.item(discard)); XCTAssertEqual(reopened.item(keep)?.state, .completed)
            let dest = root.appendingPathComponent("Public/Downloads")
            let filenames = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { !$0.hasPrefix(".") }
            XCTAssertEqual(filenames, ["retain.bin"])
            let prefix = Data(SHA256.hash(data: Data("56:0".utf8))).prefix(23)
            XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("retain.bin")), Data(prefix))
        }
    }

    func testChangingConnectionCountDuringTransferDoesNotRestartAsANewJobOrDropChunkBoundaryBytes() async throws {
        try await check { center, root in
            let total = 7_340_039, seed = 24
            let url = URL(string: "\(host)/dl/file?size=\(total)&seed=\(seed)&slow=1700000&key=\(UUID())&name=adjusted.bin")!
            let id = try XCTUnwrap(center.enqueue(.init(url: url)))
            try await waitForData(id, center: center, size: Int64(total))
            center.setConnections(3, for: id); center.setConnections(3, for: id)
            try await center.settle(timeout: 65)
            XCTAssertEqual(center.items.map(\.id), [id]); XCTAssertEqual(center.item(id)?.state, .completed)
            let output = root.appendingPathComponent("Public/Downloads/adjusted.bin")
            let data = try Data(contentsOf: output, options: .mappedIfSafe)
            XCTAssertEqual(data.count, total)
            guard data.count == total else { return }
            // Check the synthetic server's bytes independently at both sides of every 4-KiB
            // chunk boundary, not just the advertised byte count or the last bytes of the file.
            for begin in stride(from: 0, to: total, by: 4096) {
                let digest = Array(SHA256.hash(data: Data("\(seed):\(begin / 4096)".utf8)))
                let last = min(begin + 4095, total - 1)
                XCTAssertEqual(data[begin], digest[0], "offset \(begin)")
                XCTAssertEqual(data[last], digest[(last - begin) % digest.count], "offset \(last)")
            }
        }
    }

    func testAddLinksHeldBatchHonoursOneDeselectedItemAndKeepsOtherChoicesWhenThirdLinkIsAdded() async throws {
        try await check { center, _ in
            let model = AddDownloadsModel(center: center)
            let a = URL(string: "\(host)/first.bin")!, b = URL(string: "\(host)/second.bin")!, c = URL(string: "\(host)/third.bin")!
            model.text = [a, b, a].map(\.absoluteString).joined(separator: "\n")
            XCTAssertEqual(model.selected, [a, b])
            model.chosen.remove(b)
            model.text += "\n" + c.absoluteString
            XCTAssertEqual(model.selected, [a, c])
            model.begin = .held; model.priority = .high; model.speedLimit = 82_000; model.connections = 2
            let waitingForQuality = model.start(privately: false, session: nil, userAgent: nil, page: nil)
            XCTAssertTrue(waitingForQuality.isEmpty)
            let rows = center.items
            XCTAssertEqual(Set(rows.compactMap(\.source)), Set([a, c]))
            XCTAssertEqual(rows.count, 2)
            XCTAssertTrue(rows.allSatisfy { $0.state == .paused && $0.priority == .high && $0.speedLimit == 82_000 && $0.connectionChoice == 2 })
            XCTAssertTrue(center.running.isEmpty)
            let flush = await center.writer.flush()
            XCTAssertTrue(flush.isEmpty)
        }
    }

    func testSavingHLSWithCaptionsBesideMovieKeepsOrderedCuesAndDoesNotEmbedDuplicateTextTrack() async throws {
        try await check { center, root in
            center.change { $0.subtitles = .all; $0.subtitlePlace = .beside }
            let manifest = URL(string: "\(host)/Streams/a10/master/master.m3u8")!
            let id = try XCTUnwrap(center.enqueue(.init(url: manifest, title: "Caption fixture", kind: .stream, mediaIntent: true)))
            try await center.settle(timeout: 80)
            let item = try XCTUnwrap(center.item(id))
            XCTAssertEqual(item.state, .completed)
            guard case .publicPath(let location)? = item.location else { return XCTFail("Movie never published") }
            let movie = root.appendingPathComponent("Public").appendingPathComponent(location)
            let files = try FileManager.default.contentsOfDirectory(at: movie.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            let sidecars = files.filter { $0.pathExtension.lowercased() == "vtt" }
            XCTAssertEqual(sidecars.count, 1)
            let vtt = try String(contentsOf: XCTUnwrap(sidecars.first), encoding: .utf8)
            XCTAssertTrue(vtt.hasPrefix("WEBVTT"))
            let first = try XCTUnwrap(vtt.range(of: "Line 0")), second = try XCTUnwrap(vtt.range(of: "Line 1"))
            XCTAssertLessThan(first.upperBound, second.lowerBound)
            XCTAssertEqual(vtt.components(separatedBy: "-->").count - 1, 2)
            let asset = AVURLAsset(url: movie), duration = try await asset.load(.duration).seconds
            XCTAssertEqual(duration, 4, accuracy: 0.25)
            let audio = try await asset.loadTracks(withMediaType: .audio), video = try await asset.loadTracks(withMediaType: .video)
            XCTAssertEqual(audio.count, 1); XCTAssertEqual(video.count, 1)
            let embedded = try await asset.loadMediaSelectionGroup(for: .legible)
            XCTAssertTrue(embedded?.options.isEmpty ?? true)
        }
    }
}
