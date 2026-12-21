import Foundation
import FileManagerCore

/// How far a stream download has come; saved with its plan so it resumes exactly.
struct StreamProgress: Codable, Sendable {
    struct Track: Codable, Sendable {
        /// Pieces appended to the spool, in plan order.
        var appended = 0
        /// Spool bytes covered by `appended` (a checkpoint truncates to this).
        var length: Int64 = 0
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

struct StreamExpired: LocalizedError {
    var errorDescription: String? { "The video link expired. Open the page again and tap Refresh Link to continue where the download stopped." }
}

/// Downloads a `StreamPlan` into one spool per track, pieces in order. Pieces are fetched over
/// several connections; finished ones wait in memory (bounded) until their turn. Each piece is
/// decrypted, cleaned of disguising prefixes and checked before it is appended. Expired
/// addresses are renewed by reading the playlist again; a live stream is followed until stopped.
final class StreamTransfer: @unchecked Sendable {
    typealias Refresh = @Sendable (_ track: Int, _ plan: StreamPlan) async throws -> StreamRefreshResult?

    private let http: TransferHTTP
    private let lock = NSLock()
    private var plan: StreamPlan
    private var progress: StreamProgress
    private var durable: (StreamPlan, StreamProgress)
    private var dirty = false, stopping = false
    private let spools: [TransferSpool]
    private var concurrency: Int
    private let recording: RecordingControl?
    private let refresh: Refresh
    private let persist: @Sendable (StreamPlan, StreamProgress) -> Void
    private let report: @Sendable (_ done: Int, _ total: Int, _ bytes: Int64, _ connections: Int) -> Void
    private let coordinator = Coordinator()
    private let checkpointInterval: Duration
    private var lastCheckpoint = ContinuousClock.now
    private var received: Int64 = 0
    /// When a piece last arrived whole: the link and the host still work.
    private var lastSuccess: ContinuousClock.Instant?
    private var lastSlowdown: ContinuousClock.Instant?
    private let limits: StreamInputLimits

    init(plan: StreamPlan, progress: StreamProgress, http: TransferHTTP, spools: [TransferSpool], connections: Int, recording: RecordingControl?,
         checkpointInterval: Duration = .seconds(5), limits: StreamInputLimits = .standard, refresh: @escaping Refresh, persist: @escaping @Sendable (StreamPlan, StreamProgress) -> Void,
         report: @escaping @Sendable (Int, Int, Int64, Int) -> Void) {
        self.plan = plan; self.progress = progress; durable = (plan, progress); self.http = http; self.spools = spools
        self.checkpointInterval = checkpointInterval; self.limits = limits
        concurrency = max(1, min(16, connections)); self.recording = recording; self.refresh = refresh; self.persist = persist; self.report = report

    }

    /// Callers persist this even on an I/O error. It must never pair a newer
    /// segment count with older, incomplete spool bytes.
    var snapshot: (StreamPlan, StreamProgress) { lock.withLock { durable } }

    func run() async throws -> (StreamPlan, StreamProgress) {
        try Task.checkCancellation()
        guard !spools.isEmpty, spools.count <= 256, spools.count == plan.tracks.count,
              progress.tracks.count == plan.tracks.count else { throw FMError.invalidData }
        var known: Int64 = 0
        for (index, spool) in spools.enumerated() {
            let state = progress.tracks[index], pieces = plan.tracks[index].pieces
            guard (0...pieces.count).contains(state.appended), (0...DownloadPolicy.maximum).contains(state.length),
                  state.seconds.isFinite, state.seconds >= 0, spool.length >= state.length else { throw FMError.invalidData }
            // Shrink an unacknowledged tail. Never extend a missing prefix with zeros.
            if spool.length != state.length { try spool.truncate(to: state.length) }
            known += state.length
        }
        lock.withLock { received = known }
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

    // MARK: Scheduling

    private struct Ticket: Sendable {
        var track: Int, index: Int, bytes: Int
        var large: Bool, retry: Bool
    }
    private enum PieceResult: Sendable { case ready(Data), needsRoom, appended }

    private func downloadAvailable() async throws {
        try await withThrowingTaskGroup(of: (Ticket, PieceResult).self) { group in
            var running = 0, charged = 0, largeInFlight = false
            var next = lock.withLock { progress.tracks.map(\.appended) }
            var waiting: [[Int: Data]] = Array(repeating: [:], count: next.count)
            var deferred: [Set<Int>] = Array(repeating: [], count: next.count)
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
                            let span = try StreamBodyWindow.range(plan.tracks[track].pieces[index].range)
                            let amount = span.map { $0.upperBound - $0.lowerBound } ?? Int64(limits.piece)
                            guard amount <= Int64(limits.exceptional) else { throw FMError.tooLarge }
                            let large = retry || amount > Int64(limits.piece)
                            if large {
                                guard !largeInFlight, index == frontier else { continue }
                            } else if Int(amount) > limits.pool - charged { continue }
                            let ticket = Ticket(track: track, index: index, bytes: large ? limits.exceptional : Int(amount), large: large, retry: retry)
                            let seconds = progress.tracks[track].seconds
                            if best == nil || seconds < best!.seconds { best = (ticket, seconds) }
                        }
                        return best?.ticket
                    }
                    guard let ticket else { return }
                    if ticket.retry { deferred[ticket.track].remove(ticket.index) } else { next[ticket.track] += 1 }
                    running += 1
                    if ticket.large { largeInFlight = true } else { charged += ticket.bytes }
                    group.addTask {
                        if ticket.large {
                            try await StreamOversizeLane.shared.perform {
                                let data = try await self.piece(ticket.track, ticket.index, limit: ticket.bytes)
                                try Task.checkCancellation()
                                try self.append(data, track: ticket.track, at: ticket.index)
                            }
                            return (ticket, .appended)
                        }
                        do { return (ticket, .ready(try await self.piece(ticket.track, ticket.index, limit: ticket.bytes))) }
                        catch is StreamBodyNeedsRoom { return (ticket, .needsRoom) }
                    }
                }
            }
            try schedule()
            while let (ticket, result) = try await group.next() {
                running -= 1
                let track = ticket.track
                if ticket.large { largeInFlight = false } else { charged -= ticket.bytes }
                switch result {
                case .needsRoom: deferred[track].insert(ticket.index)
                case .ready(let data):
                    waiting[track][ticket.index] = data; charged += data.count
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

    /// Appends the next piece of `track` (in order).
    private func append(_ data: Data, track: Int, at index: Int) throws {
        try lock.withLock {
            guard progress.tracks[track].appended == index else { throw FMError.invalidData }
            let piece = plan.tracks[track].pieces[index]
            let spool = spools[track]
            if plan.tracks[track].role == .subtitle {
                // Subtitle pieces keep their bounds and region: [length][region][bytes].
                var record = Data()
                for value in [UInt32(data.count), UInt32(clamping: piece.region)] {
                    record.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
                }
                try spool.append(record)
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
        }
    }

    /// Only commit tracks with newly appended segments. Publish the map only
    /// after *all* of their syncs succeed, and register it while still ordered.
    private func checkpoint(force: Bool) throws {
        try lock.withLock {
            let done = progress.tracks.reduce(0) { $0 + $1.appended }, total = plan.tracks.reduce(0) { $0 + $1.pieces.count }
            report(done, total, received, concurrency)
            guard dirty, force || ContinuousClock.now - lastCheckpoint >= checkpointInterval else { return }
            for (index, spool) in spools.enumerated() where progress.tracks[index].appended != durable.1.tracks[index].appended {
                // append() can fail partway through a segment: extra spool bytes
                // must never get credited to the last complete segment.
                guard try spool.commit() == progress.tracks[index].length else { throw FMError.invalidData }
            }
            durable = (plan, progress)
            persist(plan, progress)
            dirty = false
            lastCheckpoint = .now
        }
    }

    // MARK: One piece

    /// The bytes of piece `index` of `track`, ready to append.
    private func piece(_ track: Int, _ index: Int, limit: Int) async throws -> Data {
        var clock = RetryClock(limit: 10)
        var renewals = 0, refusals = 0, damaged = 0
        while true {
            try Task.checkCancellation()
            let (piece, role, keyAddress, version) = lock.withLock {
                let piece = plan.tracks[track].pieces[index]
                return (piece, plan.tracks[track].role, piece.key.map { plan.keys[$0] }, coordinatorVersion(track))
            }
            do {
                var data = try await fetch(piece, limit: limit)
                if let keyIndex = piece.key, let keyAddress {
                    let key = try await key(keyIndex, keyAddress)
                    do { data = try HLSDecryption.decrypt(data, key: key, iv: keyAddress.vector(sequence: piece.sequence)) }
                    catch {
                        // A cut or garbled body: the same address usually sends it whole the next time.
                        damaged += 1
                        if damaged <= 3 { throw TransferInterruption.shortBody }
                        throw error
                    }
                }
                let ready = try clean(data, track: track, role: role, piece: piece)
                lock.withLock { lastSuccess = .now }
                return ready
            } catch is StreamBodyNeedsRoom { throw StreamBodyNeedsRoom() } catch {
                var problem = TransferProblem.classify(error)
                if error is StreamPageError { problem = .expired }
                if case .throttled = problem { slowDown { max(1, $0 - 1) } }
                let status = (error as? HTTPStatusError)?.status
                if status == 403, refusals < 3, working(within: 10) {
                    // Other pieces still arrive, so the link is good: the host limits connections.
                    refusals += 1
                    slowDown { max(1, $0 / 2) }
                    try await Task.sleep(for: .milliseconds(600 * (1 << refusals)))
                    continue
                }
                if problem == .expired, renewals < 3 {
                    renewals += 1
                    if try await coordinator.renew(track: track, seen: version, work: { try await self.renew(track) }) { continue }
                    if try await skip(piece, status: status) { return Data() }
                    throw StreamExpired()
                }
                if problem == .expired {
                    if try await skip(piece, status: status) { return Data() }
                    throw StreamExpired()
                }
                guard try await clock.wait(for: problem) else {
                    if try await skip(piece, status: status) { return Data() }
                    throw error
                }
            }
        }
    }

    /// Uses fewer connections. Pieces refused together count once, or one refusal of eight
    /// parallel requests would leave a single connection for the rest of the download.
    private func slowDown(_ change: (Int) -> Int) {
        lock.withLock {
            if let lastSlowdown, ContinuousClock.now - lastSlowdown < .seconds(2) { return }
            lastSlowdown = .now
            concurrency = change(concurrency)
        }
    }

    /// Whether some piece arrived within the last `seconds`.
    private func working(within seconds: Double) -> Bool {
        lock.withLock { lastSuccess.map { ContinuousClock.now - $0 < .seconds(seconds) } ?? false }
    }

    /// Only a live recording can outlive its sliding server window. A fixed download may
    /// fail or resume later, but cannot silently skip a requested file or caption segment.
    private func skip(_ piece: StreamPlanPiece, status: Int?) async throws -> Bool {
        guard recording != nil, lock.withLock({ plan.live }), !piece.isInit, let status, [404, 410].contains(status) else { return false }
        // A refusal is quicker than a segment: the pieces requested beside this one show whether
        // the stream itself still works, once they have had time to arrive.
        for _ in 0..<60 where !working(within: 60) { try await Task.sleep(for: .milliseconds(250)) }
        guard working(within: 60) else { return false }
        return lock.withLock {
            let total = plan.tracks.reduce(0) { $0 + $1.pieces.count }, missing = progress.missing ?? 0
            guard missing < max(2, total / 50) else { return false }
            progress.missing = missing + 1; dirty = true
            return true
        }
    }

    private struct StreamPageError: Error {}

    private func fetch(_ piece: StreamPlanPiece, limit: Int) async throws -> Data {
        let range = try StreamBodyWindow.range(piece.range)
        var request = URLRequest(url: piece.url)
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
        final class Body: @unchecked Sendable {
            var window: StreamBodyWindow
            var error: Error?
            init(_ window: StreamBodyWindow) { self.window = window }
        }
        let body = Body(.init(requested: range, limit: limit, maximum: limits.exceptional))
        try await http.stream(request) { [self] event in
            do {
                switch event {
                case .response(let response): try body.window.begin(response); return true
                case .data(let data):
                    lock.withLock { received += Int64(data.count) }
                    return try body.window.consume(data)
                }
            } catch { body.error = error; return false }
        }
        if let error = body.error { throw error }
        return try body.window.finish()
    }

    /// Strips a disguising prefix and checks the payload kind against the track.
    private func clean(_ data: Data, track: Int, role: StreamTrackPlan.Role, piece: StreamPlanPiece) throws -> Data {
        if role == .subtitle { return data }
        if StreamPayload.looksLikePage(data) { throw StreamPageError() }
        if piece.isInit { return data }
        let (kind, skip) = StreamPayload.sniff(data)
        let expected = lock.withLock { progress.tracks[track].container }
        switch kind {
        case .other:
            // Continuation bytes of a byte-range playlist, or a segment of an already known kind.
            if expected != nil || piece.range != nil { return data }
            throw FMError.unsupported("A stream segment is not audio or video the app can save.")
        case .webVTT, .ttml:
            throw FMError.unsupported("A subtitle file arrived where video was expected.")
        default:
            if expected == nil { lock.withLock { progress.tracks[track].container = kind } }
            return skip > 0 ? data.subdata(in: (data.startIndex + skip)..<data.endIndex) : data
        }
    }

    // MARK: Keys and renewal

    private var keyTasks: [Int: (id: UUID, task: Task<Data, Error>)] = [:]

    private func key(_ index: Int, _ key: HLSKey) async throws -> Data {
        if let inline = key.inline { return inline }
        enum Lookup { case known(Data), pending(UUID, Task<Data, Error>) }
        let lookup: Lookup = try lock.withLock {
            guard !stopping else { throw CancellationError() }
            if let known = progress.keys[index] { return .known(known) }
            if let running = keyTasks[index] { return .pending(running.id, running.task) }
            let id = UUID()
            let made = Task { [http] () throws -> Data in
                guard let url = key.url else { throw FMError.invalidData }
                var clock = RetryClock(limit: 8)
                while true {
                    do {
                        let (data, _) = try await http.fetch(URLRequest(url: url), limit: 64)
                        // Some servers send the key as hex text.
                        if data.count == 16 { return data }
                        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if text.count == 32, let bytes = Self.hex(text) { return bytes }
                        if let decoded = Data(base64Encoded: text), decoded.count == 16 { return decoded }
                        throw FMError.unsupported("The stream's key could not be read. It may be protected by DRM.")
                    } catch {
                        let problem = TransferProblem.classify(error)
                        guard try await clock.wait(for: problem) else { throw error }
                    }
                }
            }
            keyTasks[index] = (id, made)
            return .pending(id, made)
        }
        switch lookup {
        case .known(let value): return value
        case .pending(let id, let task):
            do {
                let value = try await Self.join(task)
                lock.withLock {
                    guard keyTasks[index]?.id == id else { return }
                    progress.keys[index] = value; keyTasks[index] = nil; dirty = true
                }
                return value
            } catch {
                lock.withLock { if keyTasks[index]?.id == id { keyTasks[index] = nil } }
                throw error
            }
        }
    }

    /// Piece workers are cancelled together. Propagating their cancellation to
    /// a shared request also handles a sibling failing while this request is
    /// waiting offline, even when the enclosing transfer itself wasn't cancelled.
    private static func join<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func hex(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte); index = next
        }
        return Data(bytes)
    }

    private func coordinatorVersion(_ track: Int) -> Int { coordinator.version(track) }

    /// Reads the playlist again and takes fresh addresses for the same pieces.
    private func renew(_ track: Int) async throws -> Bool {
        let current = lock.withLock { plan }
        guard let result = try await refresh(track, current) else { return false }
        let fresh = result.pieces
        return lock.withLock {
            if result.keys != plan.keys, result.keys.count >= plan.keys.count { plan.keys = result.keys; plan.journalRevision = UUID(); dirty = true }
            var pieces = plan.tracks[track].pieces
            if plan.format == .hls {
                // Match by media sequence number and kind; a live window may have moved on.
                var lookup: [String: StreamPlanPiece] = [:]
                for piece in fresh { lookup["\(piece.sequence)|\(piece.isInit)"] = piece }
                var changed = false
                for index in pieces.indices {
                    if let renewed = lookup["\(pieces[index].sequence)|\(pieces[index].isInit)"], renewed.url != pieces[index].url || renewed.range != pieces[index].range {
                        pieces[index].url = renewed.url; pieces[index].range = renewed.range; changed = true
                    }
                }
                if changed { plan.tracks[track].pieces = pieces; plan.journalRevision = UUID(); dirty = true }
                return changed
            }
            guard fresh.count == pieces.count else { return false }
            let changed = zip(fresh, pieces).contains { $0.url != $1.url || $0.range != $1.range }
            if changed {
                for index in pieces.indices { pieces[index].url = fresh[index].url; pieces[index].range = fresh[index].range }
                plan.tracks[track].pieces = pieces; plan.journalRevision = UUID(); dirty = true
            }
            return changed
        }
    }

    /// One renewal at a time per track; pieces that failed together share it.
    private final class Coordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var versions: [Int: Int] = [:]
        private var running: [Int: (id: UUID, task: Task<Bool, Error>)] = [:]
        private var last: [Int: ContinuousClock.Instant] = [:]
        private var stopped = false
        func stop() {
            let tasks = lock.withLock { stopped = true; return running.values.map { $0.task } }
            for task in tasks { task.cancel() }
        }
        func version(_ track: Int) -> Int { lock.withLock { versions[track] ?? 0 } }
        func renew(track: Int, seen: Int, work: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
            enum Lookup { case ready(Bool), pending(UUID, Task<Bool, Error>) }
            let lookup: Lookup = try lock.withLock {
                guard !stopped else { throw CancellationError() }
                if (versions[track] ?? 0) != seen { return .ready(true) }
                if let running = running[track] { return .pending(running.id, running.task) }
                if let previous = last[track], ContinuousClock.now - previous < .seconds(15) { return .ready(false) }
                let id = UUID(), task = Task { try await work() }
                running[track] = (id, task)
                return .pending(id, task)
            }
            switch lookup {
            case .ready(let result): return result
            case .pending(let id, let task):
                do {
                    let result = try await StreamTransfer.join(task)
                    lock.withLock {
                        guard running[track]?.id == id else { return }
                        running[track] = nil; last[track] = .now
                        if result { versions[track, default: 0] += 1 }
                    }
                    return result
                } catch {
                    lock.withLock { if running[track]?.id == id { running[track] = nil } }
                    throw error
                }
            }
        }
    }

    // MARK: Live

    /// Waits for new segments of a live stream; returns false when it ended.
    private func followLive(_ recording: RecordingControl) async throws -> Bool {
        let target = lock.withLock { plan.tracks.compactMap { $0.pieces.last?.duration }.max() ?? 4 }
        let ticks = Int(max(1, min(8, target / 2)) * 4)
        for _ in 0..<ticks {
            if recording.finished { return false }
            try await Task.sleep(for: .milliseconds(250))
        }
        var added = false, live = false
        for track in lock.withLock({ plan.tracks.indices }) {
            let current = lock.withLock { plan }
            var clock = RetryClock(limit: 6)
            var result: StreamRefreshResult?
            while result == nil {
                do {
                    guard let fresh = try await refresh(track, current) else { break }
                    result = fresh
                } catch { guard try await clock.wait(for: TransferProblem.classify(error)) else { throw error } }
            }
            guard let result else { continue }
            lock.withLock {
                if result.keys != plan.keys, result.keys.count >= plan.keys.count { plan.keys = result.keys; plan.journalRevision = UUID(); dirty = true }
                let known = plan.tracks[track].pieces
                let last = known.last(where: { !$0.isInit })?.sequence
                let newer = result.pieces.filter { piece in last.map { piece.sequence > $0 } ?? true }
                // Segments that left the live window before they were seen: a gap in the recording.
                if let first = newer.first(where: { !$0.isInit }), let last, first.sequence > last + 1 { plan.tracks[track].regionShift = (plan.tracks[track].regionShift ?? 0) + 1 }
                let shift = plan.tracks[track].regionShift ?? 0
                if !newer.isEmpty { plan.journalRevision = UUID() }
                for var piece in newer {
                    piece.region += shift
                    plan.tracks[track].pieces.append(piece)
                    added = true; dirty = true
                }
                if result.live { live = true }
            }
        }
        lock.withLock { if plan.live != live { plan.live = live; plan.journalRevision = UUID(); dirty = true } }
        if !live { return added }
        return true
    }
}
