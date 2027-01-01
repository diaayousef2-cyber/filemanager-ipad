import AVFoundation
import CryptoKit
import Foundation
import XCTest
import FileManagerCore
@testable import FileManager

/// The real Download Center: its queue, HTTP implementation, native stream engine,
/// output validation, receipts and relaunch. Only loopback synthetic fixture endpoints.
@MainActor final class ComprehensiveTransferDownloadTests: XCTestCase {
    private let server = "http://127.0.0.1:8765"

    private func direct(size: Int, seed: Int, name: String, extra: String = "") -> URL {
        URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=\(seed)&name=\(name)\(extra)")!
    }

    /// Independent oracle for the documented deterministic /dl/file transfer at any byte position.
    private func expected(_ size: Int, seed: Int) -> Data {
        var bytes = Data(capacity: size)
        for block in 0..<((size + 4095) / 4096) {
            let digest = Data(SHA256.hash(data: Data("\(seed):\(block)".utf8)))
            let n = min(4096, size - bytes.count)
            for _ in 0..<(n / digest.count) { bytes.append(digest) }
            bytes.append(digest.prefix(n % digest.count))
        }
        return bytes
    }

    private func saved(_ center: DownloadCenter, _ id: UUID, _ root: URL,
                       file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        let item = try XCTUnwrap(center.item(id), file: file, line: line)
        XCTAssertEqual(item.state, .completed, "\(item.name): \(item.state) \(item.detail ?? "")", file: file, line: line)
        guard case .publicPath(let relative)? = item.location else {
            XCTFail("A completed download must have a published path", file: file, line: line)
            throw CocoaError(.fileNoSuchFile)
        }
        return root.appendingPathComponent("Public").appendingPathComponent(relative)
    }

    private func sandbox(_ perform: @MainActor (DownloadCenter, URL) async throws -> Void) async throws {
        let prior = DownloadSettings.load(), root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let center = DownloadCenter.testing(root)
        center.change { $0.activeDownloads = 3; $0.connections = 3; $0.retries = false; $0.notifyWhenDone = false }
        defer { center.suspend(); prior.save(); try? FileManager.default.removeItem(at: root) }
        try await perform(center, root)
    }

    func testOfflineBatchDuplicatePlusInvalidEntryCreatesOnlyTwoPausedRowsThenPublishesInIndependentFiles() async throws {
        try await sandbox { center, root in
            let a = direct(size: 4095, seed: 301, name: "same.bin")
            let b = direct(size: 4097, seed: 302, name: "same.bin")
            let ra = DownloadRequest(url: a, paused: true), rb = DownloadRequest(url: b, paused: true)
            let bad = DownloadRequest(url: URL(fileURLWithPath: "/invalid-for-download"), paused: true)
            let ids = center.enqueue([ra, bad, rb, ra, rb])
            XCTAssertEqual(ids.count, 2)
            guard ids.count == 2 else { return }
            XCTAssertEqual(Set(center.items.map(\.id)), Set(ids))
            XCTAssertTrue(center.items.allSatisfy { $0.state == .paused && $0.received == 0 })
            XCTAssertNotNil(center.notice)
            center.resume(ids)
            try await center.settle()
            let one = try saved(center, ids[0], root), two = try saved(center, ids[1], root)
            XCTAssertNotEqual(one, two)
            XCTAssertEqual(try Data(contentsOf: one), expected(4095, seed: 301))
            XCTAssertEqual(try Data(contentsOf: two), expected(4097, seed: 302))
        }
    }

    func testThreeDownloadsCrossTheTransferBlockBoundaryWithoutReplacingAnExistingSameNamedFile() async throws {
        try await sandbox { center, root in
            let folder = root.appendingPathComponent("Public/Downloads")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let preexisting = folder.appendingPathComponent("holiday.bin"), original = Data([0, 9, 0xff])
            try original.write(to: preexisting)
            let sizes = [1_048_575, 1_048_576, 1_048_577]
            let ids = try sizes.enumerated().map { i, size in
                try XCTUnwrap(center.enqueue(.init(url: direct(size: size, seed: 77 + i, name: "holiday.bin"))))
            }
            try await center.settle(timeout: 75)
            var locations = Set<URL>()
            for (i, id) in ids.enumerated() {
                let url = try saved(center, id, root)
                XCTAssertTrue(locations.insert(url).inserted)
                XCTAssertNotEqual(url, preexisting)
                XCTAssertEqual(try Data(contentsOf: url), expected(sizes[i], seed: 77 + i))
            }
            XCTAssertEqual(try Data(contentsOf: preexisting), original)
            center.clearFinished(privately: false)
            XCTAssertTrue(center.items.isEmpty)
            for url in locations { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        }
    }

    func testEditOnePausedJobCancelAnotherResumeAfterRelaunchKeepsUserNameAndOnlyChosenPayload() async throws {
        try await sandbox { center, root in
            let a = DownloadRequest(url: direct(size: 16383, seed: 11, name: "server-name.bin"), paused: true)
            let b = DownloadRequest(url: direct(size: 16384, seed: 12, name: "cancelled.bin"), paused: true)
            let ids = center.enqueue([a, b])
            guard ids.count == 2 else { return XCTFail("Both distinct jobs should be enqueued") }
            let chosen = "دفتر-旅程 📁.bin"
            center.rename(ids[0], to: chosen)
            center.setConnections(2, for: ids[0])
            center.setSpeedLimit(1_000_000, for: ids[0])
            let initialSave = await center.writer.flush()
            XCTAssertTrue(initialSave.isEmpty)
            let cancelledPath = center.writer.folder(ids[1])
            XCTAssertTrue(FileManager.default.fileExists(atPath: cancelledPath.path))
            center.remove(ids[1])
            try await center.settle()
            // A queued public removal completes asynchronously. Wait for its durable disposition
            // before simulating an ordinary clean relaunch; absence from the first UI is not enough.
            let limit = Date().addingTimeInterval(8)
            while FileManager.default.fileExists(atPath: cancelledPath.path), Date() < limit {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledPath.path))
            center.suspend()
            let again = DownloadCenter.testing(root)
            defer { again.suspend() }
            let deadline = Date().addingTimeInterval(10)
            while again.item(ids[0]) == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
            let held = try XCTUnwrap(again.item(ids[0]))
            XCTAssertEqual(held.state, .paused)
            XCTAssertEqual(held.name, chosen)
            XCTAssertEqual(held.connectionChoice, 2)
            XCTAssertEqual(held.speedLimit, 1_000_000)
            XCTAssertNil(again.item(ids[1]))
            again.resume(ids[0])
            try await again.settle()
            let output = try saved(again, ids[0], root)
            XCTAssertEqual(output.lastPathComponent, chosen)
            XCTAssertEqual(try Data(contentsOf: output), expected(16383, seed: 11))
            let siblings = try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path)
            XCTAssertFalse(siblings.contains("cancelled.bin"))
            XCTAssertFalse(siblings.contains("server-name.bin"))
        }
    }

    func testMissingJobCannotBlockGoodNeighbourOrPublishErrorDocumentAndExplicitRetryKeepsOneRow() async throws {
        try await sandbox { center, root in
            let missing = DownloadRequest(url: URL(string: "\(server)/missing/\(UUID()).bin")!)
            let failed = try XCTUnwrap(center.enqueue(missing))
            let good = try XCTUnwrap(center.enqueue(.init(url: direct(size: 65, seed: 8, name: "still-fine.bin"))))
            try await center.settle(timeout: 50)
            XCTAssertEqual(center.item(failed)?.state, .expired)
            XCTAssertNil(center.item(failed)?.location)
            let out = try saved(center, good, root)
            XCTAssertEqual(try Data(contentsOf: out), expected(65, seed: 8))
            center.resume(failed)
            try await center.settle(timeout: 50)
            XCTAssertEqual(center.item(failed)?.state, .expired)
            XCTAssertNil(center.item(failed)?.location)
            XCTAssertEqual(Set(center.items.map(\.id)), [good, failed])
            let names = try FileManager.default.contentsOfDirectory(atPath: out.deletingLastPathComponent().path)
            XCTAssertEqual(names.filter { !$0.hasPrefix(".") }, ["still-fine.bin"])
        }
    }

    func testIndependentHLSAndDASHJobsStartedTogetherBothSaveAPlayableEnding() async throws {
        try await sandbox { center, root in
            // Both generated from testsrc2 and a steady synthetic tone, with different packaging.
            let streams = [("fmp4/index.m3u8", "HLS"), ("dash/manifest.mpd", "DASH")]
            let ids = try streams.map { path, name in
                let url = URL(string: "\(server)/Streams/a10/\(path)")!
                return try XCTUnwrap(center.enqueue(.init(url: url, title: name, kind: .stream, mediaIntent: true)))
            }
            try await center.settle(timeout: 95)
            var paths = Set<URL>()
            for id in ids {
                let output = try saved(center, id, root)
                XCTAssertTrue(paths.insert(output).inserted, "Each transfer must own its own file")
                let asset = AVURLAsset(url: output)
                let duration = try await asset.load(.duration).seconds
                XCTAssertEqual(duration, 4, accuracy: 0.18)
                let video = try await asset.loadTracks(withMediaType: .video), audio = try await asset.loadTracks(withMediaType: .audio)
                XCTAssertEqual(video.count, 1)
                XCTAssertEqual(audio.count, 1)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
                gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
                let (image, actual) = try await gen.image(at: CMTime(value: 111, timescale: 30))
                XCTAssertEqual(actual.seconds, 3.7, accuracy: 0.06)
                XCTAssertEqual(image.width, 160)
                XCTAssertEqual(image.height, 90)
            }
        }
    }
}
