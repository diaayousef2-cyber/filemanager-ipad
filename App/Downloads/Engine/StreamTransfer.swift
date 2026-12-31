import Foundation
import FileManagerCore

/// How far a stream download has come; saved with its plan so it resumes exactly.
struct StreamProgress: Codable, Sendable {
    struct Track: Codable, Sendable {
        /// Pieces appended to the spool, in plan order.
        var appended = 0
        /// Spool bytes covered by `appended` (a checkpoint truncates to this).
        var length: Int64 = 0
        /// Bytes retained for the next whole, unversioned resource. Never a completed segment.
        var wholePrefix: Int64?
        var retained: Int64? {
            let partial = wholePrefix ?? 0
            guard (0...DownloadPolicy.maximum).contains(length), (0...(DownloadPolicy.maximum - length)).contains(partial) else { return nil }
            return length + partial
        }
        var container: StreamPayload?
        /// Spool offsets where a discontinuity region starts.
        var regions: [Int64] = []
        var lastRegion: Int?
        /// Seconds of media appended.
        var seconds = 0.0
    }
    var tracks: [Track]
    /// Pieces the server no longer has (skipped, so the rest of the video is still saved).
    var missing: Int?
    /// AES keys already fetched, by key index.
    var keys: [Int: Data] = [:]
    init(tracks: Int) { self.tracks = Array(repeating: Track(), count: tracks) }
}

/// Stops a live recording.
final class RecordingControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func finish() { lock.withLock { stopped = true } }
    var finished: Bool { lock.withLock { stopped } }
}

/// Fresh pieces of one track (and the plan's keys with any new ones), from reading its playlist again.
struct StreamRefreshResult: Sendable {
    var pieces: [StreamPlanPiece]
    var keys: [HLSKey]
    var live: Bool
}

/// A part the server no longer has, while the rest still arrives. The person may save the video without it.
struct StreamPieceMissing: LocalizedError {
    var number: Int
    var total: Int
    var errorDescription: String? { "Part \(number) of \(total) is missing on the server. Everything before it is saved: resume to look for it again, or save the video without it." }
}

/// The server kept sending something else for one part.
struct StreamPartRefused: LocalizedError {
    var number: Int, total: Int, reason: String
    var errorDescription: String? { "Part \(number) of \(total) could not be downloaded. \(reason) Everything before it is saved: resume to try again." }
}

struct StreamExpired: LocalizedError {
    var errorDescription: String? { "The video link expired. Open the page again and tap Refresh Link to continue where the download stopped." }
}

/// Downloads a `StreamPlan` into one spool per track, pieces in order. Pieces are fetched over
/// several connections; finished ones wait in memory (bounded) until their turn. Each piece is
/// decrypted, cleaned of disguising prefixes and checked before it is appended. Expired
/// addresses are renewed by reading the playlist again; a live stream is followed until stopped.
///
/// `+Pieces` fetches one piece, `+Renewal` its keys and fresh addresses, `+Live` follows a broadcast.
final class StreamTransfer: @unchecked Sendable {
    typealias Refresh = @Sendable (_ track: Int, _ plan: StreamPlan) async throws -> StreamRefreshResult?

    let http: any FileTransferTransport
    let lock = NSLock()
    var plan: StreamPlan
    var progress: StreamProgress
    var durable: (StreamPlan, StreamProgress)
    var dirty = false, stopping = false
    let spools: [TransferSpool]
    var concurrency: Int
    let recording: RecordingControl?
    let refresh: Refresh
    let persist: @Sendable (StreamPlan, StreamProgress) -> Void
    let report: @Sendable (TransferReport) -> Void
    /// The person agreed to go without parts the server has lost.
    let acceptGaps: Bool
    let coordinator = Coordinator()
    var keyTasks: [Int: (id: UUID, task: Task<Data, Error>)] = [:]
    let checkpointInterval: Duration
    var lastCheckpoint = ContinuousClock.now
    /// Bytes of pieces that are on their way, and everything read in this run.
    var arriving: Int64 = 0, transferred: Int64 = 0
    /// When a piece last arrived whole: the link and the host still work.
    var lastSuccess: ContinuousClock.Instant?
    var lastSlowdown: ContinuousClock.Instant?
    /// A part arrived only when asked for without a range: the others are asked for that way at once.
    var avoidsRanges = false
    let ceiling: Int
    var weights: (revision: UUID?, tracks: [Weight]) = (nil, [])
    var steady = 0, slot = 0, running = 0
    let limits: StreamInputLimits

    init(plan: StreamPlan, progress: StreamProgress, http: any FileTransferTransport, spools: [TransferSpool], connections: Int, recording: RecordingControl?,
         checkpointInterval: Duration = .seconds(10), limits: StreamInputLimits = .standard, acceptGaps: Bool = false, refresh: @escaping Refresh, persist: @escaping @Sendable (StreamPlan, StreamProgress) -> Void,
         report: @escaping @Sendable (TransferReport) -> Void) {
        self.plan = plan; self.progress = progress; durable = (plan, progress); self.http = http; self.spools = spools
        self.checkpointInterval = checkpointInterval; self.limits = limits
        ceiling = max(1, min(32, connections)); concurrency = ceiling; self.acceptGaps = acceptGaps; self.recording = recording; self.refresh = refresh; self.persist = persist; self.report = report
    }

    /// Callers persist this even on an I/O error. It must never pair a newer
    /// segment count with older, incomplete spool bytes.
    var snapshot: (StreamPlan, StreamProgress) { lock.withLock { durable } }

    func run() async throws -> (StreamPlan, StreamProgress) {
        try Task.checkCancellation()
        guard !spools.isEmpty, spools.count <= 256, spools.count == plan.tracks.count,
              progress.tracks.count == plan.tracks.count else { throw FMError.invalidData }
        try validateInput()
        guard zip(spools, progress.tracks).allSatisfy({ spool, state in state.retained.map { spool.length >= $0 } == true }) else { throw FMError.invalidData }
        for (index, spool) in spools.enumerated() {
            let state = progress.tracks[index], pieces = plan.tracks[index].pieces
            guard (0...pieces.count).contains(state.appended), (0...DownloadPolicy.maximum).contains(state.length),
                  state.seconds.isFinite, state.seconds >= 0, let retained = state.retained, spool.length >= retained else { throw FMError.invalidData }
            // Shrink an unacknowledged tail. Never extend a missing prefix with zeros.
            if spool.length != retained { try spool.truncate(to: retained) }
        }
        let pulse = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                report(lock.withLock { measure() })
            }
        }
        defer { pulse.cancel() }
        do {
            try await withTaskCancellationHandler {
                while true {
                    try Task.checkCancellation()
                    try await downloadAvailable()
                    guard plan.live, let recording, !recording.finished else { break }
                    let more = try await followLive(recording)
                    if !more { break }
                }
                try Task.checkCancellation()
            } onCancel: {
                // Shared fetches/renewals are unstructured tasks. Cancelling their
                // callers does not wake their connectivity waits or backoff timers.
                let requests = lock.withLock { stopping = true; return keyTasks.values.map { $0.task } }
                for request in requests { request.cancel() }
                coordinator.stop()
            }
        } catch {
            try checkpoint(force: true)
            throw error
        }
        try checkpoint(force: true)
        return snapshot
    }

    /// Check persisted indexes and arithmetic before a worker or a status calculation uses them.
    /// Plan scanning is off the list-rendering path. An invalid record never authorizes altering its spool.
    func validateInput() throws { try Self.validateInput(plan: plan, progress: progress) }

    static func validateInput(plan: StreamPlan, progress: StreamProgress) throws {
        guard (1...256).contains(plan.tracks.count), progress.tracks.count == plan.tracks.count,
              (progress.missing ?? 0) >= 0 else { throw FMError.invalidData }
        var count = 0
        for (index, track) in plan.tracks.enumerated() {
            let state = progress.tracks[index]
            guard track.pieces.count <= DownloadPlanJournal.maxPieces - count, (0...track.pieces.count).contains(state.appended),
                  let retained = state.retained, retained == state.length || (state.appended < track.pieces.count && track.pieces[state.appended].wholeResource == true),
                  state.seconds.isFinite, state.seconds >= 0,
                  state.lastRegion.map({ (0...Int(UInt32.max)).contains($0) }) ?? true else { throw FMError.invalidData }
            var last: Int64 = -1
            for offset in state.regions {
                guard offset >= 0, offset >= last, offset <= state.length else { throw FMError.invalidData }
                last = offset
            }
            count += track.pieces.count
            try Self.validate(pieces: track.pieces, role: track.role, keys: plan.keys)
        }
        guard progress.keys.allSatisfy({ plan.keys.indices.contains($0.key) && $0.value.count == 16 }) else { throw FMError.invalidData }
    }

    static func validate(pieces: [StreamPlanPiece], role: StreamTrackPlan.Role, keys: [HLSKey]) throws {
        guard pieces.count <= DownloadPlanJournal.maxPieces, keys.count <= DownloadPlanJournal.maxPieces else { throw FMError.tooLarge }
        // One TiB per input/output track, not per download. Keeps sums and offsets representable.
        var advertised: Int64 = 0
        for piece in pieces {
            guard piece.duration.isFinite, (0...1_000_000_000).contains(piece.duration), (0...Int(UInt32.max)).contains(piece.region),
                  piece.key.map(keys.indices.contains) ?? true else { throw FMError.invalidData }
            let range = try StreamBodyWindow.range(piece.range)
            if let total = piece.resourceLength {
                guard (1...DownloadPolicy.maximum).contains(total), range.map({ $0.upperBound <= total }) ?? true else { throw FMError.invalidData }
            }
            if let condition = piece.rangeCondition {
                guard piece.resourceLength != nil, range != nil, condition.utf8.count <= 1024, !condition.isEmpty,
                      condition.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else { throw FMError.invalidData }
            }
            if piece.wholeResource == true {
                guard role != .subtitle, range == nil, piece.rangeCondition == nil, piece.key == nil, !piece.isInit else { throw FMError.invalidData }
            }
            let amount = range.map({ $0.upperBound - $0.lowerBound }) ?? (piece.resourceLength ?? 0)
            guard amount <= DownloadPolicy.maximum - advertised else { throw FMError.tooLarge }; advertised += amount
        }
    }

    /// How far it is. Ranges say their size; elsewhere the size of what is still to come is estimated from
    /// what has arrived of the same track, second for second. (Lock held.)
    private func measure() -> TransferReport {
        if weights.revision != plan.journalRevision || weights.tracks.count != plan.tracks.count {
            weights = (plan.journalRevision, plan.tracks.map { track in
                var weight = Weight()
                for piece in track.pieces where !piece.isInit {
                    weight.seconds += piece.duration; weight.bytes += piece.range?.length ?? 0
                    if piece.range == nil { weight.ranged = false }
                }
                return weight
            })
        }
        var done = 0, total = 0, bytes: Int64 = 0, expected = 0.0, known = !plan.live
        for (index, state) in progress.tracks.enumerated() {
            let weight = weights.tracks[index]
            done += state.appended; total += plan.tracks[index].pieces.count; bytes += state.retained ?? 0
            if weight.ranged, weight.bytes > 0 { expected += Double(max(weight.bytes, state.length)) }
            else if state.seconds > 0, state.length > 0 { expected += Double(state.length) * max(1, weight.seconds / state.seconds) }
            else if plan.tracks[index].role != .subtitle, !plan.tracks[index].pieces.isEmpty { known = false }
        }
        let arrived = bytes + arriving
        var answer = TransferReport(received: arrived, total: nil, connections: max(1, running), transferred: transferred, pieces: (done, total))
        if known, expected > 0, expected < Double(DownloadPolicy.maximum) {
            answer.fraction = min(done == total ? 1 : 0.995, Double(arrived) / expected)
            answer.total = max(arrived, Int64(expected))
        }
        return answer
    }
    /// What the pieces of a track add up to.
    struct Weight { var bytes: Int64 = 0, seconds = 0.0, ranged = true }

    /// Pieces arrive well again: one more at a time, up to what was asked for. (Lock held.)
    private func quicken() {
        steady += 1
        if steady >= 24, concurrency < ceiling { concurrency += 1; steady = 0 }
    }

    // MARK: Scheduling

    struct Ticket: Sendable {
        var track: Int, index: Int, bytes: Int
        /// What it is expected to take of the memory for waiting pieces.
        var charge: Int
        var large: Bool, retry: Bool, whole: Bool
    }
    enum PieceResult: Sendable { case ready(Data), needsRoom, appended }
    private final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [(Int, Int, PieceResult)] = []
        func put(_ track: Int, _ index: Int, _ result: PieceResult) { lock.withLock { list.append((track, index, result)) } }
        func take() -> (Int, Int, PieceResult)? { lock.withLock { list.isEmpty ? nil : list.removeFirst() } }
    }

    func downloadAvailable() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            lock.withLock { running = 0; arriving = 0 }
            // Pieces are left here, not returned by their tasks: an optimized build (seen with Swift 6.4.3 for
            // Windows) handed such values back damaged, and a stream then ended one piece short.
            let arrivals = Arrivals()
            var charged = 0, largeInFlight = false
            // What each piece on its way was charged; nothing for a large one.
            var charges: [[Int: Int]] = Array(repeating: [:], count: plan.tracks.count)
            var next = lock.withLock { progress.tracks.map(\.appended) }
            var waiting: [[Int: Data]] = Array(repeating: [:], count: next.count)
            var deferred: [Set<Int>] = Array(repeating: [], count: next.count)
            // The largest piece of each track so far. One that does not say its size is expected to be at most twice as
            // large: counted at the most it may be, six of them would fill the memory, whatever the settings say.
            var largest = Array(repeating: 0, count: next.count)
            func schedule() throws {
                while true {
                    let ticket: Ticket? = try lock.withLock {
                        guard running < concurrency else { return nil }
                        var best: (ticket: Ticket, seconds: Double)?
                        for track in plan.tracks.indices {
                            let frontier = progress.tracks[track].appended
                            let retry = deferred[track].contains(frontier)
                            let index = retry ? frontier : next[track]
                            guard index < plan.tracks[track].pieces.count,
                                  index - frontier < max(4, concurrency * 2) else { continue }
                            let candidate = plan.tracks[track].pieces[index], whole = candidate.wholeResource == true
                            let span = try StreamBodyWindow.range(candidate.range)
                            let amount = span.map { $0.upperBound - $0.lowerBound } ?? Int64(limits.piece)
                            guard amount <= Int64(limits.exceptional) else { throw FMError.tooLarge }
                            let large = whole || retry || amount > Int64(limits.piece)
                            if large {
                                guard !largeInFlight, index == frontier else { continue }
                            }
                            let charge = span == nil && largest[track] > 0 ? min(Int(amount), max(1 << 20, largest[track] * 2)) : Int(amount)
                            if !large, charge > limits.pool - charged { continue }
                            let ticket = Ticket(track: track, index: index, bytes: large ? limits.exceptional : charge, charge: large ? 0 : charge, large: large, retry: retry, whole: whole)
                            let seconds = progress.tracks[track].seconds
                            if best == nil || seconds < best!.seconds { best = (ticket, seconds) }
                        }
                        return best?.ticket
                    }
                    guard let ticket else { return }
                    if ticket.retry { deferred[ticket.track].remove(ticket.index) } else { next[ticket.track] += 1 }
                    lock.withLock { running += 1 }
                    if ticket.large { largeInFlight = true } else { charged += ticket.charge; charges[ticket.track][ticket.index] = ticket.charge }
                    group.addTask {
                        if ticket.whole {
                            try await self.appendWhole(track: ticket.track, index: ticket.index)
                            arrivals.put(ticket.track, ticket.index, .appended)
                            return
                        }
                        if ticket.large {
                            try await StreamOversizeLane.shared.perform {
                                let data = try await self.piece(ticket.track, ticket.index, limit: ticket.bytes)
                                try Task.checkCancellation()
                                try self.append(data, track: ticket.track, at: ticket.index)
                            }
                            arrivals.put(ticket.track, ticket.index, .appended)
                            return
                        }
                        do { arrivals.put(ticket.track, ticket.index, .ready(try await self.piece(ticket.track, ticket.index, limit: ticket.bytes))) }
                        catch is StreamBodyNeedsRoom { arrivals.put(ticket.track, ticket.index, .needsRoom) }
                    }
                }
            }
            try schedule()
            while try await group.next() != nil {
                guard let (track, index, result) = arrivals.take() else { throw FMError.invalidData }
                lock.withLock { running -= 1; quicken() }
                if let held = charges[track].removeValue(forKey: index) { charged -= held } else { largeInFlight = false }
                switch result {
                case .needsRoom: deferred[track].insert(index)
                case .ready(let data):
                    waiting[track][index] = data; charged += data.count; largest[track] = max(largest[track], data.count)
                case .appended: break
                }
                while true {
                    let frontier = lock.withLock { progress.tracks[track].appended }
                    guard let ready = waiting[track].removeValue(forKey: frontier) else { break }
                    charged -= ready.count
                    try append(ready, track: track, at: frontier)
                }
                try checkpoint(force: false)
                try schedule()
            }
            // Do not accidentally finalize a partial recording if scheduling could not progress.
            guard lock.withLock({ plan.tracks.indices.allSatisfy { progress.tracks[$0].appended == plan.tracks[$0].pieces.count } })
            else { throw FMError.invalidData }
        }
    }

    static func subtitleFrame(bytes: Int, region: Int) -> Data {
        var frame = Data(capacity: 8)
        for value in [UInt32(clamping: bytes), UInt32(clamping: region)] {
            frame.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
        }
        return frame
    }

    /// Appends the next piece of `track` (in order).
    func append(_ data: Data, track: Int, at index: Int) throws {
        try lock.withLock {
            guard progress.tracks[track].appended == index else { throw FMError.invalidData }
            let piece = plan.tracks[track].pieces[index]
            let spool = spools[track]
            if plan.tracks[track].role == .subtitle {
                // Subtitle pieces keep their bounds and region: [length][region][bytes].
                try spool.append(Self.subtitleFrame(bytes: data.count, region: piece.region))
                try spool.append(data)
            } else {
                if let last = progress.tracks[track].lastRegion, piece.region != last { progress.tracks[track].regions.append(spool.length) }
                try spool.append(data)
            }
            progress.tracks[track].lastRegion = piece.region
            progress.tracks[track].appended += 1
            progress.tracks[track].length = spool.length
            dirty = true
            progress.tracks[track].seconds += piece.duration
            arriving = max(0, arriving - Int64(data.count))
        }
    }

    /// Only commit tracks with newly appended segments. Publish the map only
    /// after *all* of their syncs succeed, and register it while still ordered.
    func checkpoint(force: Bool) throws {
        try lock.withLock {
            guard dirty, force || ContinuousClock.now - lastCheckpoint >= checkpointInterval else { return }
            try validateInput()
            guard zip(spools, progress.tracks).allSatisfy({ spool, state in state.retained.map { spool.length >= $0 } == true }) else { throw FMError.invalidData }
            for (index, spool) in spools.enumerated() where progress.tracks[index].appended != durable.1.tracks[index].appended || progress.tracks[index].wholePrefix != durable.1.tracks[index].wholePrefix {
                // append() can fail partway through a segment: extra spool bytes
                // must never get credited to the last complete segment.
                guard try spool.commit() == progress.tracks[index].retained else { throw FMError.invalidData }
            }
            durable = (plan, progress)
            persist(plan, progress)
            dirty = false
            lastCheckpoint = .now
        }
    }
}
