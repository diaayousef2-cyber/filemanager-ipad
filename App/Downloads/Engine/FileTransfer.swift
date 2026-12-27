import Foundation
import FileManagerCore

enum FileOutcome {
    case completed(FileCheckpoint)
    /// The address is an HLS or DASH manifest: download it as a stream.
    case manifest(BrowserMediaKind)
    /// A web page came back where media was expected.
    case page
}

struct FileChanged: LocalizedError {
    /// A new address that does not lead to the file the download began with.
    var relinked = false
    var errorDescription: String? {
        relinked ? "The new link leads to a different file. What was downloaded is kept: try another link, or restart to download this one."
            : "The file changed on the server since the download started. Restart it to get the new version."
    }
}

/// What a running transfer says about itself, twice a second.
struct TransferReport: Sendable {
    var received: Int64
    var total: Int64?
    var connections = 1
    /// Everything read from the network in this run: it never falls, so speed is measured with it.
    var transferred: Int64 = 0
    /// How far it is when bytes alone do not tell (streams).
    var fraction: Double?
    var pieces: (done: Int, total: Int)?
    /// The name the server gave, and whether a stop costs nothing.
    var name: String?
    var resumable: Bool?
    /// Span of the source replay (not newly saved bytes); absent outside identity validation.
    var checking: (offset: Int64, span: Int64)?
}

/// A direct transfer can be driven by the real URLSession or a deterministic
/// stream of HTTP events. Callbacks for one request are serialized.
protocol FileTransferTransport: Sendable {
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws
    func fetch(_ request: URLRequest, limit: Int, media: Bool) async throws -> (Data, HTTPURLResponse)
    /// `lane` numbers the connection: each gets a real one of its own.
    func stream(_ request: URLRequest, lane: Int, patience: Double, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws
}
extension FileTransferTransport {
    func stream(_ request: URLRequest, lane: Int, patience: Double, receive: @escaping @Sendable (TransferHTTP.Event) -> Bool) async throws {
        try await stream(request, media: true, receive: receive)
    }
}
extension TransferHTTP: FileTransferTransport {
    func stream(_ request: URLRequest, media: Bool, receive: @escaping @Sendable (Event) -> Bool) async throws {
        try await stream(request, media: media, lane: 0, receive: receive)
    }
    func stream(_ request: URLRequest, lane: Int, patience: Double, receive: @escaping @Sendable (Event) -> Bool) async throws {
        try await stream(request, media: true, lane: lane, patience: patience, receive: receive)
    }
}

/// A direct download over one or many connections.
///
/// The first request asks for everything (`Range: bytes=0-`); its answer says whether the server sends ranges
/// and how long the file is. With ranges, more connections start on missing runs or take over part of the run
/// that would finish last, so fast connections help slow ones and the file finishes together; the very last
/// blocks are raced. Bytes of a dropped connection are kept, a server that allows fewer connections gets fewer
/// (and is asked again later), and a connection far slower than the others is made anew.
///
/// Every block is written whole and recorded only after it is on disk. Bytes of two versions of a file never
/// mix: each answer must describe the version the download began with, and where the server gives nothing to
/// tell versions apart, a single response supplies the file and checks all retained bytes on resume.
///
/// This file has the frame; `+Lanes` who downloads what, `+Answers` what a server may answer, `+Bytes` writing.
final class FileTransfer: @unchecked Sendable {
    /// One connection. Everything in it is guarded by the transfer's lock.
    final class Lane {
        let id: Int
        /// The run of blocks it works on, and the block where the request it has out ends.
        var cursor = 0, end = 0, reach = 0
        var active = false
        /// Bytes of block `cursor`.
        var buffer = Data()
        /// What is left of the part the server announced, however the work is split meanwhile.
        var answerRemaining: Int64?
        /// How far a response for the whole file has come: one that always ends at the same byte is no progress.
        var wholeHighWater: Int64 = 0
        /// Counts requests: events of an older one are ignored.
        var run = 0
        /// A request is out, and it was answered.
        var open = false, answered = false
        /// Repeats the last block of a slower connection.
        var racing = false
        var bytes: Int64 = 0, rated: Int64 = 0
        var rate = 0.0
        var heard = 0.0, opened = 0.0, restUntil = 0.0
        var restarts = 0
        /// Ended on purpose, to be made anew.
        var dropped = false
        var cancel: (@Sendable () -> Void)?
        init(_ id: Int) { self.id = id }
        var remaining: Int { max(0, end - cursor) }
    }
    /// The connection's part was given up or taken over; it may look for another.
    struct LaneEnded: Error {}
    /// Something speaks against the saved bytes, but not clearly: compare them before going on.
    struct Recheck: Error {}

    let http: any FileTransferTransport
    let lock = NSLock()
    var state: FileCheckpoint
    /// Only this snapshot can be advertised as resumable. A failed sync must
    /// not publish the newer in-memory block map through the error path.
    var durable: FileCheckpoint
    var dirty = false
    var store: BlockStore?
    let makeStore: @Sendable (FileCheckpoint) throws -> BlockStore
    private let persist: @Sendable (FileCheckpoint) -> Void
    private let progress: @Sendable (TransferReport) -> Void
    let mediaIntent: Bool
    /// The address or the name promises a film, a picture, an archive, a program: a web page in its place is the server's
    /// way of saying no, however it calls it.
    let expectsFile: Bool
    let nameHint: String?
    /// The name is already right: the server's own ("videoplayback") says less.
    let keepsName: Bool
    let pageFileStem: String?
    let connections: Int
    private let checkpointInterval: Duration
    private var lastCheckpoint = ContinuousClock.now

    var lanes: [Lane] = []
    var outcome: FileOutcome?
    /// How many connections may work now, and when one more may be tried.
    var target: Int
    var raiseAt = 0.0, cooldown = 30.0
    var transferred: Int64 = 0
    var lastBytes = 0.0
    /// Where redirects ended: later connections go there directly.
    var resolved: URL?
    var firstBlockChecked = false
    /// About the best speed a connection has had here, for judging the others when few are left.
    var pace = 0.0
    var wrongAnswers = 0
    // Without ranges a retry comes from ONE full response. Keep the old map until every claimed byte,
    // including late sparse blocks, compares equal. Bytes written into unclaimed gaps are not checkpointed yet.
    var verifiedThrough: Int64 = 0
    var wholeOnly = false
    private var generation = NetworkMonitor.shared.generation

    init(checkpoint: FileCheckpoint, http: any FileTransferTransport, connections: Int, mediaIntent: Bool, nameHint: String?, keepsName: Bool = false, pageFileStem: String? = nil,
         checkpointInterval: Duration = .seconds(10), makeStore: @escaping @Sendable (FileCheckpoint) throws -> BlockStore,
         persist: @escaping @Sendable (FileCheckpoint) -> Void, progress: @escaping @Sendable (TransferReport) -> Void) {
        var checkpoint = checkpoint
        checkpoint.tidyTails()
        state = checkpoint; durable = checkpoint; self.http = http; self.connections = DownloadPolicy.connections(connections); target = self.connections
        expectsFile = Self.promisesFile([checkpoint.url.lastPathComponent, nameHint ?? "", checkpoint.name])
        self.mediaIntent = mediaIntent; self.nameHint = nameHint; self.keepsName = keepsName; self.pageFileStem = pageFileStem; self.checkpointInterval = checkpointInterval
        self.makeStore = makeStore; self.persist = persist; self.progress = progress
    }

    static func promisesFile(_ names: [String]) -> Bool {
        names.contains { name in
            switch DownloadCategory(name: name) {
            case .video, .audio, .image, .archive, .app: true
            case .document: name.lowercased().hasSuffix(".pdf")
            case .other: false
            }
        }
    }

    var checkpoint: FileCheckpoint { lock.withLock { durable } }

    func run() async throws -> FileOutcome {
        defer { lock.withLock { store?.close(); store = nil } }
        let result: FileOutcome
        do { result = try await transfer() }
        catch is FileChanged {
            // New response metadata may describe a replacement entity. Do not commit a mixed
            // name, total or bitmap over the last verified checkpoint on this failure path.
            throw FileChanged(relinked: lock.withLock { durable.relinked == true })
        } catch {
            // On cancellation save exactly the bytes that reached stable storage.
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
        if state.complete, state.relinked != true { return .completed(state) }
        // A validator belongs to one URL. Length and a few matching prefixes cannot rule out
        // an interior replacement, and a different URL may reuse the same ETag for other bytes.
        if state.saved > 0 && (state.relinked == true || state.total == nil || state.blocks == nil || !state.ranges || state.rangesRefused == true)
            || (state.total != nil && Self.validator(state.entity) == nil) { wholeOnly = true }
        do { try await runLanes() }
        catch is Recheck {
            // Conflicting validators in parallel responses: cancel their lanes, then compare ALL
            // retained blocks with one streamed representation before any new claim is published.
            lock.withLock { wholeOnly = true; for lane in lanes { lane.buffer = Data() } }
            try await runLanes()
        }
        if let outcome = lock.withLock({ outcome }) { return outcome }
        try Task.checkCancellation()
        let finished: FileCheckpoint = try lock.withLock {
            guard state.complete else { throw TransferInterruption.shortBody }
            state.relinked = nil; state.tails = nil
            return state
        }
        return .completed(finished)
    }

    private func runLanes() async throws {
        let made = (0..<connections).map(Lane.init)
        let ready: Bool = lock.withLock {
            lanes = made; target = connections
            // A layout known from an earlier run needs no first answer to share the work.
            return state.total != nil && state.blocks != nil && state.ranges && !wholeOnly
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            let (signal, continuation) = AsyncStream<Void>.makeStream()
            group.addTask { defer { continuation.finish() }; try await self.work(made[0], ready: continuation) }
            group.addTask { try await self.tick() }
            if !ready { for await _ in signal { break } }
            let extra: Int = lock.withLock {
                guard outcome == nil, !wholeOnly, state.ranges, let blocks = state.blocks, blocks.count - blocks.done >= 3 else { return 0 }
                return connections - 1
            }
            for lane in made.dropFirst().prefix(extra) { group.addTask { try await self.work(lane, ready: nil) } }
            var left = 1 + extra
            while left > 0 {
                try await group.next()
                left -= 1
            }
            group.cancelAll()
        }
    }

    // MARK: Twice a second

    private func tick() async throws {
        while true {
            try await Task.sleep(for: .milliseconds(500))
            let (report, drops) = lock.withLock { () -> (TransferReport, [@Sendable () -> Void]) in (measure(), supervise()) }
            for drop in drops { drop() }
            progress(report)
            try saveCheckpoint(force: false)
        }
    }

    private func measure() -> TransferReport {
        var working = 0, received = state.done, best = 0.0
        for lane in lanes {
            let fresh = lane.bytes - lane.rated
            lane.rated = lane.bytes
            guard lane.active, lane.open else { lane.rate = 0; continue }
            lane.rate = lane.rate > 0 ? lane.rate * 0.6 + Double(fresh) * 2 * 0.4 : Double(fresh) * 2
            if lane.answered { working += 1; best = max(best, lane.rate) }
            if !lane.racing, verifiedThrough == 0 { received += Int64(lane.buffer.count) }
        }
        pace = max(pace * 0.99, best)
        let offset: Int64 = verifiedThrough > 0 ? min(verifiedThrough, Int64(lanes.first?.cursor ?? 0) * BlockMap.size) : 0
        return TransferReport(received: min(received, state.total ?? .max), total: state.total, connections: max(1, working), transferred: transferred,
                              name: state.name, resumable: state.total == nil && state.rangesRefused != true && !wholeOnly ? nil : state.ranges && state.rangesRefused != true,
                              checking: verifiedThrough > 0 ? (offset, verifiedThrough) : nil)
    }

    /// Connections to make anew, and more of them once the server may have changed its mind. (Lock held.)
    private func supervise() -> [@Sendable () -> Void] {
        let now = RateLimiter.clock()
        if target < connections, now >= raiseAt { target += 1; raiseAt = now + cooldown }
        var drops: [Lane] = []
        let moved = NetworkMonitor.shared.generation
        if moved != generation {
            generation = moved
            // Connections made on the network before this one say nothing more, but do not end either.
            drops = lanes.filter { $0.open && now - $0.heard > 1.5 }
        } else {
            // A request nobody answers while the server is known to answer: ask again, do not wait it out.
            drops = lanes.filter { $0.open && !$0.answered && $0.restarts < 3 && pace > 0 && now - $0.opened > 8 }
            let rates = lanes.filter { $0.active && $0.answered && $0.rate > 0 }.map(\.rate).sorted()
            if rates.count >= 3 {
                let usual = rates[rates.count / 2]
                for lane in lanes where lane.open && lane.answered && !lane.racing && lane.restarts < 3 && now - lane.opened > 10 && lane.rate < usual / 5 {
                    if lane.rate == 0 || Double(lane.remaining) * Double(BlockMap.size) / lane.rate > 10 { drops.append(lane); break }
                }
            }
        }
        for lane in drops { lane.dropped = true; lane.restarts += 1 }
        return drops.compactMap(\.cancel)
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

    // MARK: For the details screen

    /// Which parts of the file are there, and where each connection works.
    func map(cells: Int) -> TransferMap {
        lock.withLock {
            var map = TransferMap()
            map.resumable = state.ranges && state.rangesRefused != true
            guard let blocks = state.blocks, let total = state.total, total > 0, blocks.count > 0 else { return map }
            map.cells = blocks.shares(cells: cells)
            let count = Double(blocks.count)
            map.lanes = lanes.filter(\.active).map { lane in
                TransferMap.Lane(id: lane.id, start: (Double(lane.cursor) + Double(lane.buffer.count) / Double(BlockMap.size)) / count, end: Double(min(lane.end, blocks.count)) / count,
                                 rate: lane.rate, bytes: lane.bytes, reading: lane.open && lane.answered)
            }
            return map
        }
    }
}

/// A picture of a running download for its details screen.
struct TransferMap: Equatable, Sendable {
    struct Lane: Identifiable, Equatable, Sendable {
        var id: Int
        /// Where it reads and where its part ends, as shares of the file.
        var start: Double, end: Double
        var rate: Double
        var bytes: Int64
        /// Connected and answered; otherwise connecting or waiting.
        var reading: Bool
    }
    /// The written share of equal parts of the file.
    var cells: [Float] = []
    var lanes: [Lane] = []
    var resumable: Bool?
}
