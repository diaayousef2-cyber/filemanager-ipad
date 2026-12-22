import Foundation
import FileManagerCore

/// Where a direct download writes: 1 MiB blocks at their place (random order with byte
/// ranges), or in order when the server cannot send ranges.
protocol BlockStore: AnyObject, Sendable {
    var publicIdentity: PublicFileIdentity? { get }
    /// Writes a whole block (the last block of a file may be shorter).
    func write(block: Int, _ data: Data) throws
    /// A written block, for checking that the remote file did not change.
    func read(block: Int, length: Int) throws -> Data?
    func synchronize() throws
    /// Starts over (the remote file changed or cannot be resumed).
    func reset() throws
    func close()
}

extension BlockStore { var publicIdentity: PublicFileIdentity? { nil } }

/// Do not turn a saved map into a zero-filled sparse file after a move,
/// replacement or truncation. The user can explicitly restart without reusing it.
struct MissingDownloadPayload: LocalizedError {
    var errorDescription: String? { "The stored partial file couldn’t be verified. It was not changed. Restart to download a fresh copy." }
}

final class PlainBlockStore: BlockStore, @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    let publicIdentity: PublicFileIdentity?
    init(url: URL, resuming checkpoint: FileCheckpoint? = nil) throws {
        try checkpoint?.requirePublicPayload(at: url)
        if checkpoint == nil, !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        let opened = try FileHandle(forUpdating: url)
        do {
            try checkpoint?.requirePublicPayload(at: url)
            if let checkpoint, try opened.seekToEnd() < UInt64(checkpoint.claimedExtent) { throw MissingDownloadPayload() }
        } catch { try? opened.close(); throw error }
        publicIdentity = PublicFileIdentity.read(url)
        handle = opened
    }
    func write(block: Int, _ data: Data) throws {
        try lock.withLock {
            guard let handle else { throw CancellationError() }
            try handle.seek(toOffset: UInt64(block) * UInt64(BlockMap.size))
            try handle.write(contentsOf: data)
        }
    }
    func read(block: Int, length: Int) throws -> Data? {
        try lock.withLock {
            guard let handle else { throw CancellationError() }
            try handle.seek(toOffset: UInt64(block) * UInt64(BlockMap.size))
            let data = try handle.read(upToCount: length)
            return data?.count == length ? data : nil
        }
    }
    func synchronize() throws {
        try lock.withLock { guard let handle else { throw CancellationError() }; try handle.synchronize() }
    }
    func reset() throws {
        try lock.withLock { guard let handle else { throw CancellationError() }; try handle.truncate(atOffset: 0) }
    }
    func close() { lock.withLock { try? handle?.close(); handle = nil } }
}

/// A private download of known length, written in place as an encrypted library file.
final class VaultBlockStore: BlockStore, @unchecked Sendable {
    let writer: CryptoBlobWriter
    init(writer: CryptoBlobWriter) { self.writer = writer }
    func write(block: Int, _ data: Data) throws { try writer.write(chunk: block, data) }
    func read(block: Int, length: Int) throws -> Data? { try writer.read(chunk: block) }
    func synchronize() throws { try writer.synchronize() }
    func reset() throws {}
    func close() { writer.revoke() }
}

/// A download of unknown length, written in order to a spool (plain or sealed).
final class SpoolBlockStore: BlockStore, @unchecked Sendable {
    let spool: TransferSpool
    let publicIdentity: PublicFileIdentity?
    init(spool: TransferSpool, publicIdentity: PublicFileIdentity? = nil) { self.spool = spool; self.publicIdentity = publicIdentity }
    func write(block: Int, _ data: Data) throws {
        guard Int64(block) * BlockMap.size == spool.length else { throw FMError.invalidData }
        try spool.append(data)
    }
    private var replay: MediaByteSource?
    private var replayBlock = 0
    func read(block: Int, length: Int) throws -> Data? {
        if replay == nil || block < replayBlock { replay = try spool.reader(); replayBlock = 0 }
        guard let replay else { return nil }
        while replayBlock < block {
            guard try replay.read(Int(BlockMap.size)).count == Int(BlockMap.size) else { return nil }
            replayBlock += 1
        }
        let bytes = try replay.read(length); replayBlock += 1
        return bytes.count == length ? bytes : nil
    }
    func synchronize() throws { _ = try spool.commit() }
    func reset() throws { if spool.length > 0 { try spool.truncate(to: 0) } }
    func close() { spool.close() }
}

/// What a direct download keeps between runs (memory, plus a checkpoint file or sealed state).
struct FileCheckpoint: Codable, Sendable {
    var url: URL
    var total: Int64?
    var ranges = false
    var etag: String?
    var modified: String?
    var blocks: BlockMap?
    /// Bytes written in order (unknown length).
    var sequential: Int64 = 0
    /// The host refuses range requests (403/400 for any `Range`): every request asks for the
    /// whole file, and an interrupted download starts over.
    var rangesRefused: Bool?
    var name: String
    var mime: String?
    /// Names never prove that an on-disk block map still describes this file.
    var publicPayloadID: PublicFileIdentity?
    var strong: Bool { DownloadPolicy.strongETag(etag) != nil }
    /// Highest byte the map claims exists, not merely the count of downloaded bytes.
    var claimedExtent: Int64 {
        guard let blocks, let total else { return max(0, sequential) }
        guard let last = blocks.lastPresent else { return 0 }
        return max(0, min(total, Int64(last + 1) * BlockMap.size))
    }
    func requirePublicPayload(at url: URL) throws {
        guard let expected = publicPayloadID, let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              PublicFileIdentity.read(url) == expected,
              let size = attrs[.size] as? NSNumber, size.int64Value >= claimedExtent else { throw MissingDownloadPayload() }
    }
    var complete: Bool {
        guard let total, (0...DownloadPolicy.maximum).contains(total) else { return false }
        if let blocks { return blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size) && blocks.complete }
        return sequential == total
    }
    var done: Int64 {
        if let blocks, let total {
            guard (0...DownloadPolicy.maximum).contains(total), blocks.count == Int((total + BlockMap.size - 1) / BlockMap.size) else { return 0 }
            var bytes = Int64(blocks.done) * BlockMap.size
            if blocks.count > 0, blocks.contains(blocks.count - 1) { bytes -= Int64(blocks.count) * BlockMap.size - total }
            return max(0, bytes)
        }
        return sequential
    }
}

enum FileOutcome {
    case completed(FileCheckpoint)
    /// The address is an HLS or DASH manifest: download it as a stream.
    case manifest(BrowserMediaKind)
    /// A web page came back where media was expected.
    case page
}

/// A connection that is no longer wanted (the server does not honour its range).
struct ConnectionReleased: Error {}

struct FileChanged: LocalizedError {
    var errorDescription: String? { "The file changed on the server since the download started. Restart it to get the new version." }
}

/// A direct transfer can be driven by the real URLSession or a deterministic
/// stream of HTTP events. Callbacks for one request are serialized.
protocol FileTransferTransport: Sendable {
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse)
}
extension TransferHTTP: FileTransferTransport {}

/// A direct download over one or many connections.
///
/// The first request asks for everything from the first missing byte (`Range: bytes=n-`); its
/// response says whether the server sends ranges and how long the file is. With ranges, more
/// connections start on missing runs or take the back half of the largest remaining run, so the
/// file finishes together. Every block is written whole and recorded only after it is on disk.
final class FileTransfer: @unchecked Sendable {
    private struct Connection { var cursor: Int; var end: Int; var buffer = Data() }

    private let http: any FileTransferTransport
    private let lock = NSLock()
    private var state: FileCheckpoint
    /// Only this snapshot can be advertised as resumable. A failed sync must
    /// not publish the newer in-memory block map through the error path.
    private var durable: FileCheckpoint
    private var dirty = false
    private var store: BlockStore?
    private let makeStore: @Sendable (FileCheckpoint) throws -> BlockStore
    private let persist: @Sendable (FileCheckpoint) -> Void
    private let progress: @Sendable (_ received: Int64, _ total: Int64?, _ connections: Int) -> Void
    private let mediaIntent: Bool
    private let nameHint: String?
    /// The name is already right: the server's own ("videoplayback") says less.
    private let keepsName: Bool
    private var connections: [Int: Connection] = [:]
    private var target: Int
    private var received: Int64 = 0
    private var outcome: FileOutcome?
    private let checkpointInterval: Duration
    private var lastCheckpoint = ContinuousClock.now
    private var firstBlockChecked = false
    // Without a stable entity validator a retry comes from ONE full response.
    // Keep the old map until every claimed byte, including late sparse blocks,
    // compares equal. Bytes written into unclaimed gaps are not checkpointed yet.
    private var verifiedThrough: Int64 = 0
    private var wholeOnly = false

    init(checkpoint: FileCheckpoint, http: any FileTransferTransport, connections: Int, mediaIntent: Bool, nameHint: String?, keepsName: Bool = false,
         checkpointInterval: Duration = .seconds(5), makeStore: @escaping @Sendable (FileCheckpoint) throws -> BlockStore,
         persist: @escaping @Sendable (FileCheckpoint) -> Void,
         progress: @escaping @Sendable (Int64, Int64?, Int) -> Void) {
        state = checkpoint; durable = checkpoint; self.http = http; target = max(1, min(32, connections)); self.mediaIntent = mediaIntent; self.nameHint = nameHint; self.keepsName = keepsName
        self.checkpointInterval = checkpointInterval
        self.makeStore = makeStore; self.persist = persist; self.progress = progress
        received = checkpoint.done
    }

    var checkpoint: FileCheckpoint { lock.withLock { durable } }

    func run() async throws -> FileOutcome {
        defer { lock.withLock { store?.close(); store = nil } }
        let result: FileOutcome
        do { result = try await transfer() }
        catch is FileChanged {
            // New response metadata may describe a replacement entity. Do not commit a mixed
            // name, total or bitmap over the last verified checkpoint on this failure path.
            throw FileChanged()
        } catch {
            // On cancellation save exactly the blocks that reached stable storage.
            // If the sync also failed, callers still see the last durable map.
            try saveCheckpoint(force: true)
            throw error
        }
        try saveCheckpoint(force: true)
        return result
    }

    private func transfer() async throws -> FileOutcome {
        try Task.checkCancellation()
        // Final data was synced before this snapshot. No validator request or
        // active network connection is required merely to finish publication.
        if state.complete { return .completed(state) }
        if state.done > 0 {
            if state.total != nil, state.blocks != nil, state.ranges, state.strong, state.rangesRefused != true {
                try await verifyResume()
            } else { lock.withLock { wholeOnly = true; target = 1 } }
        }
        if let outcome = lock.withLock({ outcome }) { return outcome }
        try await withThrowingTaskGroup(of: Void.self) { group in
            let (signal, continuation) = AsyncStream<Void>.makeStream()
            group.addTask { defer { continuation.finish() }; try await self.worker(0, first: continuation) }
            group.addTask { try await self.ticker() }
            for await _ in signal { break }
            let extra: Int = lock.withLock {
                guard outcome == nil, !wholeOnly, state.ranges, state.strong, let blocks = state.blocks, blocks.count - blocks.done >= 4 else { return 0 }
                return target - 1
            }
            for index in 0..<extra { group.addTask { try await self.worker(index + 1, first: nil) } }
            var left = 1 + extra
            while left > 0 {
                try await group.next()
                left -= 1
            }
            group.cancelAll()
        }
        if let outcome = lock.withLock({ outcome }) { return outcome }
        try Task.checkCancellation()
        let finished: FileCheckpoint = try lock.withLock {
            if let blocks = state.blocks { guard blocks.complete else { throw TransferInterruption.shortBody } }
            else { guard let total = state.total, state.sequential == total else { throw TransferInterruption.shortBody } }
            return state
        }
        return .completed(finished)
    }

    private func ticker() async throws {
        while true {
            try await Task.sleep(for: .milliseconds(500))
            let (bytes, total, count) = lock.withLock { (received, state.total, connections.count) }
            progress(bytes, total, max(1, count))
            try saveCheckpoint(force: false)
        }
    }

    /// Sync the data before its checkpoint, never again merely because a timer
    /// fired or a completed run is leaving. Registration in RecordWriter is cheap
    /// and synchronous, so older snapshots cannot overtake newer ones.
    private func saveCheckpoint(force: Bool) throws {
        try lock.withLock {
            guard dirty, verifiedThrough == 0, force || ContinuousClock.now - lastCheckpoint >= checkpointInterval else { return }
            try store?.synchronize()
            if let identity = store?.publicIdentity { state.publicPayloadID = identity }
            durable = state
            persist(state)
            dirty = false
            lastCheckpoint = .now
        }
    }

    // MARK: Resuming

    /// Before reusing bytes, makes sure the remote file is the same: same length, and either the
    /// same strong ETag or the same bytes in a block already saved.
    private func verifyResume() async throws {
        let (url, total, blocks) = lock.withLock { (state.url, state.total ?? 0, state.blocks ?? BlockMap(total: 0)) }
        guard let validator = lock.withLock({ DownloadPolicy.strongETag(state.etag) }) else { return }
        guard let probeBlock = (blocks.firstGap().map { $0 - 1 }).flatMap({ $0 >= 0 && blocks.contains($0) ? $0 : nil })
                ?? blocks.lastPresent else { return }
        let start = Int64(probeBlock) * BlockMap.size
        let length = Int(min(BlockMap.size, total - start))
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(start + Int64(length) - 1)", forHTTPHeaderField: "Range")
        request.setValue(validator, forHTTPHeaderField: "If-Range")
        var clock = RetryClock(limit: 6)
        while true {
            do {
                let (data, response) = try await http.fetch(request, limit: length + 1, media: true)
                let span = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                let tag = DownloadPolicy.strongETag(response.value(forHTTPHeaderField: "ETag"))
                if let tag, tag != validator { throw FileChanged() }
                guard response.statusCode == 206 else {
                    lock.withLock { wholeOnly = true; target = 1 }; return
                }
                guard tag == validator, DownloadPolicy.contentRange(span, expected: start..<(start + Int64(length)), total: total) else { throw FileChanged() }
                let saved = try lock.withLock { try store(for: state).read(block: probeBlock, length: length) }
                guard let saved, saved == data else { throw MissingDownloadPayload() }
                return
            } catch let error as HTTPStatusError where error.status == 416 {
                throw FileChanged()
            } catch FMError.tooLarge {
                // The host ignored the range: compare the entire durable prefix
                // in one streamed response rather than deleting it or trusting one block.
                lock.withLock { wholeOnly = true; target = 1 }; return
            } catch {
                guard try await clock.wait(for: TransferProblem.classify(error)) else { throw error }
            }
        }
    }

    private func store(for checkpoint: FileCheckpoint) throws -> BlockStore {
        if let store { return store }
        let made = try makeStore(checkpoint)
        store = made
        return made
    }

    // MARK: Connections

    /// One connection: downloads its region, then takes another until nothing is left.
    private func worker(_ id: Int, first: AsyncStream<Void>.Continuation?) async throws {
        var signal = first
        defer {
            signal?.yield()
            signal?.finish()
            lock.withLock { if let abandoned = connections.removeValue(forKey: id) { received -= Int64(abandoned.buffer.count) } }
        }
        var clock = RetryClock()
        while true {
            try Task.checkCancellation()
            enum Claim { case work, wait, done }
            let claimed: Claim = lock.withLock {
                if outcome != nil { return .done }
                if let current = connections[id], current.cursor < current.end { return .work }
                if id >= target { connections[id] = nil; return .done }
                // Unknown layout (first request): start at the first missing byte, open-ended.
                guard let blocks = state.blocks, state.total != nil else {
                    // Unknown layout: only the first connection works, until every byte is in.
                    if id != 0 { return .done }
                    if let total = state.total, state.sequential >= total { return .done }
                    connections[id] = Connection(cursor: Int(state.sequential / BlockMap.size), end: Int.max)
                    return .work
                }
                guard !blocks.complete else { return .done }
                let others: [(Int, RegionPlanner.Region)] = connections.compactMap { key, value in key == id ? nil : (key, RegionPlanner.Region(cursor: value.cursor, end: value.end)) }
                guard let (region, shrinks) = RegionPlanner.next(map: blocks, active: others.map { $0.1 }) else {
                    // Others hold the rest. The first connection stays, to take over any part a
                    // connection gives up (throttling, refused ranges), so nothing is left behind.
                    connections[id] = nil
                    return id == 0 ? .wait : .done
                }
                if let shrinks { connections[others[shrinks].0]?.end = region.cursor }
                connections[id] = Connection(cursor: region.cursor, end: region.end)
                return .work
            }
            if claimed == .done { return }
            if claimed == .wait { try await Task.sleep(for: .milliseconds(200)); continue }
            do {
                let progressed = try await fetch(id, signal: &signal)
                if progressed { clock.reset() }
            } catch is ConnectionReleased {
                return
            } catch {
                let problem = TransferProblem.classify(error)
                if case .throttled = problem {
                    let release: Bool = lock.withLock {
                        target = max(1, min(target, connections.count) - 1)
                        guard id >= target else { return false }
                        connections[id] = nil
                        return true
                    }
                    if release { return }
                }
                if problem == .expired || error is FileChanged { throw error }
                guard try await clock.wait(for: problem) else { throw error }
            }
        }
    }

    /// Streams the connection's region; returns whether any block was written.
    private func fetch(_ id: Int, signal: inout AsyncStream<Void>.Continuation?) async throws -> Bool {
        let request: URLRequest = try lock.withLock {
            guard var connection = connections[id] else { throw ConnectionReleased() }
            // A new request starts at the block boundary: bytes of an interrupted block are dropped.
            received -= Int64(connection.buffer.count)
            connection.buffer = Data()
            let refused = wholeOnly || state.rangesRefused == true || (state.done > 0 && !state.strong)
            if refused { connection = Connection(cursor: 0, end: state.blocks?.count ?? Int.max); target = 1 }
            connections[id] = connection
            var request = URLRequest(url: state.url)
            let start = Int64(connection.cursor) * BlockMap.size
            if refused {
                // Asked plainly, as a browser would.
            } else if let total = state.total, connection.end != Int.max {
                let end = min(total, Int64(connection.end) * BlockMap.size) - 1
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            } else if start > 0 || state.ranges || state.total == nil {
                request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
            }
            if request.value(forHTTPHeaderField: "Range") != nil, let tag = DownloadPolicy.strongETag(state.etag) {
                request.setValue(tag, forHTTPHeaderField: "If-Range")
            }
            return request
        }
        let announce = signal
        final class Flags: @unchecked Sendable { var wrote = false, announced = false; var error: Error? }
        let flags = Flags()
        // Keep the first-response gate through pre-header connection errors and
        // retryable refusal statuses. Only an accepted header establishes the layout.
        defer { if flags.announced { signal = nil } }
        try await http.stream(request, media: true) { [self] event in
            switch event {
            case .response(let response):
                do {
                    try accept(response, connection: id, request: request)
                    if let announce { flags.announced = true; announce.yield() }
                } catch { flags.error = error }
                return flags.error == nil && lock.withLock { outcome == nil }
            case .data(let data):
                do { let (more, wrote) = try receive(data, connection: id); if wrote { flags.wrote = true }; return more }
                catch { flags.error = error; return false }
            }
        }
        if let error = flags.error { throw error }
        // A body that ended before the region did.
        let unfinished: Bool = try lock.withLock {
            guard outcome == nil, var connection = connections[id] else { return false }
            if connection.end == Int.max {
                // Unknown length: what is buffered is the end of the file.
                if !connection.buffer.isEmpty, state.total == nil || Int64(connection.cursor) * BlockMap.size + Int64(connection.buffer.count) == state.total {
                    // A failed last write is a storage error, not successful EOF.
                    try writeBlock(&connection)
                    if outcome != nil { return false }
                    flags.wrote = true
                }
                if verifiedThrough > 0 { throw FileChanged() }
                let total = state.total ?? (Int64(connection.cursor) * BlockMap.size + Int64(connection.buffer.count))
                if state.total == nil { state.total = state.sequential; connection.end = connection.cursor; dirty = true }
                connections[id] = connection
                return Int64(connection.cursor) * BlockMap.size < total && connection.cursor < connection.end
            }
            received -= Int64(connection.buffer.count)
            connections[id]?.buffer = Data()
            return connection.cursor < connection.end
        }
        if unfinished { throw TransferInterruption.shortBody }
        return flags.wrote
    }

    /// Checks a response against what the download expects (caller: the HTTP queue).
    private func accept(_ response: HTTPURLResponse, connection id: Int, request: URLRequest) throws {
        try lock.withLock {
            // A primary full-body fallback revokes outstanding range ownership.
            // Late headers (including errors) must not alter the new response.
            guard connections[id] != nil else { throw ConnectionReleased() }
            guard (200..<300).contains(response.statusCode) else {
                if state.ranges, id != 0, response.statusCode == 403 {
                    // Ranges work (a 206 came back): a refusal on an extra connection is the host
                    // limiting connections. This one steps back; the others carry on.
                    target = max(1, min(target, connections.count) - 1)
                    connections[id] = nil
                    throw ConnectionReleased()
                }
                if (400..<500).contains(response.statusCode), ![404, 410, 429].contains(response.statusCode), state.rangesRefused != true,
                   request.value(forHTTPHeaderField: "Range") != nil, !state.ranges {
                    // Some hosts refuse any range ("bytes=0-" gets 416, 403 or 400): from now on
                    // every request asks for the whole file, as a browser would, on one connection.
                    dirty = true
                    state.rangesRefused = true
                    state.ranges = false
                    target = 1
                    if id != 0 { connections[id] = nil; throw ConnectionReleased() }
                    throw TransferInterruption.shortBody
                }
                throw HTTPStatusError(status: response.statusCode, retryAfter: TransferHTTP.retryAfter(response))
            }
            // URLSession decompresses bodies; their Content-Length counts compressed bytes.
            let compressed = response.value(forHTTPHeaderField: "Content-Encoding").map({ !["identity", ""].contains($0.lowercased()) }) == true
            if compressed, response.statusCode == 206 { throw FMError.unsupported("The server compressed a part of the file. Try again with fewer connections.") }
            let mime = response.mimeType?.lowercased()
            let kind = BrowserMediaKind.from(mime: mime)
            if kind.isManifest { try changeKind(to: .manifest(kind)); return }
            if mediaIntent, ["text/html", "application/xhtml+xml"].contains(mime ?? "") { try changeKind(to: .page); return }
            let requested = request.value(forHTTPHeaderField: "Range")
            let start = Int64(connections[id]?.cursor ?? 0) * BlockMap.size
            let tag = DownloadPolicy.strongETag(response.value(forHTTPHeaderField: "ETag"))
            if let expected = request.value(forHTTPHeaderField: "If-Range"), let tag, expected != tag { throw FileChanged() }
            if response.statusCode == 206 {
                let span = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                guard let total = DownloadPolicy.resourceLength(contentRange: span),
                      let range = requested?.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false),
                      range.count == 2, let first = Int64(range[0]), first == start else { throw FMError.invalidData }
                let end = range[1].isEmpty ? total - 1 : Int64(range[1]) ?? -1
                guard end >= start, end < total, DownloadPolicy.contentRange(span, expected: start..<(end + 1), total: total) else { throw FMError.invalidData }
                if let known = state.total, known != total { throw FileChanged() }
                if let expected = request.value(forHTTPHeaderField: "If-Range"), tag != expected { throw FileChanged() }
                if tag == nil { target = 1 }
                if state.total == nil {
                    // First answer: the layout is known now.
                    dirty = true
                    state.total = total
                    state.ranges = true
                    state.blocks = BlockMap(total: total)
                    state.etag = response.value(forHTTPHeaderField: "ETag")
                    state.modified = response.value(forHTTPHeaderField: "Last-Modified")
                    state.mime = mime
                    adoptName(response)
                    if id == 0 { connections[id]?.end = state.blocks?.count ?? 0 }
                    _ = try store(for: state)
                }
                return
            }
            guard response.statusCode == 200 else { throw FMError.invalidData }
            // The server ignored a secondary range; never write its response at
            // a nonzero offset. Other active ranges must finish or yield.
            if id != 0 { target = 1; connections[id] = nil; throw ConnectionReleased() }
            let length = response.expectedContentLength >= 0 && !compressed ? response.expectedContentLength : nil
            if let length, length > DownloadPolicy.maximum { throw FMError.tooLarge }
            if let length, let known = state.total, known != length { throw FileChanged() }
            if let known = state.total, length == nil, state.done > 0, known > 0 { throw FileChanged() }
            if state.done > 0, let expected = DownloadPolicy.strongETag(state.etag), let tag, tag != expected { throw FileChanged() }
            if state.sequential > 0, let length, state.sequential > length { throw FileChanged() }
            let wasSequential = state.blocks == nil && state.sequential > 0
            verifiedThrough = state.claimedExtent
            // From here on ONLY this response can advance verification from zero.
            // Drop old range owners atomically before accepting more callbacks;
            // a late block at a high offset proves nothing about intervening gaps.
            wholeOnly = true
            for (peer, connection) in connections where peer != id { received -= Int64(connection.buffer.count) }
            connections.removeAll(keepingCapacity: true)
            state.ranges = false
            if state.total == nil { state.total = length }
            if state.blocks == nil, !wasSequential { state.blocks = length.map { BlockMap(total: $0) } }
            // A 200 may omit the validator. Do not adopt a new validator for old bytes.
            if verifiedThrough == 0 {
                state.etag = response.value(forHTTPHeaderField: "ETag")
                state.modified = response.value(forHTTPHeaderField: "Last-Modified")
            }
            dirty = true; state.mime = mime
            adoptName(response)
            target = 1
            connections[id] = Connection(cursor: 0, end: length.map { Int(($0 + BlockMap.size - 1) / BlockMap.size) } ?? Int.max)
            _ = try store(for: state)
        }
    }

    /// Sniffing is for a new file, not permission to abandon an already saved partial and
    /// start another kind of job. Called under the transfer lock for both headers and body.
    private func changeKind(to next: FileOutcome) throws {
        guard state.done == 0, durable.done == 0 else { throw FileChanged() }
        outcome = next
    }

    private func adoptName(_ response: HTTPURLResponse) {
        if keepsName { state.name = DownloadPolicy.filename(state.name, mime: response.mimeType); return }
        let raw = response.suggestedFilename.flatMap { $0.isEmpty || $0 == "Unknown" ? nil : $0 } ?? nameHint ?? state.url.lastPathComponent
        state.name = DownloadPolicy.filename(raw, mime: response.mimeType)
    }

    /// Body bytes of a connection (caller: the HTTP queue). Returns whether to keep reading and
    /// whether a block was written.
    private func receive(_ data: Data, connection id: Int) throws -> (Bool, Bool) {
        try lock.withLock {
            // Taken out of the table while it changes, so appending does not copy the buffer
            // (the table would otherwise share its storage); put back on every exit.
            guard outcome == nil, var connection = connections.removeValue(forKey: id) else { return (false, false) }
            defer { connections[id] = connection }
            received += Int64(data.count)
            connection.buffer.append(data)
            var wrote = false
            while connection.cursor < connection.end {
                let length = blockLength(connection.cursor)
                guard let length, connection.buffer.count >= length else { break }
                try writeBlock(&connection, length: length)
                wrote = true
                if outcome != nil { return (false, wrote) }
            }
            if let total = state.total, Int64(connection.cursor) * BlockMap.size >= total { connection.end = connection.cursor }
            // Done, or another connection took the rest of this region (it shrank `end`).
            let more = connection.cursor < connection.end
            if !more { received -= Int64(connection.buffer.count); connection.buffer = Data() }
            return (more, wrote)
        }
    }

    /// The length of block `index`, nil when unknown (sequential download of unknown length).
    private func blockLength(_ index: Int) -> Int? {
        guard let total = state.total else { return Int(BlockMap.size) }
        let start = Int64(index) * BlockMap.size
        guard start < total else { return nil }
        return Int(min(BlockMap.size, total - start))
    }

    /// Writes the block at the connection's cursor (caller holds the lock).
    private func writeBlock(_ connection: inout Connection, length explicit: Int? = nil) throws {
        let length = explicit ?? connection.buffer.count
        if state.blocks == nil, Int64(connection.cursor) > (DownloadPolicy.maximum - Int64(length)) / BlockMap.size { throw FMError.tooLarge }
        let block = connection.buffer.prefix(length)
        if !firstBlockChecked, connection.cursor == 0 {
            firstBlockChecked = true
            let kind = BrowserMediaKind.from(prefix: block)
            if kind.isManifest { try changeKind(to: .manifest(kind)); return }
            if mediaIntent, StreamPayload.looksLikePage(block) { try changeKind(to: .page); return }
            if let container = BrowserMediaKind.containerExtension(block) {
                state.name = DownloadPolicy.filename(state.name, mime: state.mime, container: container)
            }
        }
        let store = try store(for: state)
        let start = Int64(connection.cursor) * BlockMap.size, end = start + Int64(length)
        let skip = state.blocks?.contains(connection.cursor) ?? (start < state.sequential)
        if skip {
            guard let old = try store.read(block: connection.cursor, length: length) else { throw MissingDownloadPayload() }
            guard old.elementsEqual(block) else { throw FileChanged() }
            received -= Int64(length)
        } else {
            try store.write(block: connection.cursor, Data(block))
            if verifiedThrough == 0 {
                if state.blocks != nil { state.blocks?.insert(connection.cursor) } else { state.sequential += Int64(length) }
                dirty = true
            }
        }
        if verifiedThrough > 0, end >= verifiedThrough {
            // Every old block has now agreed with this one response. Only now
            // can the previously missing holes be made part of the durable map.
            if state.blocks != nil { for index in 0...connection.cursor { state.blocks?.insert(index) } }
            verifiedThrough = 0; dirty = true
        }
        connection.buffer.removeFirst(length)
        connection.cursor += 1
    }
}
