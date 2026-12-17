import Foundation
import FileManagerCore

/// Where a direct download writes: 1 MiB blocks at their place (random order with byte
/// ranges), or in order when the server cannot send ranges.
protocol BlockStore: AnyObject, Sendable {
    /// Writes a whole block (the last block of a file may be shorter).
    func write(block: Int, _ data: Data) throws
    /// A written block, for checking that the remote file did not change.
    func read(block: Int, length: Int) throws -> Data?
    func synchronize() throws
    /// Starts over (the remote file changed or cannot be resumed).
    func reset() throws
    func close()
}

final class PlainBlockStore: BlockStore, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var handle: FileHandle?
    init(url: URL) throws {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw FMError.invalidPath }
        }
        handle = try FileHandle(forUpdating: url)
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
    func synchronize() throws { try lock.withLock { try handle?.synchronize() } }
    func reset() throws { try lock.withLock { try handle?.truncate(atOffset: 0) } }
    func close() { lock.withLock { try? handle?.close(); handle = nil } }
    /// Cuts the file to its real length when done.
    func finish(length: Int64) throws { try lock.withLock { try handle?.truncate(atOffset: UInt64(length)); try handle?.synchronize() } }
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
    init(spool: TransferSpool) { self.spool = spool }
    func write(block: Int, _ data: Data) throws {
        guard Int64(block) * BlockMap.size == spool.length else { throw FMError.invalidData }
        try spool.append(data)
    }
    func read(block: Int, length: Int) throws -> Data? { nil }
    func synchronize() throws { try spool.commit() }
    func reset() throws { try spool.truncate(to: 0) }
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
    var strong: Bool { DownloadPolicy.strongETag(etag) != nil }
    var done: Int64 {
        if let blocks, let total {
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

/// A direct download over one or many connections.
///
/// The first request asks for everything from the first missing byte (`Range: bytes=n-`); its
/// response says whether the server sends ranges and how long the file is. With ranges, more
/// connections start on missing runs or take the back half of the largest remaining run, so the
/// file finishes together. Every block is written whole and recorded only after it is on disk.
final class FileTransfer: @unchecked Sendable {
    private struct Connection { var cursor: Int; var end: Int; var buffer = Data() }

    private let http: TransferHTTP
    private let lock = NSLock()
    private var state: FileCheckpoint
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
    private var lastCheckpoint = ContinuousClock.now
    private var firstBlockChecked = false

    init(checkpoint: FileCheckpoint, http: TransferHTTP, connections: Int, mediaIntent: Bool, nameHint: String?, keepsName: Bool = false,
         makeStore: @escaping @Sendable (FileCheckpoint) throws -> BlockStore,
         persist: @escaping @Sendable (FileCheckpoint) -> Void,
         progress: @escaping @Sendable (Int64, Int64?, Int) -> Void) {
        state = checkpoint; self.http = http; target = max(1, min(32, connections)); self.mediaIntent = mediaIntent; self.nameHint = nameHint; self.keepsName = keepsName
        self.makeStore = makeStore; self.persist = persist; self.progress = progress
        received = checkpoint.done
    }

    var checkpoint: FileCheckpoint { lock.withLock { state } }

    func run() async throws -> FileOutcome {
        defer { saveCheckpoint(force: true); lock.withLock { store?.close(); store = nil } }
        if state.total != nil, state.blocks != nil, state.done > 0 {
            // Without byte ranges a file cannot continue where it stopped: it starts over.
            if state.ranges, state.rangesRefused != true { try await verifyResume() } else { lock.withLock { restart() } }
        }
        if let outcome = lock.withLock({ outcome }) { return outcome }
        try await withThrowingTaskGroup(of: Void.self) { group in
            let (signal, continuation) = AsyncStream<Void>.makeStream()
            group.addTask { defer { continuation.finish() }; try await self.worker(0, first: continuation) }
            group.addTask { try await self.ticker() }
            for await _ in signal { break }
            let extra: Int = lock.withLock {
                guard outcome == nil, state.ranges, let blocks = state.blocks, blocks.count - blocks.done >= 4 else { return 0 }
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
        let finished: FileCheckpoint = try lock.withLock {
            if let blocks = state.blocks { guard blocks.complete else { throw TransferInterruption.shortBody } }
            else { guard let total = state.total, state.sequential == total else { throw TransferInterruption.shortBody } }
            try store?.synchronize()
            return state
        }
        return .completed(finished)
    }

    private func ticker() async throws {
        while true {
            try await Task.sleep(for: .milliseconds(500))
            let (bytes, total, count) = lock.withLock { (received, state.total, connections.count) }
            progress(bytes, total, max(1, count))
            saveCheckpoint(force: false)
        }
    }

    /// Writes the store and the checkpoint at most every 5 seconds (forced on stop).
    private func saveCheckpoint(force: Bool) {
        let snapshot: FileCheckpoint? = lock.withLock {
            guard force || ContinuousClock.now - lastCheckpoint >= .seconds(5), let store else { return nil }
            guard (try? store.synchronize()) != nil else { return nil }
            lastCheckpoint = .now
            return state
        }
        if let snapshot { persist(snapshot) }
    }

    // MARK: Resuming

    /// Before reusing bytes, makes sure the remote file is the same: same length, and either the
    /// same strong ETag or the same bytes in a block already saved.
    private func verifyResume() async throws {
        let (url, total, blocks) = lock.withLock { (state.url, state.total ?? 0, state.blocks ?? BlockMap(total: 0)) }
        guard let probeBlock = (blocks.firstGap().map { $0 - 1 }).flatMap({ $0 >= 0 && blocks.contains($0) ? $0 : nil })
                ?? (0..<blocks.count).last(where: { blocks.contains($0) }) else { return }
        let start = Int64(probeBlock) * BlockMap.size
        let length = Int(min(BlockMap.size, total - start))
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(start + Int64(length) - 1)", forHTTPHeaderField: "Range")
        var clock = RetryClock(limit: 6)
        while true {
            do {
                let (data, response) = try await http.fetch(request, limit: length + 1, media: true)
                let span = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                guard response.statusCode == 206, DownloadPolicy.contentRange(span, expected: start..<(start + Int64(length)), total: total) else {
                    // No ranges any more, or another length: the saved part cannot be trusted.
                    lock.withLock { restart() }
                    return
                }
                let tag = response.value(forHTTPHeaderField: "ETag")
                let same = lock.withLock { state.strong && tag == state.etag }
                if !same {
                    let saved = try lock.withLock { try store(for: state).read(block: probeBlock, length: length) }
                    guard let saved, saved == data else { throw FileChanged() }
                    lock.withLock { state.etag = tag; state.modified = response.value(forHTTPHeaderField: "Last-Modified") }
                }
                return
            } catch let error as HTTPStatusError where error.status == 416 {
                lock.withLock { restart() }
                return
            } catch FMError.tooLarge {
                // The host answered the range with the whole file: it no longer sends ranges.
                lock.withLock { state.ranges = false; restart() }
                return
            } catch {
                guard try await clock.wait(for: TransferProblem.classify(error)) else { throw error }
            }
        }
    }

    /// Forgets every saved byte (caller holds the lock).
    private func restart() {
        try? store?.reset()
        state.blocks = state.total.map { BlockMap(total: $0) }
        state.sequential = 0
        received = 0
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
            lock.withLock { connections[id] = nil }
        }
        var clock = RetryClock()
        while !Task.isCancelled {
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
                let active = connections.filter { $0.key != id }.map { RegionPlanner.Region(cursor: $0.value.cursor, end: $0.value.end) }
                let keys = connections.filter { $0.key != id }.map(\.key)
                guard let (region, shrinks) = RegionPlanner.next(map: blocks, active: active) else {
                    // Others hold the rest. The first connection stays, to take over any part a
                    // connection gives up (throttling, refused ranges), so nothing is left behind.
                    connections[id] = nil
                    return id == 0 ? .wait : .done
                }
                if let shrinks { connections[keys[shrinks]]?.end = region.cursor }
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
            guard var connection = connections[id] else { throw CancellationError() }
            // A new request starts at the block boundary: bytes of an interrupted block are dropped.
            received -= Int64(connection.buffer.count)
            connection.buffer = Data()
            let refused = state.rangesRefused == true
            if refused, connection.cursor > 0 {
                // A host without ranges sends the whole file again: start over from byte zero.
                restart()
                connection = Connection(cursor: 0, end: state.blocks?.count ?? Int.max)
            }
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
            // No If-Range: CDNs whose nodes report different ETags would send the whole file every
            // time. Each answer's total length is checked instead, and saved bytes are compared when
            // a download continues later (`verifyResume`).
            return request
        }
        let announce = signal
        signal = nil
        final class Flags: @unchecked Sendable { var wrote = false; var error: Error?; var accepted = false }
        let flags = Flags()
        try await http.stream(request) { [self] event in
            switch event {
            case .response(let response):
                do {
                    try accept(response, connection: id, request: request)
                    flags.accepted = true
                } catch { flags.error = error }
                announce?.yield()
                return flags.error == nil && lock.withLock { outcome == nil }
            case .data(let data):
                do { let (more, wrote) = try receive(data, connection: id); if wrote { flags.wrote = true }; return more }
                catch { flags.error = error; return false }
            }
        }
        if let error = flags.error { throw error }
        // A body that ended before the region did.
        let unfinished: Bool = lock.withLock {
            guard outcome == nil, var connection = connections[id] else { return false }
            if connection.end == Int.max {
                // Unknown length: what is buffered is the end of the file.
                if !connection.buffer.isEmpty, state.total == nil || Int64(connection.cursor) * BlockMap.size + Int64(connection.buffer.count) == state.total {
                    if (try? writeBlock(&connection)) != nil { flags.wrote = true }
                }
                let total = state.total ?? (Int64(connection.cursor) * BlockMap.size + Int64(connection.buffer.count))
                if state.total == nil { state.total = state.sequential; connection.end = connection.cursor }
                connections[id] = connection
                return Int64(connection.cursor) * BlockMap.size < total && connection.cursor < connection.end
            }
            connections[id]?.buffer = Data()
            return connection.cursor < connection.end
        }
        if unfinished { throw TransferInterruption.shortBody }
        return flags.wrote
    }

    /// Checks a response against what the download expects (caller: the HTTP queue).
    private func accept(_ response: HTTPURLResponse, connection id: Int, request: URLRequest) throws {
        try lock.withLock {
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
            if kind.isManifest { outcome = .manifest(kind); return }
            if mediaIntent, ["text/html", "application/xhtml+xml"].contains(mime ?? "") { outcome = .page; return }
            let requested = request.value(forHTTPHeaderField: "Range")
            let start = Int64(connections[id]?.cursor ?? 0) * BlockMap.size
            if response.statusCode == 206 {
                let span = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                guard let total = span.split(separator: "/").last.flatMap({ Int64($0) }), total > 0, total <= DownloadPolicy.maximum,
                      let first = span.dropFirst(6).split(separator: "-").first.flatMap({ Int64($0) }), first == start else {
                    throw FMError.unsupported("The server returned a different part of the file than asked. The download will try again.")
                }
                if let known = state.total, known != total { throw FileChanged() }
                if state.total != nil, let tag = response.value(forHTTPHeaderField: "ETag"), state.etag == nil { state.etag = tag }
                if state.total == nil {
                    // First answer: the layout is known now.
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
            // 200: the whole file from the start.
            if requested != nil, start > 0 || state.blocks?.done ?? 0 > 0 {
                if id != 0 {
                    // Another connection's request was not honoured: leave the rest to the first one.
                    target = 1
                    connections[id] = nil
                    throw ConnectionReleased()
                }
                restart()
            }
            let length = response.expectedContentLength > 0 && !compressed ? response.expectedContentLength : nil
            if let length, let known = state.total, known != length { throw FileChanged() }
            state.ranges = response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true && length != nil && state.rangesRefused != true
            state.total = length
            state.blocks = length.map { BlockMap(total: $0) }
            state.etag = response.value(forHTTPHeaderField: "ETag")
            state.modified = response.value(forHTTPHeaderField: "Last-Modified")
            state.mime = mime
            state.sequential = 0
            adoptName(response)
            target = 1
            connections[id] = Connection(cursor: 0, end: length.map { Int(($0 + BlockMap.size - 1) / BlockMap.size) } ?? Int.max)
            _ = try store(for: state)
        }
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
        let block = connection.buffer.prefix(length)
        if !firstBlockChecked, connection.cursor == 0 {
            firstBlockChecked = true
            let kind = BrowserMediaKind.from(prefix: block)
            if kind.isManifest { outcome = .manifest(kind); return }
            if mediaIntent, StreamPayload.looksLikePage(block) { outcome = .page; return }
            if let container = BrowserMediaKind.containerExtension(block) {
                state.name = DownloadPolicy.filename(state.name, mime: state.mime, container: container)
            }
        }
        let store = try store(for: state)
        let skip = state.blocks?.contains(connection.cursor) == true
        if !skip { try store.write(block: connection.cursor, Data(block)) }
        if state.blocks != nil { state.blocks?.insert(connection.cursor) } else { state.sequential += Int64(length) }
        if state.blocks != nil, state.total != nil, !state.ranges { state.sequential += Int64(length) }
        connection.buffer.removeFirst(length)
        connection.cursor += 1
    }
}
