import Foundation
import FileManagerCore

// Fetching one piece: retries, renewals, and what to do about one that is gone.
extension StreamTransfer {
    /// The bytes of piece `index` of `track`, ready to append.
    func piece(_ track: Int, _ index: Int, limit: Int) async throws -> Data {
        var clock = RetryClock(limit: 10)
        var renewals = 0, refusals = 0, damaged = 0
        while true {
            try Task.checkCancellation()
            let (piece, role, keyAddress, version) = lock.withLock {
                let piece = plan.tracks[track].pieces[index]
                return (piece, plan.tracks[track].role, piece.key.map { plan.keys[$0] }, coordinatorVersion(track))
            }
            var counted: Int64 = 0
            do {
                var data = try await fetch(piece, limit: limit)
                counted = Int64(data.count)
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
                if counted > 0 { lock.withLock { arriving = max(0, arriving - counted) } }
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
                }
                if problem == .expired {
                    if try await skip(piece, status: status, track: track, index: index) { return Data() }
                    // The link still works for the others: this part is gone, not the link.
                    if [404, 410].contains(status), try await othersArrive(track, index) {
                        throw StreamPieceMissing(number: index + 1, total: lock.withLock { plan.tracks[track].pieces.count })
                    }
                    throw StreamExpired()
                }
                guard try await clock.wait(for: problem) else {
                    if try await skip(piece, status: status, track: track, index: index) { return Data() }
                    throw error
                }
            }
        }
    }

    /// Uses fewer connections. Pieces refused together count once, or one refusal of eight
    /// parallel requests would leave a single connection for the rest of the download.
    func slowDown(_ change: (Int) -> Int) {
        lock.withLock {
            if let lastSlowdown, ContinuousClock.now - lastSlowdown < .seconds(2) { return }
            lastSlowdown = .now; steady = 0
            concurrency = change(concurrency)
        }
    }

    /// Whether some piece arrived within the last `seconds`.
    func working(within seconds: Double) -> Bool {
        lock.withLock { lastSuccess.map { ContinuousClock.now - $0 < .seconds(seconds) } ?? false }
    }

    /// A live recording can outlive its sliding server window, and the person may agree to go without parts
    /// that are gone. Nothing is ever skipped without one of the two.
    func skip(_ piece: StreamPlanPiece, status: Int?, track: Int, index: Int) async throws -> Bool {
        let live = recording != nil && lock.withLock { plan.live }
        guard live || acceptGaps, !piece.isInit, let status, [404, 410].contains(status) else { return false }
        guard try await othersArrive(track, index) else { return false }
        return lock.withLock {
            let total = plan.tracks.reduce(0) { $0 + $1.pieces.count }, missing = progress.missing ?? 0
            guard missing < max(2, total / (acceptGaps ? 4 : 50)) else { return false }
            progress.missing = missing + 1; dirty = true
            return true
        }
    }

    /// Whether the stream itself still works although one piece does not arrive.
    private func othersArrive(_ track: Int, _ index: Int) async throws -> Bool {
        // A refusal is quicker than a segment: the pieces requested beside this one show it, once they have
        // had time to arrive.
        for _ in 0..<60 where !working(within: 60) && lock.withLock({ running > 1 }) { try await Task.sleep(for: .milliseconds(250)) }
        if working(within: 60) { return true }
        // This was the only one left: ask for its neighbor.
        guard let neighbor = lock.withLock({ () -> StreamPlanPiece? in
            let pieces = plan.tracks[track].pieces
            return index > 0 ? pieces[index - 1] : pieces.indices.contains(index + 1) ? pieces[index + 1] : nil
        }) else { return false }
        do { let data = try await fetch(neighbor, limit: limits.exceptional); lock.withLock { arriving = max(0, arriving - Int64(data.count)) }; return true }
        catch { try Task.checkCancellation(); return false }
    }

    struct StreamPageError: Error {}

    func fetch(_ piece: StreamPlanPiece, limit: Int) async throws -> Data {
        if let header = SmoothManifest.inline(piece.url) { return header }
        let range = try StreamBodyWindow.range(piece.range)
        var request = URLRequest(url: piece.url)
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
        final class Body: @unchecked Sendable {
            var window: StreamBodyWindow
            var counted: Int64 = 0
            var error: Error?
            init(_ window: StreamBodyWindow) { self.window = window }
        }
        let body = Body(.init(requested: range, limit: limit, maximum: limits.exceptional))
        // A few real connections, each carrying several requests where the server can.
        let lane = lock.withLock { slot += 1; return slot % 8 }
        do {
            try await http.stream(request, lane: lane, patience: 15) { [self] event in
                do {
                    switch event {
                    case .response(let response): try body.window.begin(response); return true
                    case .data(let data):
                        let before = body.window.data.count, more = try body.window.consume(data), kept = Int64(body.window.data.count - before)
                        body.counted += kept
                        lock.withLock { transferred += Int64(data.count); arriving += kept }
                        return more
                    }
                } catch { body.error = error; return false }
            }
            if let error = body.error { throw error }
            return try body.window.finish()
        } catch {
            // Fetched again later: these bytes do not count twice.
            lock.withLock { arriving = max(0, arriving - body.counted) }
            throw error
        }
    }

    /// Strips a disguising prefix and checks the payload kind against the track.
    func clean(_ data: Data, track: Int, role: StreamTrackPlan.Role, piece: StreamPlanPiece) throws -> Data {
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
            let whole = skip > 0 ? data.subdata(in: (data.startIndex + skip)..<data.endIndex) : data
            let smooth = lock.withLock { plan.tracks[track].pieces.first?.url.scheme == "data" }
            return smooth ? SmoothManifest.retrack(whole) : whole
        }
    }
}
