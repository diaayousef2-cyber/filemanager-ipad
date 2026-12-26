import Foundation
import FileManagerCore

// Who downloads what: how connections find work, share it, step back and try again.
extension FileTransfer {
    enum Claim { case work, wait, done }

    /// One connection: downloads its run, then takes another until nothing is left.
    func work(_ lane: Lane, ready: AsyncStream<Void>.Continuation?) async throws {
        defer {
            ready?.yield()
            lock.withLock { if lane.active { putAway(lane); lane.active = false } }
        }
        var clock = RetryClock(), refusals = 0
        while true {
            try Task.checkCancellation()
            switch try lock.withLock({ try claim(lane) }) {
            case .done: return
            case .wait: try await Task.sleep(for: .milliseconds(200)); continue
            case .work: break
            }
            let before = lock.withLock { lane.bytes }
            do {
                try await request(lane, ready: ready)
                clock.reset()
            } catch is LaneEnded { continue } catch {
                let (dropped, others, moved) = lock.withLock { () -> (Bool, Bool, Bool) in
                    defer { lane.dropped = false }
                    let extent = Int64(lane.cursor) * BlockMap.size + Int64(lane.buffer.count)
                    let moved = wholeOnly ? extent > lane.wholeHighWater : lane.bytes > before
                    if wholeOnly { lane.wholeHighWater = max(lane.wholeHighWater, extent) }
                    return (lane.dropped, othersDeliver(lane), moved)
                }
                try Task.checkCancellation()
                if dropped { continue }
                if moved { clock.reset(); refusals = 0 }
                if error is FileChanged || error is Recheck { throw error }
                if error as? TransferInterruption == .again { continue }
                let problem = TransferProblem.classify(error)
                switch problem {
                case .fatal: throw error
                case .offline: _ = try await clock.wait(for: problem)
                case .throttled(let after):
                    if others { stepBack(lane, rest: after ?? 5); continue }
                    lock.withLock { fewer() }
                    guard try await clock.wait(for: problem) else { throw error }
                case .expired:
                    // The link still serves the others: this server allows no more connections, or its links
                    // work once. What this one had goes back to its neighbor where that is possible.
                    if others { stepBack(lane, rest: 30); continue }
                    // Between two requests nobody may be reading although the link still works: ask a few times.
                    guard refusals < 3, lock.withLock({ RateLimiter.clock() - lastBytes < 8 }) else { throw error }
                    refusals += 1
                    try await Task.sleep(for: .milliseconds(400 << refusals))
                case .transient:
                    if others, clock.failures >= 2 { stepBack(lane, rest: 15); clock.reset(); continue }
                    guard try await clock.wait(for: problem) else {
                        guard lock.withLock({ othersDeliver(lane) }) else { throw error }
                        stepBack(lane, rest: 30); clock.reset(); continue
                    }
                }
            }
        }
    }

    /// Whether bytes still arrive on another connection. (Lock held.)
    func othersDeliver(_ lane: Lane) -> Bool {
        let now = RateLimiter.clock()
        return lanes.contains { $0 !== lane && $0.active && $0.open && $0.answered && now - $0.heard < 10 }
    }
    /// The server allows fewer connections than are open. (Lock held.)
    func fewer() {
        let active = lanes.count(where: \.active)
        target = max(1, min(target, active) - 1)
        raiseAt = RateLimiter.clock() + cooldown
        cooldown = min(600, cooldown * 2)
    }
    private func stepBack(_ lane: Lane, rest: Double) {
        lock.withLock { release(lane); fewer(); lane.restUntil = RateLimiter.clock() + rest }
    }
    /// Gives up a lane's run. A neighbor whose open request reaches into it goes on through it, so a link that
    /// works only once still brings the whole file. (Lock held.)
    func release(_ lane: Lane) {
        guard lane.active else { return }
        lane.active = false
        putAway(lane)
        lane.buffer = Data()
        guard let blocks = state.blocks else { return }
        for neighbor in lanes where neighbor.active && neighbor.open && !neighbor.racing && neighbor.reach > neighbor.end {
            let next = lanes.filter { $0 !== neighbor && $0.active && $0.cursor >= neighbor.end }.map(\.cursor).min() ?? .max
            neighbor.end = max(neighbor.end, min(neighbor.reach, next, blocks.gapEnd(from: neighbor.end)))
        }
    }

    /// Finds work for a lane. (Lock held.)
    private func claim(_ lane: Lane) throws -> Claim {
        if outcome != nil { return .done }
        if lane.active {
            if lane.cursor < lane.end { return .work }
            lane.active = false; lane.buffer = Data()
        }
        guard let blocks = state.blocks, state.total != nil, state.ranges, !wholeOnly else {
            // One response brings everything, in order, on the first connection.
            if state.complete, state.relinked != true { return .done }
            if lane.id != 0 { return wholeOnly || state.rangesRefused == true ? .done : .wait }
            start(lane, from: wholeOnly ? 0 : Int(state.sequential / BlockMap.size), to: state.blocks?.count ?? Int.max)
            return .work
        }
        guard !blocks.complete else { return .done }
        let now = RateLimiter.clock()
        let others = lanes.filter { $0.active && $0 !== lane }
        guard others.count < target, now >= lane.restUntil || others.isEmpty else { return .wait }
        let regions = others.map { RegionPlanner.Region(cursor: $0.cursor, end: $0.end) }
        if let (region, shrinks) = RegionPlanner.next(map: blocks, active: regions, rates: others.map(\.rate), starts: (state.tails ?? [:]).keys.sorted()) {
            // A little more at the very end is not worth a new connection.
            if shrinks != nil, connections > 1, lane.id != 0, region.remaining == 1, Double(others[shrinks!].remaining) * Double(BlockMap.size) < others[shrinks!].rate * 1.5 { return .wait }
            if let shrinks { others[shrinks].end = region.cursor }
            start(lane, from: region.cursor, to: region.end)
            try loadTail(lane)
            return .work
        }
        // Each connection holds one last block. The one that takes longest is raced by whoever is free.
        let block = Double(BlockMap.size)
        func wait(_ other: Lane) -> Double { (block - Double(other.buffer.count)) / max(other.rate, 1_024) }
        // One that has finished its run may still be ending (a speed limit holds it back): its cursor is past its last
        // block, perhaps past the file.
        let slow = others.filter { other in other.cursor < other.end && !other.racing && !others.contains { $0.racing && $0.cursor == other.cursor } && now - other.opened > 2 }
            .max { wait($0) < wait($1) }
        guard let slow, wait(slow) > max(2, 2 * block / max(pace, 1_024)) else { return .wait }
        start(lane, from: slow.cursor, to: slow.cursor + 1)
        lane.racing = true
        return .work
    }
    private func start(_ lane: Lane, from cursor: Int, to end: Int) {
        lane.cursor = cursor; lane.end = end; lane.reach = end; lane.buffer = Data(); lane.active = true; lane.racing = false
    }

    // MARK: Parts of blocks

    /// Bytes of this block that an earlier run or connection had already.
    private func loadTail(_ lane: Lane) throws {
        guard let count = state.tails?[lane.cursor], count > 0 else { return }
        // Not readable any more: fetch the block again.
        guard let bytes = try? store(for: state).read(block: lane.cursor, length: count), bytes.count == count else { state.tails?[lane.cursor] = nil; return }
        lane.buffer = Data(bytes)
    }
    /// Writes what a connection has of its block, filled up with zeros: private storage seals whole blocks only.
    /// The checkpoint says how much of it counts. (Lock held.)
    private func keepTail(_ lane: Lane) {
        guard outcome == nil, let blocks = state.blocks, state.ranges, !wholeOnly, verifiedThrough == 0, !blocks.contains(lane.cursor),
              let length = state.length(of: lane.cursor), lane.buffer.count > 0, lane.buffer.count < length, lane.buffer.count > state.tails?[lane.cursor] ?? 0 else { return }
        // A failed write (a full disk) costs only this part; what was saved of the block before is the same bytes.
        guard let store, (try? store.write(block: lane.cursor, lane.buffer + Data(count: length - lane.buffer.count))) != nil else { return }
        state.tails = state.tails ?? [:]
        state.tails?[lane.cursor] = lane.buffer.count
        dirty = true
    }
    /// A connection ends: what it has of its block stays, unless that is next to nothing. (Lock held.)
    private func putAway(_ lane: Lane) { if !lane.racing, lane.buffer.count >= 32_768 { keepTail(lane) } }

    // MARK: Comparing with the server

    /// What proves that two answers are of the very same file: a strong tag, or a date that is old enough where the
    /// server gives no tag. A weak tag says itself that the bytes may differ.
    static func validator(_ entity: RemoteEntity) -> String? {
        DownloadPolicy.strongETag(entity.etag) ?? (entity.etag == nil ? entity.condition : nil)
    }

    /// Before bytes of an earlier run are used again without a validator that proves them: a few samples from
    /// the server must equal what is saved.
    func compareSaved() async throws {
        let (url, total, blocks, tails, known, relinked, varying) = lock.withLock { (state.url, state.total ?? 0, state.blocks ?? BlockMap(total: 0), state.tails ?? [:], state.entity, state.relinked == true, tagsVary) }
        let size = 65_536, whole = Self.samples(blocks, count: relinked ? 8 : 4)
        // A short start has only parts of blocks: they must be of this file just the same.
        let saved = whole.isEmpty ? tails.keys.sorted().prefix(4).map { ($0, min(size, tails[$0] ?? 0)) } : whole.map { ($0, size) }
        for (block, most) in saved {
            let start = Int64(block) * BlockMap.size, length = Int(min(Int64(most), total - start))
            var request = URLRequest(url: url)
            request.setValue("bytes=\(start)-\(start + Int64(length) - 1)", forHTTPHeaderField: "Range")
            var clock = RetryClock(limit: 6)
            while true {
                do {
                    let (data, response) = try await http.fetch(request, limit: length + 1, media: true)
                    guard response.statusCode == 206, DownloadPolicy.contentRange(response.value(forHTTPHeaderField: "Content-Range") ?? "", expected: start..<(start + Int64(length)), total: total) else {
                        if let other = DownloadPolicy.resourceLength(contentRange: response.value(forHTTPHeaderField: "Content-Range") ?? ""), other != total { throw FileChanged() }
                        lock.withLock { wholeOnly = true }; return
                    }
                    var answer = Self.entity(response, total: total)
                    if varying { answer.etag = nil }
                    if !relinked, known.compare(answer) == .different { throw FileChanged() }
                    let mine = try lock.withLock { try store(for: state).read(block: block, length: length) }
                    guard let mine else { throw MissingDownloadPayload() }
                    guard mine == data else { throw FileChanged() }
                    lock.withLock { if relinked || state.etag == nil { state.entity = answer } }
                    break
                } catch let error as HTTPStatusError where error.status == 416 { throw FileChanged() }
                catch FMError.tooLarge {
                    // The host ignored the range: compare the entire durable prefix
                    // in one streamed response rather than deleting it or trusting one block.
                    lock.withLock { wholeOnly = true }; return
                } catch {
                    guard try await clock.wait(for: TransferProblem.classify(error)) else { throw error }
                }
            }
        }
        lock.withLock { state.relinked = nil; dirty = true }
    }
    /// The first and the last saved block, and some between them.
    static func samples(_ blocks: BlockMap, count: Int) -> [Int] {
        guard let last = blocks.lastPresent, count > 0 else { return [] }
        var result: [Int] = []
        for step in 0..<count {
            let aim = count == 1 ? last : last * step / (count - 1)
            // The saved block at or after the aim.
            var block = aim
            while block <= last, !blocks.contains(block) { block = max(block + 1, blocks.gapEnd(from: block)) }
            if block <= last, !result.contains(block) { result.append(block) }
        }
        return result
    }
    static func entity(_ response: HTTPURLResponse, total: Int64?) -> RemoteEntity {
        RemoteEntity(total: total, etag: response.value(forHTTPHeaderField: "ETag"), modified: response.value(forHTTPHeaderField: "Last-Modified"),
                     date: response.value(forHTTPHeaderField: "Date"))
    }

    func store(for checkpoint: FileCheckpoint) throws -> BlockStore {
        if let store { return store }
        let made = try makeStore(checkpoint)
        store = made
        return made
    }
}
