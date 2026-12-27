// User-reported fresh 33.9 MB stream stopped around 10 MB.
// Generated, opaque transport bytes only; not playable-media or iPad/browser tests.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private let midSize = 33_900_000
private let midSlice = 8 << 20
private let midSeed = 83
private let midCut = 10_000_000 - midSlice
private let midOffsets = Array(stride(from: 0, to: midSize, by: midSlice))
private let midSpans = midOffsets.map { $0..<min($0 + midSlice, midSize) }
private func midHash(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private final class MidFixture: FileTransferTransport, @unchecked Sendable {
    enum Fault: String { case none, shortOnce, wrongRange, wrongLength, excess }
    let bytes: Data, fault: Fault, reorder: Bool
    private let lock = NSLock()
    private var requests: [Range<Int>] = [], completions: [Int] = []
    init(bytes: Data, fault: Fault = .none, reorder: Bool = false) {
        self.bytes = bytes; self.fault = fault; self.reorder = reorder
    }
    var asked: [Range<Int>] { lock.withLock { requests } }
    var finished: [Int] { lock.withLock { completions } }
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse) {
        throw FMError.invalidData // only streamed responses are expected
    }
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        guard let address = request.url, let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes=") else { throw FMError.invalidData }
        let numbers = range.dropFirst(6).split(separator: "-")
        guard numbers.count == 2, let lo = Int(numbers[0]), let hi = Int(numbers[1]),
              lo >= 0, hi >= lo, hi < bytes.count else { throw FMError.invalidData }
        let span = lo..<(hi + 1)
        let count = lock.withLock {
            requests.append(span)
            return requests.filter { $0 == span }.count
        }
        // This gate is bounded. It proves reordering actually happened, rather than
        // simply configuring multiple lanes and assuming they finished out of order.
        if reorder, lo == 0, span.count > 1 {
            let end = ContinuousClock.now + .seconds(8)
            while !lock.withLock({ completions.contains(where: { $0 > 0 }) }) {
                guard ContinuousClock.now < end else { throw FMError.invalidData }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let bad = lo == midSlice ? fault : .none
        let shifted = bad == .wrongRange ? lo - 1 : lo
        let declared = span.count + (bad == .wrongLength ? 1 : 0)
        let reply = try XCTUnwrap(HTTPURLResponse(url: address, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "application/octet-stream",
            "Content-Range": "bytes \(shifted)-\(hi)/\(bytes.count)",
            "Content-Length": "\(declared)",
            "ETag": "\"fixture-83-33900000\""
        ]))
        guard receive(.response(reply)) else { return }
        let interrupted = bad == .shortOnce && count == 1
        let sentEnd = interrupted ? lo + midCut : span.upperBound
        var at = span.lowerBound
        while at < sentEnd {
            try Task.checkCancellation()
            let end = min(at + (256 << 10), sentEnd)
            guard receive(.data(bytes.subdata(in: at..<end))) else { return }
            at = end
        }
        if interrupted { return } // a body ended before its declared size
        if bad == .excess, !receive(.data(Data([0x71]))) { return }
        lock.withLock { if span.count > 1 { completions.append(lo) } }
    }
}

private func midDASH(_ url: URL, http: any FileTransferTransport) async throws -> StreamPlan {
    let track = StreamPlanPiece(url: url, range: nil, key: nil, sequence: 0, isInit: false, region: 0, duration: 90)
    let pieces = try await StreamInspector.split([track], http: http)
    let actual = pieces.compactMap { part in part.range.map { Int($0.offset)..<Int($0.offset + $0.length) } }
    expect(pieces.count == 5 && actual == midSpans, "DASH must select four exact 8MiB slices plus its actual final slice: \(actual)")
    expect(pieces.allSatisfy { $0.resourceLength == Int64(midSize) && $0.rangeCondition != nil }, "Each sliced range must remain tied to one validated representation")
    guard actual == midSpans, pieces.count == 5 else { throw FMError.invalidData }
    return StreamPlan(format: .dash, source: url, tracks: [.init(role: .main, pieces: pieces)], keys: [], live: false, duration: 90, quality: nil)
}

// HLS playlist's ordinary bounded intervals (not synthetic DASH slices): there is
// no whole-resource commitment or saved representation validator to substitute for
// checking the declared interval/body at the native response window.
private func midHLS(_ url: URL) -> StreamPlan {
    let pieces = midSpans.enumerated().map { index, span in
        StreamPlanPiece(url: url, range: .init(offset: Int64(span.lowerBound), length: Int64(span.count)), key: nil,
                        sequence: UInt64(index), isInit: false, region: 0, duration: 2)
    }
    return StreamPlan(format: .hls, source: url, tracks: [.init(role: .main, pieces: pieces)], keys: [], live: false, duration: 10, quality: nil)
}

private final class MidRun {
    let spool: PlainSpool, path: URL, engine: StreamTransfer
    let checkpoints: Box<[StreamProgress]>
    init(root: URL, name: String, plan: StreamPlan, http: any FileTransferTransport, connections: Int) throws {
        let destination = root.appendingPathComponent(name)
        let opened = try PlainSpool(url: destination)
        let kept = Box<[StreamProgress]>([])
        path = destination; spool = opened; checkpoints = kept
        engine = StreamTransfer(plan: plan, progress: .init(tracks: 1), http: http, spools: [opened],
                                connections: connections, recording: nil, checkpointInterval: .zero,
                                refresh: { _, _ in nil }, persist: { _, value in kept.value.append(value) }, report: { _ in })
    }
    deinit { spool.close() }

    func verify(_ bytes: Data, pieces: Int, label: String) throws {
        let finished = engine.snapshot.1
        let track = finished.tracks[0]
        expect(track.appended == pieces && track.length == Int64(bytes.count) && track.wholePrefix == nil && (finished.missing ?? 0) == 0,
               "\(label) segment/byte checkpoint mismatch: \(track)")
        let saved = try Data(contentsOf: path)
        expect(spool.length == Int64(bytes.count) && saved.count == bytes.count && saved == bytes, "\(label): saved bytes are not the exact expected custody")
        let expectedHash = midHash(bytes), actualHash = midHash(saved)
        expect(actualHash == expectedHash, "\(label): SHA-256 \(actualHash) != \(expectedHash)")
        note("  \(label): durable bytes=\(saved.count) sha256=\(actualHash) pieces=\(track.appended)")
        let states = checkpoints.value.map { $0.tracks[0] }
        expect(states.last?.appended == pieces && states.last?.length == Int64(bytes.count), "\(label): persisted terminal state missing")
        expect(states.allSatisfy { state in
            state.appended > 0 && state.appended <= pieces &&
            state.length == Int64(midSpans[state.appended - 1].upperBound) && state.wholePrefix == nil
        }, "\(label): checkpoint credited noncontiguous or incomplete bytes")
        expect(zip(states, states.dropFirst()).allSatisfy { $0.appended <= $1.appended && $0.length <= $1.length }, "\(label): checkpoint went backwards")
    }
}

@MainActor func nativeMidtransferChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-midtransfer-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Server.bytes(midSize, seed: midSeed)
    let synthetic = URL(string: "http://127.0.0.1/midtransfer.synthetic")!
    func run(_ name: String, _ body: @MainActor () async throws -> Void) async {
        let before = printLock.withLock { (checks, failures) }
        do { try await body() } catch { expect(false, "\(name): unexpected error: \(error)") }
        if printLock.withLock({ checks == before.0 }) { expect(false, "\(name): no assertions ran") }
        let outcome = printLock.withLock { (checks - before.0, failures - before.1) }
        note("NATIVE_MIDTRANSFER \(outcome.1 == 0 ? "PASS" : "FAIL") \(name) checks=\(outcome.0) failures=\(outcome.1)")
    }
    await run("fresh-33900000-DASH-sequential-real-HTTP") {
        let key = UUID().uuidString, url = Server.file(key, midSize, seed: midSeed), http = Server.http(1)
        defer { http.close() }
        let plan = try await midDASH(url, http: http)
        let transfer = try MidRun(root: root, name: "sequential", plan: plan, http: http, connections: 1)
        _ = try await transfer.engine.run()
        try transfer.verify(bytes, pieces: midSpans.count, label: "sequential")
        let stats = try await Server.stats(key)
        let expected = ["bytes=0-0"] + midSpans.map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" }
        expect(stats.ranges == expected && stats.requests == expected.count && stats.bytes == Int64(midSize + 1),
               "Actual loopback request intervals/bytes must be exact: \(stats)")
    }
    await run("fresh-33900000-DASH-parallel-out-of-order") {
        let http = MidFixture(bytes: bytes, reorder: true)
        let plan = try await midDASH(synthetic, http: http)
        let transfer = try MidRun(root: root, name: "parallel", plan: plan, http: http, connections: 4)
        _ = try await transfer.engine.run()
        try transfer.verify(bytes, pieces: midSpans.count, label: "parallel")
        expect(http.finished.first.map { $0 > 0 } == true && Set(http.finished) == Set(midOffsets) && http.finished.count == midOffsets.count,
               "The first range must really complete behind a later range, each exactly once: \(http.finished)")
        expect(http.asked.count == midSpans.count + 1 && Set(http.asked) == Set([0..<1] + midSpans), "Parallel range coverage and one probe are exact")
    }
    await run("ordinary-HLS-range-cut-at-10MB-and-retry") {
        let http = MidFixture(bytes: bytes, fault: .shortOnce)
        let transfer = try MidRun(root: root, name: "retry", plan: midHLS(synthetic), http: http, connections: 1)
        _ = try await transfer.engine.run()
        try transfer.verify(bytes, pieces: midSpans.count, label: "cut retry")
        expect(http.asked == [midSpans[0], midSpans[1], midSpans[1]] + Array(midSpans.dropFirst(2)),
               "Cut piece must be fetched again once, with no duplicate successful pieces: \(http.asked)")
        expect(transfer.engine.lock.withLock { transfer.engine.transferred == Int64(midSize + midCut) && transfer.engine.arriving == 0 },
               "Discarded bytes are counted as transport, never reused as a complete piece")
    }
    for fault in [MidFixture.Fault.wrongRange, .wrongLength, .excess] {
        await run("ordinary-HLS-\(fault.rawValue)-retains-prefix") {
            let http = MidFixture(bytes: bytes, fault: fault)
            let transfer = try MidRun(root: root, name: fault.rawValue, plan: midHLS(synthetic), http: http, connections: 1)
            do {
                _ = try await transfer.engine.run()
                expect(false, "Corrupt \(fault.rawValue) completed")
            } catch {
                expect(error as? FMError == .invalidData, "Expected invalidData for \(fault.rawValue), got \(error)")
            }
            try transfer.verify(Data(bytes.prefix(midSlice)), pieces: 1, label: fault.rawValue)
            expect(http.asked == Array(midSpans.prefix(2)), "Corruption stops before another interval is requested: \(http.asked)")
        }
    }
    await run("center-HLS-incomplete-is-not-published-real-HTTP") {
        let bench = try await Bench()
        defer { for work in bench.center.running.values { work.task.cancel() } }
        bench.center.change { $0.connections = 1 }
        let url = URL(string: "\(Server.base)/native-midtransfer.m3u8?key=\(UUID().uuidString)")!
        let id = try XCTUnwrap(bench.center.enqueue(.init(url: url, title: "Native midtransfer", kind: .stream, mediaIntent: true)))
        try await bench.done(id)
        try await bench.until("midtransfer stopped", 10) { bench.center.running[id] == nil }
        let item = try XCTUnwrap(bench.item(id))
        if case .failed(let message) = item.state {
            expect(message == "The media data or saved parts were inconsistent during download.", "Reproduced different failure stage: \(message)")
        } else { expect(false, "Expected the midtransfer integrity failure, got \(item.state)") }
        expect(item.location == nil, "No incomplete stream may have a published location")
        let destination = bench.store.root.appendingPathComponent("Downloads")
        let files = FileManager.default.fileExists(atPath: destination.path) ? try FileManager.default.contentsOfDirectory(atPath: destination.path) : []
        expect(files.isEmpty, "Incomplete stream published an output: \(files)")
        let record = try XCTUnwrap(bench.center.records[id])
        let track = try XCTUnwrap(record.stream?.tracks.first)
        expect(track.appended == 1 && track.length == Int64(midSlice), "Center retained wrong extent: \(track)")
        let spool = try Data(contentsOf: bench.center.writer.folder(id).appendingPathComponent("t0"))
        expect(spool == Data(bytes.prefix(midSlice)), "Center's rejected stream did not retain the exact durable first segment")
        note("  center retained \(spool.count) bytes sha256=\(midHash(spool)); no output")
    }
}
