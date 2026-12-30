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

/// Holds the first write so a burst of submissions is deterministic, not a
/// benchmark of whether the disk happened to be slower than the caller.
private actor DownloadWriteProbe {
    struct Event: Equatable { let target: RecordWriter.Target; let name: String? }
    let entered: XCTestExpectation
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false, first = true
    private(set) var events: [Event] = []
    private var failuresLeft = 0

    init(_ entered: XCTestExpectation) { self.entered = entered }
    func release() { released = true; gate?.resume(); gate = nil }
    func failNext(_ count: Int) { failuresLeft = count }
    func persist(_ target: RecordWriter.Target, _ data: Data?) async throws {
        if first {
            first = false; entered.fulfill()
            if !released { await withCheckedContinuation { gate = $0 } }
        }
        if failuresLeft > 0 { failuresLeft -= 1; throw DownloadIOFault.injected }
        let name = try data.map { try JSONDecoder().decode(DownloadRecord.self, from: $0).name }
        events.append(Event(target: target, name: name))
    }
}

private enum DownloadIOFault: Error { case injected }
private final class DownloadBlockProbe: BlockStore, @unchecked Sendable {
    enum Fault { case none, lastWrite, synchronize }
    let fault: Fault
    private let lock = NSLock()
    private var syncs = 0
    var synchronizations: Int { lock.withLock { syncs } }
    init(_ fault: Fault) { self.fault = fault }
    func write(block: Int, _ data: Data) throws {
        if fault == .lastWrite, data.count < Int(BlockMap.size) { throw DownloadIOFault.injected }
    }
    func read(block: Int, length: Int) throws -> Data? { nil }
    func synchronize() throws {
        lock.withLock { syncs += 1 }; if fault == .synchronize { throw DownloadIOFault.injected }
    }
    func close() {}
}

private final class DownloadSpoolProbe: TransferSpool, @unchecked Sendable {
    private let lock = NSLock(), fails: Bool
    private var bytes: Int64 = 0
    init(fails: Bool) { self.fails = fails }
    var length: Int64 { lock.withLock { bytes } }
    func append(_ data: Data) throws { lock.withLock { bytes += Int64(data.count) } }
    func commit() throws -> Int64 { if fails { throw DownloadIOFault.injected }; return length }
    func truncate(to length: Int64) throws { lock.withLock { bytes = length } }
    func reader() throws -> MediaByteSource { throw DownloadIOFault.injected }
    func close() {}
}

@MainActor final class DownloadTests: XCTestCase {
    private let server = "http://127.0.0.1:8765"

    func testStartNowOwnsOneAdmissionWithoutCancellingItselfOrChangingPriority() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        center.admissionsSuspended = true; center.change { $0.activeDownloads = 1 }
        var other = DownloadRequest(url: URL(string: "http://127.0.0.1:8765/dl/other")!)
        other.priority = .high
        var chosen = DownloadRequest(url: URL(string: "http://127.0.0.1:8765/dl/chosen")!)
        chosen.priority = .low; chosen.startAt = .distantFuture
        let high = try XCTUnwrap(center.enqueue(other)), low = try XCTUnwrap(center.enqueue(chosen))
        center.admissionsSuspended = false
        center.startNow(low)
        XCTAssertEqual(Set(center.running.keys), Set([low])); XCTAssertFalse(center.requeue.contains(low))
        XCTAssertEqual(center.item(low)?.state, .preparing); XCTAssertEqual(center.records[low]?.priority, .low)
        XCTAssertEqual(center.item(high)?.state, .queued); XCTAssertNil(center.records[low]?.startAt)
        let task = center.running[low]?.task
        center.admissionsSuspended = true; center.remove([high, low])
        await task?.value
        await center.writer.flush()
    }

    func testSummarySaturatesByteCountsAndKeepsExactRepresentableTotals() {
        var one = DownloadItem(id: UUID(), name: "A", state: .downloading)
        one.received = Int64.max; one.total = Int64.max
        var two = DownloadItem(id: UUID(), name: "B", state: .queued)
        two.received = 1; two.total = 2
        let large = DownloadSummary([one, two])
        XCTAssertEqual(large.received, .max); XCTAssertEqual(large.total, Int64.max)
        one.received = 3; one.total = 9_007_199_254_740_993
        let precise = DownloadSummary([one, two])
        XCTAssertEqual(precise.total, 9_007_199_254_740_995); XCTAssertEqual(precise.received, 4)
    }

    func testLiveGrowthUsesRestorableLimitAcrossTracks() throws {
        let max = DownloadPlanJournal.maxPieces
        try StreamTransfer.checkLiveCapacity(existing: max - 2, adding: 2)
        XCTAssertThrowsError(try StreamTransfer.checkLiveCapacity(existing: max - 2, adding: 3))
        XCTAssertThrowsError(try StreamTransfer.checkLiveCapacity(existing: Int.max, adding: 1))
    }

    func testIgnoredRangeDiscardsPrefixAndRequiresExactPartialResponses() throws {
        let url = URL(string: "https://example.test/plain-segment")!
        func response(_ code: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        let prefix: Int64 = 64 << 20, range = (prefix + 3)..<(prefix + 7)
        var window = StreamBodyWindow(requested: range, limit: 4, maximum: 16)
        try window.begin(response(200, ["Content-Length": String(prefix + 20)]))
        let reusable = Data(repeating: 7, count: 1 << 20)
        for _ in 0..<64 {
            XCTAssertTrue(try window.consume(reusable))
            XCTAssertTrue(window.data.isEmpty, "A discarded prefix must not reside in the collector")
        }
        XCTAssertFalse(try window.consume(Data([0, 1, 2, 3, 4, 5, 6, 7, 8])))
        XCTAssertEqual(try window.finish(), Data([3, 4, 5, 6]))
        var partial = StreamBodyWindow(requested: 3..<7, limit: 4, maximum: 16)
        XCTAssertThrowsError(try partial.begin(response(206, [:])))
        XCTAssertThrowsError(try partial.begin(response(206, ["Content-Range": "bytes 2-5/100"])))
        try partial.begin(response(206, ["Content-Range": "bytes 3-6/*", "Content-Length": "4"]))
        XCTAssertTrue(try partial.consume(Data([3, 4])))
        XCTAssertThrowsError(try partial.finish())
        XCTAssertTrue(try partial.consume(Data([5, 6])))
        XCTAssertEqual(try partial.finish(), Data([3, 4, 5, 6]))
        XCTAssertThrowsError(try partial.consume(Data([7])))
        XCTAssertThrowsError(try StreamBodyWindow.range(.init(offset: Int64.max - 1, length: 10)))
        // Part of what was asked for: the rest is asked for next. More than that: the piece is cut out.
        var short = StreamBodyWindow(requested: 3..<7, limit: 4, maximum: 16)
        try short.begin(response(206, ["Content-Range": "bytes 3-4/100", "Content-Length": "2"]))
        _ = try short.consume(Data([3, 4])); XCTAssertEqual(try short.finish(), Data([3, 4])); XCTAssertEqual(short.rest, 5..<7)
        var wide = StreamBodyWindow(requested: 3..<7, limit: 4, maximum: 16)
        try wide.begin(response(206, ["Content-Range": "bytes 0-9/10", "Content-Length": "10"]))
        XCTAssertFalse(try wide.consume(Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]))); XCTAssertEqual(try wide.finish(), Data([3, 4, 5, 6])); XCTAssertNil(wide.rest)
        var unasked = StreamBodyWindow(requested: nil, limit: 4, maximum: 16)
        try unasked.begin(response(206, ["Content-Range": "bytes 0-1/4", "Content-Length": "2"]))
        _ = try unasked.consume(Data([0, 1])); XCTAssertEqual(try unasked.finish(), Data([0, 1])); XCTAssertEqual(unasked.rest, 2..<4)
        var large = StreamBodyWindow(requested: nil, limit: 8, maximum: 24)
        XCTAssertThrowsError(try large.begin(response(200, ["Content-Length": "12"]))) { XCTAssertTrue($0 is StreamBodyNeedsRoom) }
        XCTAssertThrowsError(try large.begin(response(200, ["Content-Length": "25"]))) { XCTAssertEqual($0 as? FMError, .tooLarge) }
    }

    func testOversizedAndLengthlessSegmentsDrainInOrderWithoutStarvingSmallBodies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sizes = [211, 22, 150, 11, 199, 31, 30, 29]
        var tracks: [StreamTrackPlan] = [], expected: [Data] = [], spools: [PlainSpool] = []
        for track in 0..<3 {
            var pieces: [StreamPlanPiece] = [], bytes = Data()
            for (n, count) in sizes.enumerated() {
                let seed = 51 * track + n
                let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(count)&seed=\(seed)&nolength=\(n.isMultiple(of: 2) ? 1 : 0)")!
                pieces.append(.init(url: url, range: nil, key: nil, sequence: UInt64(n), isInit: false, region: 0, duration: 1))
                bytes.append(contentsOf: [0, 0, 0, UInt8(count), 0, 0, 0, 0]); bytes.append(expectedFile(count, seed: seed))
            }
            tracks.append(.init(role: .subtitle, pieces: pieces)); expected.append(bytes)
            spools.append(try PlainSpool(url: root.appendingPathComponent("track-\(track)")))
        }
        defer { spools.forEach { $0.close() } }
        let plan = StreamPlan(format: .files, source: tracks[0].pieces[0].url, tracks: tracks, keys: [], live: false, duration: 8, quality: nil)
        let http = TransferHTTP(identity: .init(cookies: [], context: .init())); defer { http.close() }
        let engine = StreamTransfer(plan: plan, progress: .init(tracks: tracks.count), http: http, spools: spools, connections: 12, recording: nil,
                                    limits: .init(piece: 64, pool: 128, exceptional: 256), refresh: { _, _ in nil }, persist: { _, _ in }, report: { _ in })
        let (_, end) = try await engine.run()
        XCTAssertEqual(end.tracks.map(\.appended), [8, 8, 8])
        for (index, spool) in spools.enumerated() {
            XCTAssertEqual(try spool.reader().read(expected[index].count), expected[index])
        }
    }

    func testFixedDownloadWithMissingSegmentFailsRatherThanPublishingIncompleteMedia() async throws {
        let good = URL(string: "\(server)/dl/file?key=\(UUID())&size=20&seed=91")!
        let missing = URL(string: "\(server)/missing/\(UUID()).vtt")!
        let pieces: [StreamPlanPiece] = [good, missing, good].enumerated().map {
            .init(url: $0.element, range: nil, key: nil, sequence: UInt64($0.offset), isInit: false, region: 0, duration: 1)
        }
        let plan = StreamPlan(format: .files, source: good, tracks: [.init(role: .subtitle, pieces: pieces)], keys: [], live: false, duration: 3, quality: nil)
        let http = TransferHTTP(identity: .init(cookies: [], context: .init())); defer { http.close() }
        let spool = DownloadSpoolProbe(fails: false)
        let engine = StreamTransfer(plan: plan, progress: .init(tracks: 1), http: http, spools: [spool], connections: 1, recording: nil,
                                    refresh: { _, _ in nil }, persist: { _, _ in }, report: { _ in })
        do { _ = try await engine.run(); XCTFail("A fixed download must never complete with a missing segment") }
        catch { XCTAssertTrue(error is StreamPieceMissing, String(describing: error)) }
        XCTAssertEqual(engine.snapshot.1.tracks[0].appended, 1); XCTAssertNil(engine.snapshot.1.missing)
    }

    override func tearDown() { DownloadSettings().save(); super.tearDown() }

    func testCheckpointWriterCoalescesByRealmRetriesFailuresAndHonorsDiscard() async throws {
        let first = expectation(description: "first write entered sink")
        let probe = DownloadWriteProbe(first)
        let writer = RecordWriter(root: URL(fileURLWithPath: "/unused")) { target, data in try await probe.persist(target, data) }
        let id = UUID(), url = URL(string: "https://example.test/file")!
        var item = DownloadRecord(id: id, source: url, kind: .file, name: "initial")
        writer.save(item, privately: false)
        await fulfillment(of: [first], timeout: 5)
        for index in 1...5000 {
            item.name = "public-\(index)"; writer.save(item, privately: false)
            item.name = "private-\(index)"; writer.save(item, privately: true)
        }
        await probe.release()
        let failures = await writer.flush()
        XCTAssertTrue(failures.isEmpty)
        let publicKey = RecordWriter.Target.record(id, privately: false), privateKey = RecordWriter.Target.record(id, privately: true)
        let firstBatch = await probe.events
        XCTAssertEqual(firstBatch, [.init(target: publicKey, name: "initial"), .init(target: publicKey, name: "public-5000"), .init(target: privateKey, name: "private-5000")])
        item.name = "public-5000"; writer.save(item, privately: false)
        await writer.flush()
        let unchanged = await probe.events
        XCTAssertEqual(unchanged, firstBatch, "An unchanged public snapshot must not write again")
        let removed = await writer.discard(id, privately: false)
        XCTAssertTrue(removed)
        await probe.failNext(1)
        writer.save(item, privately: false)
        let retried = await writer.flush()
        XCTAssertTrue(retried.isEmpty)
        let afterRestart = await probe.events
        XCTAssertEqual(Array(afterRestart.suffix(2)), [.init(target: publicKey, name: nil), .init(target: publicKey, name: "public-5000")])
        await probe.failNext(2)
        item.name = "not-durable"; writer.save(item, privately: true)
        let uncommitted = await writer.flush(endingPrivateSession: true)
        XCTAssertEqual(Set(uncommitted.reasons.keys), [privateKey])
        // A failed private record must not be retained and retried in another vault session.
        let nextSession = await writer.flush()
        let final = await probe.events
        XCTAssertTrue(nextSession.isEmpty); XCTAssertEqual(final, afterRestart)
    }

    /// The real direct protocol with a length-less response. Reject a lost final
    /// seven bytes or a failed synchronization; only committed progress may resume.
    func testPlanJournalKeepsProgressTinyReusesPagesAndDetectsDamage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root), writer = center.writer
        let journal = try XCTUnwrap(writer.plans), id = UUID(), url = URL(string: "https://example.test/master.m3u8")!
        var plan = StreamPlan(format: .hls, source: url, tracks: [.init(role: .main, pieces: (0..<7200).map {
            .init(url: url.deletingLastPathComponent().appendingPathComponent("piece-\($0).ts"), range: nil, key: nil,
                  sequence: UInt64($0), isInit: false, region: 0, duration: 2)
        })], keys: [], live: false, duration: 14_400, quality: "720p")
        var record = DownloadRecord(id: id, source: url, kind: .stream, name: "movie")
        record.plan = plan; record.stream = .init(tracks: 1)
        record.headers = ["X-Private-Token": "do-not-persist-me"]
        let dir = writer.folder(id), control = dir.appendingPathComponent("record.json")
        func objects() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.count == 65 })
        }
        writer.save(record, privately: false)
        let firstFailure = await writer.flush(); XCTAssertTrue(firstFailure.isEmpty)
        let originalParts = try objects(), initial = try Data(contentsOf: control)
        XCTAssertEqual(originalParts.count, 30) // 29 pages and one manifest
        XCTAssertLessThan(initial.count, 4096); XCTAssertFalse(String(decoding: initial, as: UTF8.self).contains("do-not-persist-me"))
        let first = try JSONDecoder().decode(DownloadRecord.self, from: initial)
        XCTAssertNil(first.plan); XCTAssertNil(first.headers)
        let reference = try XCTUnwrap(first.planReference)
        let restored = try await journal.load(reference, owner: .init(id: id, session: nil))
        XCTAssertEqual(restored.tracks, plan.tracks)
        for n in 1...4 {
            record.stream?.tracks[0].appended = n * 101
            writer.save(record, privately: false); let failed = await writer.flush(); XCTAssertTrue(failed.isEmpty)
            XCTAssertEqual(try objects(), originalParts); XCTAssertLessThan(try Data(contentsOf: control).count, 4096)
        }
        plan.tracks[0].pieces[7199].url = url.appendingPathComponent("new-tail.ts"); plan.journalRevision = UUID()
        record.plan = plan; writer.save(record, privately: false)
        let revisedFailure = await writer.flush(); XCTAssertTrue(revisedFailure.isEmpty)
        let now = try objects()
        XCTAssertEqual(originalParts.subtracting(now).count, 2); XCTAssertEqual(now.subtracting(originalParts).count, 2)
        let newRecord = try JSONDecoder().decode(DownloadRecord.self, from: Data(contentsOf: control))
        let changed = try XCTUnwrap(newRecord.planReference)
        let target = try XCTUnwrap(now.first { $0.hasPrefix("p") })
        try Data("truncated".utf8).write(to: dir.appendingPathComponent(target))
        do { _ = try await journal.load(changed, owner: .init(id: id, session: nil)); XCTFail("A modified page must not be trusted") }
        catch { XCTAssertEqual(error as? FMError, .invalidData) }
    }

    func testWeakEntityComparesEverySavedBlockBeforeClaimingSparseHoles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = Int(BlockMap.size) * 4, seed = 57, local = root.appendingPathComponent("partial")
        let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=\(seed)&etag=weak")!
        var original = expectedFile(size, seed: seed); original[Int(BlockMap.size) * 2] ^= 0x40
        try original.write(to: local)
        var checkpoint = FileCheckpoint(url: url, name: "partial.bin")
        checkpoint.total = Int64(size); checkpoint.ranges = true; checkpoint.etag = "W/\"same\""
        checkpoint.blocks = BlockMap(total: Int64(size)); checkpoint.blocks?.insert(0); checkpoint.blocks?.insert(2)
        let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext())); defer { http.close() }
        let transfer = FileTransfer(checkpoint: checkpoint, http: http, connections: 8, mediaIntent: false, nameHint: nil,
                                    makeStore: { _ in try PlainBlockStore(url: local) }, persist: { _ in }, progress: { _ in })
        do { _ = try await transfer.run(); XCTFail("A matching first block cannot establish a matching sparse tail") }
        catch { XCTAssertTrue(error is FileChanged, String(describing: error)) }
        XCTAssertEqual(transfer.checkpoint.blocks?.done, 2); XCTAssertFalse(transfer.checkpoint.blocks?.contains(1) ?? true)
        XCTAssertEqual(try Data(contentsOf: local)[Int(BlockMap.size) * 2], original[Int(BlockMap.size) * 2])
    }

    func testResumedBinaryCannotBecomeAnotherKindOfJob() async throws {
        for path in ["/dl/stream/master/master.m3u8", "/dl/file?size=97&seed=17&ctype=text%2Fhtml"] {
            let url = try XCTUnwrap(URL(string: server + path))
            var previous = FileCheckpoint(url: url, name: "kept.bin")
            previous.sequential = BlockMap.size
            let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext())); defer { http.close() }
            let transfer = FileTransfer(checkpoint: previous, http: http, connections: 1, mediaIntent: true, nameHint: nil,
                                        makeStore: { _ in XCTFail("A changed header must not open the partial"); throw FMError.invalidData },
                                        persist: { _ in XCTFail("The replacement cannot rewrite the checkpoint") }, progress: { _ in })
            do { _ = try await transfer.run(); XCTFail("A resumed binary was replaced by a different download") }
            catch { XCTAssertTrue(error is FileChanged, String(describing: error)) }
            XCTAssertEqual(transfer.checkpoint.name, "kept.bin")
            XCTAssertEqual(transfer.checkpoint.sequential, BlockMap.size); XCTAssertNil(transfer.checkpoint.total)
        }
    }

    func testUnknownLengthEOFAndSyncFailuresCannotCompleteATruncatedDownload() async throws {
        for fault in [DownloadBlockProbe.Fault.lastWrite, .synchronize, .none] {
            let size = Int(BlockMap.size) + 7, store = DownloadBlockProbe(fault)
            let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=31&nolength=1")!
            let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext(page: nil, userAgent: nil)))
            defer { http.close() }
            let transfer = FileTransfer(checkpoint: FileCheckpoint(url: url, name: "sample.bin"), http: http, connections: 1,
                                        mediaIntent: false, nameHint: nil, checkpointInterval: .seconds(3600), makeStore: { _ in store }, persist: { _ in }, progress: { _ in })
            do {
                let result = try await transfer.run()
                guard fault == .none, case .completed(let state) = result else { return XCTFail("A failed store was reported as completed") }
                XCTAssertEqual(state.done, Int64(size)); XCTAssertEqual(transfer.checkpoint.done, Int64(size))
                XCTAssertEqual(store.synchronizations, 1, "A tiny successful transfer needs just one flush at completion")
            } catch DownloadIOFault.injected {
                switch fault {
                case .lastWrite:
                    XCTAssertNil(transfer.checkpoint.total); XCTAssertEqual(transfer.checkpoint.done, BlockMap.size)
                case .synchronize: XCTAssertEqual(transfer.checkpoint.done, 0)
                case .none: XCTFail("The healthy sink must complete")
                }
            }
        }
    }

    /// If a second track cannot commit, no checkpoint may claim progress on
    /// *either* track; zip/download completion must not seal a damaged stream.
    func testStreamCheckpointIsAtomicAcrossTracksOnStorageFailure() async throws {
        let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=43&seed=19")!
        let piece = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 1, isInit: false, region: 0, duration: 1)
        let track = StreamTrackPlan(role: .subtitle, pieces: [piece])
        let plan = StreamPlan(format: .hls, source: url, tracks: [track, track], keys: [], live: false, duration: 1, quality: nil)
        let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext(page: nil, userAgent: nil)))
        defer { http.close() }
        let first = DownloadSpoolProbe(fails: false), second = DownloadSpoolProbe(fails: true)
        let engine = StreamTransfer(plan: plan, progress: StreamProgress(tracks: 2), http: http, spools: [first, second], connections: 2,
                                    recording: nil, checkpointInterval: .seconds(3600), refresh: { _, _ in nil }, persist: { _, _ in XCTFail("Partial storage commit was published") },
                                    report: { _ in })
        do { _ = try await engine.run(); XCTFail("A storage failure must fail the transfer") }
        catch DownloadIOFault.injected { }
        XCTAssertGreaterThan(first.length, 0); XCTAssertGreaterThan(second.length, 0)
        XCTAssertEqual(engine.snapshot.1.tracks.map(\.appended), [0, 0])
        XCTAssertEqual(engine.snapshot.1.tracks.map(\.length), [0, 0])
    }

    func testCancellingAStreamWakesSharedRenewalImmediately() async throws {
        let url = URL(string: "\(server)/missing/\(UUID()).ts")!
        let piece = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 1, isInit: false, region: 0, duration: 1)
        let plan = StreamPlan(format: .hls, source: url, tracks: [.init(role: .subtitle, pieces: [piece])], keys: [], live: false, duration: 1, quality: nil)
        let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext(page: nil, userAgent: nil)))
        defer { http.close() }
        let renewing = expectation(description: "renewal waiting"), ended = expectation(description: "cancelled transfer finished")
        let engine = StreamTransfer(plan: plan, progress: StreamProgress(tracks: 1), http: http, spools: [DownloadSpoolProbe(fails: false)], connections: 1,
                                    recording: nil, refresh: { _, _ in
                                        renewing.fulfill(); try await Task.sleep(for: .seconds(30)); return nil
                                    }, persist: { _, _ in }, report: { _ in })
        let work = Task {
            defer { ended.fulfill() }
            do { _ = try await engine.run(); XCTFail("Cancellation must stop the stream") }
            catch { XCTAssertTrue(Task.isCancelled) }
        }
        await fulfillment(of: [renewing], timeout: 7)
        work.cancel()
        await fulfillment(of: [ended], timeout: 3)
    }

    func testUnparseableCheckpointDoesNotErasePartialDataOnLaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), folder = root.appendingPathComponent("System Resources/Transfers/\(id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data("uncommitted but recoverable bytes".utf8), data = folder.appendingPathComponent("data")
        try bytes.write(to: data); try Data("{".utf8).write(to: folder.appendingPathComponent("record.json"))
        let sentinel = UUID(), url = URL(string: "https://example.test/paused")!
        var checkpoint = DownloadRecord(id: sentinel, source: url, kind: .file, name: "paused")
        checkpoint.paused = true
        let sibling = folder.deletingLastPathComponent().appendingPathComponent(sentinel.uuidString)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try JSONEncoder().encode(checkpoint).write(to: sibling.appendingPathComponent("record.json"))
        let center = DownloadCenter.testing(root)
        let deadline = ContinuousClock.now + .seconds(5)
        while center.item(sentinel) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(center.item(sentinel)?.state, .paused)
        await center.writer.flush()
        XCTAssertEqual(try Data(contentsOf: data), bytes)
        XCTAssertFalse(center.hasResumableRecord(id))
        XCTAssertTrue(center.item(id)?.state.isFailure == true)
        center.remove(id) // Explicit deletion still reclaims the space.
        let removed = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: folder.path), ContinuousClock.now < removed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testReturningBeforeBackgroundCancellationFinishesRestartsDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let center = DownloadCenter.testing(root)
        center.change { $0.activeDownloads = 1 }
        let requestedCookies = expectation(description: "in flight before suspension")
        let (permission, resume) = AsyncStream<Void>.makeStream()
        var first = true
        center.cookies = { _ in
            if first { first = false; requestedCookies.fulfill(); for await _ in permission { break } }
            return []
        }
        let bytes = 91, url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(bytes)&seed=71&name=return.bin")!
        let id = try XCTUnwrap(center.enqueue(DownloadRequest(url: url)))
        await fulfillment(of: [requestedCookies], timeout: 5)
        center.suspend()
        // Do not yield: the cancelled task cannot have unwound on the main actor yet.
        center.becameActive()
        resume.yield(); resume.finish()
        try await center.settle(timeout: 20)
        XCTAssertEqual(center.item(id)?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/return.bin")), expectedFile(bytes, seed: 71))
    }

    func testGeneratedMemoryBackedDocumentsRetainNamesBytesAndLibraryBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start()
        let center = model.downloads, data = Data("generated document content".utf8)
        try await center.saveGenerated(data, name: "Article.txt", privately: false)
        try await center.saveGenerated(data, name: "Article.txt", privately: false)
        let publicItems = center.items.filter { !$0.isPrivate && $0.state == .completed }
        XCTAssertEqual(publicItems.count, 2); XCTAssertEqual(Set(publicItems.map(\.name)).count, 2)
        for item in publicItems {
            guard case .publicPath(let path)? = item.location else { return XCTFail("Missing public path") }
            XCTAssertEqual(try Data(contentsOf: model.publicStore.fileURL(path)), data)
        }
        try await model.openTestVault()
        let session = try await model.vault.metadataSession()
        do {
            try await center.saveGenerated(data, name: "Stale.txt", privately: true, session: UUID())
            XCTFail("A stale page must not import into the open vault")
        } catch { XCTAssertEqual(error as? FMError, .locked) }
        try await center.saveGenerated(data, name: "Private.txt", privately: true, session: session)
        let saved = try XCTUnwrap(center.items.first { $0.isPrivate && $0.state == .completed })
        guard case .vaultItem(let id)? = saved.location else { return XCTFail("Private document was not saved inside the vault") }
        let reader = try await model.vault.reader(for: id)
        XCTAssertEqual(try reader.all(limit: 1000), data); await model.vault.release(reader)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/Private.txt").path))
        model.lock(); await model.pendingLock?.value
    }

    /// When a server never supplies a length or honors Range, the whole body is asked for again: it goes on
    /// after the saved bytes when these are its beginning, and touches nothing when they are not.
    func testUnknownLengthDownloadRestartsCleanlyAgainstAnExistingSpool() async throws {
        try await restartUnknownLength(same: true)
        try await restartUnknownLength(same: false)
    }
    private func restartUnknownLength(same: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = Int(BlockMap.size) + 73, id = UUID(), seed = 53
        let source = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=\(seed)&nolength=1&name=unknown.bin")!
        let folder = root.appendingPathComponent("System Resources/Transfers/\(id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let oldPrefix = same ? Data(expectedFile(size, seed: seed).prefix(Int(BlockMap.size))) : Data(repeating: 0x61, count: Int(BlockMap.size))
        try oldPrefix.write(to: folder.appendingPathComponent("data"))
        var saved = DownloadRecord(id: id, source: source, kind: .file, name: "unknown.bin")
        saved.file = FileCheckpoint(url: source, name: saved.name); saved.file?.sequential = BlockMap.size
        saved.file?.publicPayloadID = try XCTUnwrap(PublicFileIdentity.read(folder.appendingPathComponent("data")))
        try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent("record.json"))
        let center = DownloadCenter.testing(root)
        let deadline = ContinuousClock.now + .seconds(10)
        while center.item(id) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await center.settle(timeout: 20)
        let output = root.appendingPathComponent("Public/Downloads/unknown.bin")
        guard same else {
            XCTAssertEqual(center.item(id)?.state, .changed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("data")), oldPrefix)
            return
        }
        XCTAssertEqual(center.item(id)?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: output), expectedFile(size, seed: seed))
    }

    func testMissingReplacedAndTruncatedSparsePartialsNeverResumeAsZeroFilledFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transfers = root.appendingPathComponent("System Resources/Transfers")
        let size = Int(BlockMap.size) * 2 + 47, old = expectedFile(size, seed: 37)
        let replacement = Data(repeating: 0xd9, count: size)
        var ids: [UUID] = [], urls: [URL] = []
        for variant in 0..<3 {
            let id = UUID(), folder = transfers.appendingPathComponent(id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("data"); try old.write(to: url)
            let identity = try XCTUnwrap(PublicFileIdentity.read(url))
            let remote = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=37&name=copy-\(variant).bin")!
            var state = FileCheckpoint(url: remote, name: "copy-\(variant).bin")
            var map = BlockMap(total: Int64(size)); map.insert(variant == 2 ? 2 : 0)
            state.total = Int64(size); state.ranges = true; state.blocks = map; state.publicPayloadID = identity
            let digest = SHA256.hash(data: old.prefix(65_536) + Data(String(size).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            state.etag = "\"" + digest + "\""
            var record = DownloadRecord(id: id, source: remote, kind: .file, name: state.name); record.file = state
            try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("record.json"))
            if variant == 0 { try FileManager.default.removeItem(at: url) }
            if variant == 1 {
                let other = folder.appendingPathComponent("foreign"); try replacement.write(to: other)
                try FileManager.default.removeItem(at: url); try FileManager.default.moveItem(at: other, to: url)
            }
            if variant == 2 {
                let h = try FileHandle(forWritingTo: url); try h.truncate(atOffset: UInt64(BlockMap.size)); try h.close()
            }
            ids.append(id); urls.append(url)
        }
        let center = DownloadCenter.testing(root)
        var networkStarts = 0; center.cookies = { _ in networkStarts += 1; return [] }
        let limit = ContinuousClock.now + .seconds(10)
        while ids.contains(where: { center.item($0) == nil }), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try await center.settle(timeout: 10)
        XCTAssertEqual(networkStarts, 0, "A strong remote ETag cannot validate missing local bytes")
        for id in ids { XCTAssertEqual(center.item(id)?.state, .changed) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[0].path))
        XCTAssertEqual(try Data(contentsOf: urls[1]), replacement, "A different file must not be rewritten")
        XCTAssertEqual(try Data(contentsOf: urls[2]), Data(old.prefix(Int(BlockMap.size))))
    }

    func testPrivateOriginalTrackPublicationResumesWithoutDuplicatingFirstTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let center = model.downloads, vault = model.vault, id = UUID()
        await center.closePrivate()
        let parent = try await vault.folder(["Downloads"], under: nil)
        let folderID = VaultStore.transferOutputID(id, role: "original-folder", index: 0)
        let unrelated = try await vault.createFolder(name: "Movie", parent: parent, uniquing: true)
        let group = try await vault.transferFolder(folderID, name: "Movie", under: parent)
        XCTAssertNotEqual(group.id, unrelated.id)
        let payloads = [Data("first original".utf8), Data("second original".utf8)]
        let edited = Data("user already edited the first saved track".utf8)
        _ = try await vault.importData(edited, name: "My edited video.webm", parent: group.id, uniquing: true, itemID: id)
        let source = URL(string: "\(server)/missing/\(UUID())")!
        let piece = StreamPlanPiece(url: source, range: nil, key: nil, sequence: 1, isInit: false, region: 0, duration: 1)
        let tracks = [StreamTrackPlan(role: .main, pieces: [piece]), StreamTrackPlan(role: .audio, pieces: [piece])]
        var progress = StreamProgress(tracks: 2)
        for i in payloads.indices {
            let spool = try await vault.sealedSpool(for: id, track: i)
            try spool.append(payloads[i]); let length = try spool.commit(); spool.close()
            progress.tracks[i].appended = 1; progress.tracks[i].length = length; progress.tracks[i].container = .webM
        }
        var record = DownloadRecord(id: id, source: source, title: "Movie", kind: .stream, name: "Movie")
        record.plan = StreamPlan(format: .hls, source: source, tracks: tracks, keys: [], live: false, duration: 1, quality: nil)
        record.stream = progress; record.finalForm = .originals
        try await vault.saveTransferState(id, JSONEncoder().encode(record))
        await center.openPrivate(); try await center.settle(timeout: 15)
        XCTAssertEqual(center.item(id)?.state, .completed); XCTAssertEqual(center.item(id)?.location, .vaultItem(group.id))
        let audioID = VaultStore.transferOutputID(id, role: "original-track", index: 1)
        let children = try await vault.list(parent: group.id)
        XCTAssertEqual(Set(children.map(\.id)), [id, audioID]); XCTAssertEqual(children.count, 2)
        for (output, bytes) in [(id, edited), (audioID, payloads[1])] {
            let reader = try await vault.reader(for: output); XCTAssertEqual(try reader.all(limit: 1024), bytes); await vault.release(reader)
        }
        let unaffected = try await vault.list(parent: unrelated.id); XCTAssertTrue(unaffected.isEmpty)
        let remaining = await vault.transferStateIndex(); XCTAssertFalse(remaining?.ids.contains(id) == true)
        model.lock(); await model.pendingLock?.value
    }

    func testPrivateCaptionFailureRetainsCheckpointAndRetrySkipsPublishedOutputs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let center = model.downloads, vault = model.vault, id = UUID()
        await center.closePrivate()
        let folder = try await vault.folder(["Downloads"], under: nil)
        let original = Data("user edited final media".utf8)
        _ = try await vault.importData(original, name: "Saved.mp4", parent: folder, uniquing: true, itemID: id)
        let missing = URL(string: "\(server)/missing/\(UUID())")!, good = URL(string: "\(server)/Streams/a10/master/subs/s000.vtt")!
        func caption(_ language: String, _ url: URL) throws -> ExtractedSubtitle {
            let data = try JSONSerialization.data(withJSONObject: ["language": language, "name": language, "url": url.absoluteString])
            return try JSONDecoder().decode(ExtractedSubtitle.self, from: data)
        }
        var record = DownloadRecord(id: id, source: missing, kind: .file, name: "Saved.mp4")
        record.captions = [try caption("en", good), try caption("ar", missing)]
        try await vault.saveTransferState(id, JSONEncoder().encode(record))
        await center.openPrivate(); try await center.settle(timeout: 15)
        XCTAssertTrue(center.item(id)?.state.isFailure == true)
        let first = VaultStore.transferOutputID(id, role: "external-caption", index: 0)
        let second = VaultStore.transferOutputID(id, role: "external-caption", index: 1)
        let halfway = try await vault.list(parent: folder)
        XCTAssertEqual(Set(halfway.map(\.id)), [id, first])
        let index = await vault.transferStateIndex(); XCTAssertTrue(index?.ids.contains(id) == true)
        // The next session has a refreshed secondary caption URL. The main URL
        // remains dead; already saved English is now unavailable too.
        await center.closePrivate()
        record.captions = [try caption("en", missing), try caption("ar", good)]
        try await vault.saveTransferState(id, JSONEncoder().encode(record))
        await center.openPrivate(); try await center.settle(timeout: 15)
        XCTAssertEqual(center.item(id)?.state, .completed)
        let result = try await vault.list(parent: folder); XCTAssertEqual(Set(result.map(\.id)), [id, first, second])
        let reader = try await vault.reader(for: id); XCTAssertEqual(try reader.all(limit: 1024), original); await vault.release(reader)
        let final = await vault.transferStateIndex(); XCTAssertFalse(final?.ids.contains(id) == true)
        model.lock(); await model.pendingLock?.value
    }

    /// The public payload may already have moved. A failed receipt write is no failure of the
    /// download, but keeps its folder; a later launch does not ask the expired source.
    func testPublicReceiptFailureAndInterruptedCleanupNeverDuplicateOrFetchTheFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Public")
        let store = PublicStore(root: library, trash: root.appendingPathComponent("trash"))
        try await store.prepare()
        let transfers = root.appendingPathComponent("System Resources/Transfers"), id = UUID()
        let job = transfers.appendingPathComponent(id.uuidString), receiptFile = transfers.appendingPathComponent("Receipts.json")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: receiptFile, withIntermediateDirectories: false) // inject metadata-write failure
        let bytes = Data("one use only: no source remains".utf8), expired = URL(string: "\(server)/missing/\(UUID())")!
        let record = DownloadRecord(id: id, source: expired, kind: .file, name: "single.bin")
        try JSONEncoder().encode(record).write(to: job.appendingPathComponent("record.json"))
        try bytes.write(to: job.appendingPathComponent("data"))
        let result = try await store.publishDownload(staged: "data", bytes: Int64(bytes.count), named: "single.bin", in: "Downloads", job: job, output: id)
        let output = try store.fileURL(result.path)
        let first = DownloadCenter.testing(root)
        first.cookies = { _ in XCTFail("A finished item should not request network credentials"); return [] }
        try await first.settle(timeout: 15)
        XCTAssertEqual(first.item(id)?.state, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: job.appendingPathComponent("record.json").path))
        XCTAssertEqual(try Data(contentsOf: output), bytes)

        try FileManager.default.removeItem(at: receiptFile)
        let reopened = DownloadCenter.testing(root)
        reopened.cookies = { _ in XCTFail("Retry must be network-free"); return [] }
        try await reopened.settle(timeout: 15)
        XCTAssertEqual(reopened.item(id)?.state, .completed); XCTAssertEqual(reopened.item(id)?.location, .publicPath(result.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.path))
        let receipt = try JSONDecoder().decode([DownloadReceipt].self, from: Data(contentsOf: receiptFile))
        XCTAssertEqual(receipt.map(\.id), [id]); XCTAssertEqual(receipt.first?.identity, result.identity)

        // Emulate a crash halfway through deleting the old transfer directory.
        // Even an unreadable record must not take priority over a proven terminal receipt.
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
        try Data("{".utf8).write(to: job.appendingPathComponent("record.json"))
        let lastLaunch = DownloadCenter.testing(root)
        lastLaunch.cookies = { _ in XCTFail("Stale work should never launch"); return [] }
        try await lastLaunch.settle(timeout: 15)
        XCTAssertEqual(lastLaunch.item(id)?.state, .completed); XCTAssertFalse(lastLaunch.hasResumableRecord(id))
        let until = ContinuousClock.now + .seconds(4)
        while FileManager.default.fileExists(atPath: job.path), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path), ["single.bin"])
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    func testPublicGroupCanFinishOnlyTheOutstandingCaptionWithoutTruncatingEditedHardLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Public"), store = PublicStore(root: library, trash: root.appendingPathComponent("trash"))
        try await store.prepare()
        let id = UUID(), job = root.appendingPathComponent("System Resources/Transfers/" + id.uuidString)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let expired = URL(string: "\(server)/missing/\(UUID())")!, good = URL(string: "\(server)/Streams/a10/master/subs/s000.vtt")!
        let piece = StreamPlanPiece(url: expired, range: nil, key: nil, sequence: 1, isInit: false, region: 0, duration: 1)
        let tracks = [StreamTrackPlan(role: .main, pieces: [piece]), StreamTrackPlan(role: .audio, pieces: [piece])]
        var progress = StreamProgress(tracks: 2)
        let media = [Data("v".utf8), Data("a".utf8)]
        for i in media.indices {
            try media[i].write(to: job.appendingPathComponent("t\(i)"))
            progress.tracks[i].appended = 1; progress.tracks[i].length = Int64(media[i].count); progress.tracks[i].container = .webM
        }
        let size = try PublicStore.stageDownloadOriginals([.init(index: 0, name: "Video.webm", bytes: 1), .init(index: 1, name: "Audio.webm", bytes: 1)], in: job)
        let saved = try await store.publishDownload(staged: "originals", bytes: size, named: "Show", in: "Downloads", job: job, output: id)
        let group = try store.fileURL(saved.path)
        let video = group.appendingPathComponent("Video.webm"), edited = Data("a longer cut saved by the person".utf8)
        let handle = try FileHandle(forWritingTo: video); try handle.write(contentsOf: edited); try handle.close()
        func caption(_ language: String, _ url: URL) throws -> ExtractedSubtitle {
            try JSONDecoder().decode(ExtractedSubtitle.self, from: JSONSerialization.data(withJSONObject: ["language": language, "name": language, "url": url.absoluteString]))
        }
        var record = DownloadRecord(id: id, source: expired, title: "Show", kind: .stream, name: "Show")
        record.plan = StreamPlan(format: .hls, source: expired, tracks: tracks, keys: [], live: false, duration: 1, quality: nil)
        record.stream = progress; record.finalForm = .originals
        record.captions = [try caption("en", good), try caption("ar", expired)]
        let file = job.appendingPathComponent("record.json")
        try JSONEncoder().encode(record).write(to: file)
        let first = DownloadCenter.testing(root); try await first.settle(timeout: 15)
        XCTAssertTrue(first.item(id)?.state.isFailure == true)
        XCTAssertTrue(first.hasResumableRecord(id)); XCTAssertEqual(try Data(contentsOf: video), edited)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: group.path)), ["Video.webm", "Audio.webm", "Show.en.vtt"])
        // Main and English URLs are gone. Only the second caption is still needed.
        record.captions = [try caption("en", expired), try caption("ar", good)]; record.failure = nil
        try JSONEncoder().encode(record).write(to: file)
        let reopened = DownloadCenter.testing(root); try await reopened.settle(timeout: 15)
        XCTAssertEqual(reopened.item(id)?.state, .completed); XCTAssertEqual(reopened.item(id)?.location, .publicPath(saved.path))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: group.path)), ["Video.webm", "Audio.webm", "Show.en.vtt", "Show.ar.vtt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.path))
        XCTAssertEqual(try Data(contentsOf: video), edited)
    }

    func testOneUseWebResponseCanFinishAfterRelaunchButPartialBodyNeverBecomesAFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(string: "blob:https://example.test/single-use-submission")!
        let center = DownloadCenter.testing(root)
        let readyID = center.beginExternal(name: "Confirmed.txt", source: source, privately: false)
        let ready = try await center.publicWebDestination(readyID, name: "Confirmed.txt", source: source)
        let body = Data("unrepeatable POST download".utf8)
        try body.write(to: ready)
        // WebKit confirms completion; simulate a kill before download center publishes it.
        try PublicStore.confirmWebDownload(in: ready.deletingLastPathComponent())
        let partialID = center.beginExternal(name: "Partial.txt", source: source, privately: false)
        let partial = try await center.publicWebDestination(partialID, name: "Partial.txt", source: source)
        let incomplete = Data("unfinished".utf8); try incomplete.write(to: partial)
        let reopened = DownloadCenter.testing(root)
        reopened.cookies = { _ in XCTFail("A one-use browser response must never be reissued as a GET"); return [] }
        try await reopened.settle(timeout: 15)
        XCTAssertEqual(reopened.item(readyID)?.state, .completed)
        XCTAssertTrue(reopened.item(partialID)?.state.isFailure == true)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Public/Downloads/Confirmed.txt")), body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/Partial.txt").path))
        XCTAssertEqual(try Data(contentsOf: partial), incomplete)
        XCTAssertTrue(reopened.hasResumableRecord(partialID))
        reopened.remove(partialID)
        await reopened.writer.flush()
    }

    func testBackgroundCheckpointBudgetReservesTimeAndIdleWorkRequestsNoLease() async throws {
        XCTAssertEqual(DownloadCenter.backgroundCheckpointDelay(0), 0)
        XCTAssertEqual(DownloadCenter.backgroundCheckpointDelay(2), 0)
        XCTAssertEqual(DownloadCenter.backgroundCheckpointDelay(10), 7)
        XCTAssertEqual(DownloadCenter.backgroundCheckpointDelay(30), 22.5)
        XCTAssertEqual(DownloadCenter.backgroundCheckpointDelay(Double.greatestFiniteMagnitude), 15)
        XCTAssertEqual(DownloadCenter.backgroundCheckpointDelay(.infinity), 15)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = DownloadCenter.testing(root)
        XCTAssertFalse(empty.hasBackgroundWork)
        empty.enteredBackground()
        // New work cannot start opportunistically in the background with no lease.
        var requested = false
        empty.cookies = { _ in requested = true; return [] }
        let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=19&seed=89&name=background.bin")!
        let id = try XCTUnwrap(empty.enqueue(.init(url: url)))
        XCTAssertEqual(empty.item(id)?.state, .queued); XCTAssertFalse(empty.hasBackgroundWork); XCTAssertFalse(requested)
        empty.becameActive(); try await empty.settle(timeout: 45) // The first connection of a run may time out on the Mac and is made again.
        XCTAssertEqual(empty.item(id)?.state, .completed); XCTAssertTrue(requested); XCTAssertFalse(empty.hasBackgroundWork)
    }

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

    /// The local fixture requires valid HTTP Basic credentials. A denied challenge
    /// must end the request as a real 401, rather than waiting or publishing its error page.
    func testBasicAuthDenialIsTerminalAndCorrectLoginFetchesOnlyTheAuthorizedBody() async throws {
        let url = URL(string: "\(server)/browser-platform/auth?run=\(UUID())")!
        let deniedLogins: [DownloadLogin?] = [nil, .init(user: "user", password: "incorrect")]
        for login in deniedLogins {
            let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext(), login: login, loginOrigin: url))
            defer { http.close() }
            do {
                _ = try await http.fetch(URLRequest(url: url), limit: 4_096)
                XCTFail("A denied authentication challenge must not return a successful body")
            } catch let error as HTTPStatusError {
                XCTAssertEqual(error.status, 401)
                XCTAssertTrue(error.wantsLogin)
            }
        }
        let http = TransferHTTP(identity: .init(cookies: [], context: DownloadContext(), login: .init(user: "user", password: "secret"), loginOrigin: url))
        defer { http.close() }
        let (body, response) = try await http.fetch(URLRequest(url: url), limit: 4_096)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Welcome"))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("Unauthorized"))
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
        // Same segment layout is commonplace across entirely unrelated titles.
        var different = saved
        different.tracks[0].pieces[1].url = URL(string: "https://cdn.example.test/v.ts?episode=other")!
        XCTAssertFalse(DownloadCenter.sameMedia(saved, different))
        different = saved; different.tracks[0].pieces[0].range = HLSByteRange(offset: 9, length: 123)
        XCTAssertFalse(DownloadCenter.sameMedia(saved, different))
        different = saved; different.tracks[0].representations = ["alternate-angle"]
        XCTAssertFalse(DownloadCenter.sameMedia(saved, different))
        different = saved; different.tracks[0].pieces[0].sequence = 10
        XCTAssertFalse(DownloadCenter.sameMedia(saved, different))
        different = saved; different.tracks[0].pieces[2].duration += 0.0002
        XCTAssertTrue(DownloadCenter.sameMedia(saved, different))
    }

    /// A paused download continues after a relaunch from its saved checkpoint, to the same bytes.
    func testPausedDownloadContinuesAfterRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = 30 * 1_048_576
        let key = UUID().uuidString
        let center = DownloadCenter.testing(root)
        center.change { $0.connections = 1 }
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
    /// tokens and segments disguised as pictures: one MP4 (best quality, sound, subtitles) that Apple's own player reads.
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
        let group = try await asset.loadMediaSelectionGroup(for: .legible)
        // For each text track Apple also offers "only the forced ones"; the player leaves that out as well.
        let texts = group?.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
        XCTAssertEqual(texts?.count, 1, "\(group?.options.map(\.displayName) ?? [])"); XCTAssertEqual(texts?.first?.extendedLanguageTag, "en")
        let title = try await asset.load(.commonMetadata).first { $0.commonKey == .commonKeyTitle }?.load(.stringValue)
        XCTAssertEqual(title, "Harbour Episode 1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Public/Downloads/Harbour Episode 1 (90p).en.vtt").path), "One file, unless asked for two")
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
        let profile = browser.selectedSession
        XCTAssertFalse(browser.hasLoadedWebStore(for: profile), "A fresh private profile should remain lazy")
        let size = 24 * 1_048_576
        let url = URL(string: "\(server)/dl/file?key=\(UUID())&size=\(size)&seed=23&slow=2000000&name=secret-video.mp4&ctype=video/mp4")!
        let id = try XCTUnwrap(browser.startDownload(url, page: nil, tab: nil, mediaIntent: true))
        XCTAssertEqual(model.downloads.item(id)?.isPrivate, true)
        let deadline = Date().addingTimeInterval(30)
        while (model.downloads.item(id)?.received ?? 0) < 5 * 1_048_576, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let interrupted = try XCTUnwrap(model.downloads.item(id))
        XCTAssertTrue(interrupted.state.active, "The fixture must be in flight before locking")
        XCTAssertGreaterThanOrEqual(interrupted.received, 5 * 1_048_576, "Download state: \(interrupted.state), detail: \(interrupted.detail ?? "none")")
        XCTAssertFalse(browser.hasLoadedWebStore(for: profile), "A direct link in a pristine private profile must not spawn WebKit or install a site observer")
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
        XCTAssertEqual(model.privateBrowser?.selectedSession, profile, "An unopened browser's resumable download must keep its private profile across a lock")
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

    func testPrivateDownloadProfileDoesNotPersistIncognitoOrTreatUnreadableStateAsEmpty() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel.testing(root); await model.start(); try await model.openTestVault()
        let browser = try XCTUnwrap(model.privateBrowser)
        let before = try await model.vault.browserState()[.sessions]
        browser.enterIncognito()
        let incognito = browser.selectedSession
        let values = try await browser.downloadProfileCookies(for: incognito)
        XCTAssertTrue(values.isEmpty); XCTAssertFalse(browser.hasLoadedWebStore(for: incognito))
        let after = try await model.vault.browserState()[.sessions]
        XCTAssertEqual(before, after, "An ephemeral download must never pin its browsing profile")

        let token = try await model.vault.metadataSession()
        let unreadable = BrowserModel(vault: model.vault, state: [:], unreadable: [.websiteData], session: token)
        let rawProfile = unreadable.selectedSession
        do { _ = try await unreadable.downloadProfileCookies(for: rawProfile); XCTFail("An unreadable profile is not a known-empty profile") }
        catch let error as FMError { guard case .unsupported = error else { return XCTFail("Unexpected error: \(error)") } }
        XCTAssertFalse(unreadable.hasLoadedWebStore(for: rawProfile))
        unreadable.tearDown()
        model.lock(); await model.pendingLock?.value
        do { _ = try await browser.downloadProfileCookies(for: incognito); XCTFail("A closed browser must not re-create the old profile") }
        catch { XCTAssertEqual(error as? FMError, .locked) }
        XCTAssertFalse(browser.hasLoadedWebStore(for: incognito))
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
        MediaSession.shared.systemInterruptionBegan()
        let interrupted = Date().addingTimeInterval(3)
        while playback.playing, Date() < interrupted { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(playback.playing)
        playback.pause() // An explicit user pause cancels interruption auto-resume.
        MediaSession.shared.systemInterruptionEnded(shouldResume: true)
        try await Task.sleep(for: .milliseconds(150)); XCTAssertFalse(playback.playing)
    }
}
