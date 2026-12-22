import XCTest
import Foundation
import FileManagerCore
@testable import FileManager

/// Drives FileTransfer.run through real scheduling, whole-block writes and durable
/// checkpoints without a server, wall-clock ordering assumptions or any file I/O.
private enum OwnershipFault: Error { case interrupted, timedOut, unexpected }
private final class OwnershipStore: BlockStore, @unchecked Sendable {
    private let lock = NSLock()
    private var blocks: [Int: Data] = [:]
    var indices: Set<Int> { lock.withLock { Set(blocks.keys) } }
    func write(block: Int, _ data: Data) throws { lock.withLock { blocks[block] = data } }
    func read(block: Int, length: Int) throws -> Data? { lock.withLock { blocks[block] } }
    func synchronize() throws {}
    func reset() throws { lock.withLock { blocks.removeAll() } }
    func close() {}
}

private actor OwnershipTransport: FileTransferTransport {
    enum Mode { case fallback, noHeaders, rejectedHeaders }
    let mode: Mode
    init(_ mode: Mode) { self.mode = mode }
    private var attempts = 0, released = false
    private var late: (@Sendable (TransferHTTP.Event) -> Bool)?
    private(set) var sawSecondary = false, sawFallback = false
    private(set) var lateBodyAccepted = false
    private static let block = Int(BlockMap.size), count = 8
    static let url = URL(string: "https://unit.invalid/blocks.bin")!
    static func bytes(_ i: Int) -> Data { Data(repeating: UInt8(i + 1), count: block) }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw OwnershipFault.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func header(_ status: Int, _ fields: [String: String]) -> TransferHTTP.Event {
        .response(HTTPURLResponse(url: Self.url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!)
    }
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse) {
        throw OwnershipFault.unexpected
    }
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        let block = Self.block, count = Self.count, size = block * count
        let raw = request.value(forHTTPHeaderField: "Range") ?? ""
        guard raw.hasPrefix("bytes=") else { throw OwnershipFault.unexpected }
        let parts = raw.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int(parts[0]), start % block == 0 else { throw OwnershipFault.unexpected }
        let last = Int(parts[1]) ?? (size - 1)
        let partial = header(206, ["Content-Range": "bytes \(start)-\(last)/\(size)", "ETag": "\"same-file\""])
        if raw == "bytes=0-" {
            attempts += 1
            if attempts == 1, mode == .noHeaders { throw TransferInterruption.shortBody }
            if attempts == 1, mode == .rejectedHeaders { _ = receive(header(503, [:])); return }
            guard receive(partial) else { return }
            if mode == .fallback {
                _ = receive(.data(Self.bytes(0))); return // short body; retry worker zero
            }
            // The first stream deliberately stays open until a valid capability
            // announcement starts a peer. A lost announcement fails this test.
            try await wait { sawSecondary }
        } else if start >= (count / 2) * block {
            sawSecondary = true
            guard receive(partial) else { return }
            if mode == .fallback {
                late = receive
                try await wait { released }
                return
            }
        } else if mode == .fallback {
            try await wait { late != nil }
            guard receive(header(200, ["Content-Length": "\(size)"])) else { throw OwnershipFault.unexpected }
            sawFallback = true
            // No body bytes from the primary yet. This old high-offset range
            // cannot establish a single byte of a contiguous verified prefix.
            lateBodyAccepted = late?(.data(Self.bytes(count / 2))) ?? false
            late = nil; released = true
            throw OwnershipFault.interrupted
        } else if !receive(partial) { return }
        for index in (start / block)...(last / block) {
            if !receive(.data(Self.bytes(index))) { return }
        }
    }
}

@MainActor final class DownloadOwnershipTests: XCTestCase {
    private func engine(_ http: OwnershipTransport, _ storage: OwnershipStore) -> FileTransfer {
        FileTransfer(checkpoint: FileCheckpoint(url: OwnershipTransport.url, name: "blocks.bin"), http: http,
                     connections: 2, mediaIntent: false, nameHint: nil, checkpointInterval: .zero,
                     makeStore: { _ in storage }, persist: { _ in }, progress: { _, _, _ in })
    }
    func testDecodedProgressIsValidatedBeforeRenderingOrResuming() throws {
        let url = OwnershipTransport.url
        var record = DownloadRecord(id: UUID(), source: url, kind: .stream, name: "example")
        record.planReference = .init(revision: UUID(), manifest: "m", pieceCount: 12, quality: nil)
        var progress = StreamProgress(tracks: 2)
        progress.tracks[0].length = 200 << 30; progress.tracks[1].length = 200 << 30
        progress.tracks[0].appended = 2; progress.tracks[1].appended = 3
        func restored() throws -> DownloadItem {
            let decoded = try JSONDecoder().decode(DownloadRecord.self, from: JSONEncoder().encode(record))
            return DownloadCenter.item(for: decoded, privately: false)
        }
        record.stream = progress
        let row = try restored()
        XCTAssertEqual(row.state, .queued); XCTAssertEqual(row.received, 400 << 30)
        XCTAssertEqual(row.pieces?.total, 12); XCTAssertEqual(row.pieces?.done, 5)
        var invalid = progress; invalid.tracks[0].length = .max; record.stream = invalid
        XCTAssertTrue(try restored().state.isFailure)
        invalid = progress; invalid.tracks[1].appended = -1; record.stream = invalid
        XCTAssertTrue(try restored().state.isFailure)
        invalid = progress; invalid.tracks[0].appended = 11; record.stream = invalid
        XCTAssertTrue(try restored().state.isFailure)
        record.stream = progress; record.planReference?.pieceCount = -1
        XCTAssertTrue(try restored().state.isFailure)
        var direct = FileCheckpoint(url: url, name: "direct")
        direct.total = 20; direct.sequential = 21
        XCTAssertFalse(DownloadCenter.validFileLayout(direct))
        direct.sequential = 20; XCTAssertTrue(DownloadCenter.validFileLayout(direct))
        direct.sequential = 0; direct.blocks = BlockMap(total: 3 * BlockMap.size)
        XCTAssertFalse(DownloadCenter.validFileLayout(direct))
    }

    func testFullBodyFallbackRevokesRetiredRangeBeforeItCanPublishMissingBlocks() async throws {
        let http = OwnershipTransport(.fallback), storage = OwnershipStore()
        let transfer = engine(http, storage)
        do { _ = try await transfer.run(); XCTFail("Synthetic interruption expected") }
        catch OwnershipFault.interrupted {}
        let fallback = await http.sawFallback, accepted = await http.lateBodyAccepted
        XCTAssertTrue(fallback); XCTAssertFalse(accepted)
        XCTAssertEqual(storage.indices, [0])
        let map = transfer.checkpoint.blocks
        let claimed = Set((0..<8).filter { map?.contains($0) == true })
        XCTAssertTrue(claimed.isSubset(of: storage.indices), "Checkpoint claims unwritten blocks: \(claimed.subtracting(storage.indices))")
    }
    func testFirstUsableHeaderEnablesParallelismEvenAfterPreheaderFailureOr503() async throws {
        for mode in [OwnershipTransport.Mode.noHeaders, .rejectedHeaders] {
            let http = OwnershipTransport(mode), storage = OwnershipStore()
            let transfer = engine(http, storage)
            guard case .completed(let file) = try await transfer.run() else { return XCTFail("Not completed") }
            let parallel = await http.sawSecondary
            XCTAssertTrue(parallel); XCTAssertTrue(file.complete)
            XCTAssertEqual(storage.indices, Set(0..<8))
            for i in 0..<8 { XCTAssertEqual(try storage.read(block: i, length: Int(BlockMap.size)), OwnershipTransport.bytes(i)) }
        }
    }
}
