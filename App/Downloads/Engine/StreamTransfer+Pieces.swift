import Foundation
import FileManagerCore

// Fetching one piece: retries, renewals, and what to do about one that is gone.
extension StreamTransfer {
    /// The bytes of piece `index` of `track`, ready to append.
    func piece(_ track: Int, _ index: Int, limit: Int) async throws -> Data {
        var clock = RetryClock(limit: 10)
        var renewals = 0, refusals = 0, damaged = 0, empty = 0, mismatched = 0
        while true {
            try Task.checkCancellation()
            let (piece, role, keyAddress, version) = lock.withLock {
                let piece = plan.tracks[track].pieces[index]
                return (piece, plan.tracks[track].role, piece.key.map { plan.keys[$0] }, coordinatorVersion(track))
            }
            let subtitleInterval = role == .subtitle && !piece.isInit
            var counted: Int64 = 0
            let whole = mismatched > 2 || lock.withLock { avoidsRanges }
            do {
                let allowsNoContent = subtitleInterval && piece.key == nil && piece.resourceLength == nil
                var data = try await fetch(piece, limit: limit, allowsNoContent: allowsNoContent, whole: whole)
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
                lock.withLock { lastSuccess = .now; if mismatched > 2 { avoidsRanges = true } }
                return ready
            } catch is StreamBodyNeedsRoom { throw StreamBodyNeedsRoom() } catch {
                if counted > 0 { lock.withLock { arriving = max(0, arriving - counted) } }
                if error is StreamBodyEmpty {
                    // Nobody speaks there.
                    if subtitleInterval { return Data() }
                    empty += 1
                    // Asked three times, still nothing: lost, like one that is refused.
                    if empty >= 3, !piece.isInit {
                        if try await skip(piece, status: 410, track: track, index: index) { return Data() }
                        if try await othersArrive(track, index) { throw StreamPieceMissing(number: index + 1, total: lock.withLock { plan.tracks[track].pieces.count }) }
                    }
                }
                var problem = TransferProblem.classify(error)
                if error is StreamPageError { problem = .expired }
                if case .throttled = problem { slowDown { max(1, $0 - 1) } }
                if error is StreamAnswerMismatch {
                    // Often a host that is asked for too much at once.
                    mismatched += 1; slowDown { max(1, $0 / 2) }
                    if mismatched > 5 { throw StreamPartRefused(number: index + 1, total: lock.withLock { plan.tracks[track].pieces.count }, reason: error.localizedDescription) }
                }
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

    /// The bytes of one piece, in as many answers as the server needs. `whole`: asked for without a range, where
    /// the server does not get ranges right and the piece is near the front of its file.
    func fetch(_ piece: StreamPlanPiece, limit: Int, allowsNoContent: Bool = false, whole: Bool = false) async throws -> Data {
        if let header = SmoothManifest.inline(piece.url) { return header }
        guard HTTPPolicy.allowed(piece.url) else { throw FMError.unsupported("A part of this stream is at an address that cannot be downloaded from (\(piece.url.scheme ?? "")://\(piece.url.host ?? "")).") }
        var range = try StreamBodyWindow.range(piece.range), result = Data()
        do {
            while true {
                try Task.checkCancellation()
                let (data, rest) = try await answer(piece, range: range, limit: limit, allowsNoContent: allowsNoContent, whole: whole && (range?.upperBound ?? 0) <= 64 << 20, before: result.count)
                if result.isEmpty { result = data } else { result.append(data) }
                guard let rest else { return result }
                range = rest
            }
        } catch {
            lock.withLock { arriving = max(0, arriving - Int64(result.count)) }
            throw error
        }
    }

    private func answer(_ piece: StreamPlanPiece, range: Range<Int64>?, limit: Int, allowsNoContent: Bool, whole: Bool, before: Int) async throws -> (Data, Range<Int64>?) {
        guard before < limit else { throw limit < limits.exceptional ? StreamBodyNeedsRoom() as Error : FMError.tooLarge }
        var request = URLRequest(url: piece.url)
        guard piece.wholeResource != true else { throw FMError.invalidData }
        if let condition = piece.rangeCondition { request.setValue(condition, forHTTPHeaderField: "If-Range") }
        if let range, !whole { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
        final class Body: @unchecked Sendable {
            var window: StreamBodyWindow
            var counted: Int64 = 0
            var error: Error?
            init(_ window: StreamBodyWindow) { self.window = window }
        }
        let body = Body(.init(requested: range, limit: limit - before, maximum: limits.exceptional - before))
        // A few real connections, each carrying several requests where the server can.
        let lane = lock.withLock { slot += 1; return slot % 8 }
        do {
            try await http.stream(request, lane: lane, patience: 15) { [self] event in
                do {
                    switch event {
                    case .response(let response):
                        if let condition = piece.rangeCondition, (200..<300).contains(response.statusCode) {
                            let entity = FileTransfer.entity(response, total: piece.resourceLength)
                            let echo = DownloadPolicy.strongETag(condition) != nil ? entity.etag : entity.modified
                            guard whole || response.statusCode == 206, let total = piece.resourceLength, Self.length(response) == total,
                                  echo == nil || echo == condition else {
                                throw FileChanged(relinked: true)
                            }
                        }
                        // No tag or date to ask with: the length at least must be the one the parts were made for.
                        if piece.rangeCondition == nil, let total = piece.resourceLength, response.statusCode == 206, Self.length(response) != total { throw FileChanged(relinked: true) }
                        try body.window.begin(response, allowsNoContent: allowsNoContent); return true
                    case .data(let data):
                        let before = body.window.data.count, more = try body.window.consume(data), kept = Int64(body.window.data.count - before)
                        body.counted += kept
                        lock.withLock { transferred += Int64(data.count); arriving += kept }
                        return more
                    }
                } catch { body.error = error; return false }
            }
            if let error = body.error { throw error }
            return (try body.window.finish(), body.window.rest)
        } catch {
            // Fetched again later: these bytes do not count twice.
            lock.withLock { arriving = max(0, arriving - body.counted) }
            throw error
        }
    }

    /// The length of the whole file an answer belongs to.
    private static func length(_ response: HTTPURLResponse) -> Int64? {
        response.statusCode == 206 ? DownloadPolicy.resourceLength(contentRange: response.value(forHTTPHeaderField: "Content-Range") ?? "") : response.expectedContentLength
    }

    /// One complete HTTP representation. Only its leading 64 KiB are retained for recognition;
    /// the remaining body, including a multi-GiB track, goes directly to the consumer.
    func readWhole(_ piece: StreamPlanPiece, track: Int,
                   consume: @escaping @Sendable (Data) throws -> Void) async throws -> Int64 {
        final class Body: @unchecked Sendable {
            var first = Data(), headerDone = false, accepted = false
            var input: Int64 = 0, output: Int64 = 0, declared: Int64?, error: Error?
        }
        let b = Body(), leadLimit = 64 << 10
        let role = lock.withLock { plan.tracks[track].role }
        let send: @Sendable (Data) throws -> Void = { data in
            guard !data.isEmpty else { return }
            try consume(data); b.output += Int64(data.count)
        }
        let finishHeader: @Sendable () throws -> Void = { [self] in
            guard !b.headerDone else { return }
            b.headerDone = true
            let cleaned = try clean(b.first, track: track, role: role, piece: piece)
            b.first = Data(); try send(cleaned)
        }
        var request = URLRequest(url: piece.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try await http.stream(request, lane: 0, patience: 20) { [self] event in
            do {
                switch event {
                case .response(let response):
                    guard (200..<300).contains(response.statusCode) else { throw HTTPStatusError(status: response.statusCode, retryAfter: TransferHTTP.retryAfter(response)) }
                    let encoding = (response.value(forHTTPHeaderField: "Content-Encoding") ?? "").lowercased()
                    let identity = encoding.isEmpty || encoding == "identity"
                    let part = response.statusCode == 206 ? response.value(forHTTPHeaderField: "Content-Range").flatMap(DownloadPolicy.responseInterval) : nil
                    guard !b.accepted, response.statusCode == 200 || part.map({ $0.bytes.lowerBound == 0 && $0.total == $0.bytes.upperBound }) == true else {
                        throw StreamAnswerMismatch(reason: "HTTP \(response.statusCode) instead of the whole file")
                    }
                    b.accepted = true
                    if identity, response.expectedContentLength >= 0 {
                        let size = response.expectedContentLength
                        guard (1...DownloadPolicy.maximum).contains(size), piece.resourceLength == nil || piece.resourceLength == size else {
                            throw FileChanged(relinked: true)
                        }
                        b.declared = size
                    }
                case .data(let data):
                    guard b.accepted, Int64(data.count) <= (b.declared ?? piece.resourceLength ?? DownloadPolicy.maximum) - b.input else { throw StreamAnswerMismatch(reason: "more bytes than announced") }
                    b.input += Int64(data.count); lock.withLock { transferred += Int64(data.count) }
                    var start = data.startIndex
                    if !b.headerDone {
                        let n = min(leadLimit - b.first.count, data.count)
                        b.first.append(contentsOf: data[start..<(start+n)]); start += n
                        if b.first.count == leadLimit { try finishHeader() }
                    }
                    if start < data.endIndex { try send(start == data.startIndex ? data : Data(data[start...])) }
                }
                return true
            } catch { b.error = error; return false }
        }
        if let error = b.error { throw error }
        guard b.accepted, b.input > 0, (b.declared ?? piece.resourceLength).map({ $0 == b.input }) ?? true else { throw TransferInterruption.shortBody }
        try finishHeader(); return b.output
    }

    /// After interruption, a server with no strong validator must send one coherent representation
    /// from byte zero. Compare its retained prefix without rewriting it; append only the suffix.
    func appendWhole(track: Int, index: Int) async throws {
        var renewals = 0
        while true {
            let version = coordinatorVersion(track)
            do { try await appendWholeResponse(track: track, index: index); return }
            catch {
                guard TransferProblem.classify(error) == .expired else { throw error }
                guard renewals < 3, try await coordinator.renew(track: track, seen: version, work: { try await self.renew(track) }) else { throw StreamExpired() }
                renewals += 1
            }
        }
    }

    private func appendWholeResponse(track: Int, index: Int) async throws {
        let (piece, base, prior) = try lock.withLock {
            let state = progress.tracks[track]
            guard state.appended == index, state.retained != nil else { throw FMError.invalidData }
            return (plan.tracks[track].pieces[index], state.length, state.wholePrefix ?? 0)
        }
        let reader: Owned<MediaByteSource>? = try prior > 0 ? Owned(spools[track].reader()) : nil
        if let reader {
            var skip = base
            while skip > 0 {
                try Task.checkCancellation()
                let bytes = try reader.value.read(Int(min(skip, 128 << 10)))
                guard !bytes.isEmpty, bytes.count <= skip else { throw FMError.invalidData }; skip -= Int64(bytes.count)
            }
        }
        final class Compared: @unchecked Sendable { var bytes: Int64 = 0 }
        let seen = Compared()
        let count = try await readWhole(piece, track: track) { [self] bytes in
            let common = Int(min(Int64(bytes.count), prior - seen.bytes))
            if common > 0 {
                guard let reader, try Self.matches(Data(bytes.prefix(common)), in: reader.value) else { throw FileChanged(relinked: true) }
                seen.bytes += Int64(common)
            }
            guard common < bytes.count else { return }
            let added = common == 0 ? bytes : Data(bytes.dropFirst(common))
            try lock.withLock {
                let spool = spools[track]
                guard Int64(added.count) <= DownloadPolicy.maximum - spool.length else { throw FMError.tooLarge }
                try spool.append(added)
                progress.tracks[track].wholePrefix = spool.length - base
                lastSuccess = .now; dirty = true
            }
            try checkpoint(force: false)
        }
        guard seen.bytes == prior else { throw FileChanged(relinked: true) }
        try lock.withLock {
            let state = progress.tracks[track], spool = spools[track]
            guard count > 0, count == state.wholePrefix, spool.length == base + count else { throw FMError.invalidData }
            if let last = state.lastRegion, piece.region != last { progress.tracks[track].regions.append(base) }
            progress.tracks[track].wholePrefix = nil; progress.tracks[track].length = spool.length
            progress.tracks[track].lastRegion = piece.region; progress.tracks[track].seconds += piece.duration
            progress.tracks[track].appended += 1; dirty = true
        }
    }

    /// Strips a disguising prefix and checks the payload kind against the track.
    func clean(_ data: Data, track: Int, role: StreamTrackPlan.Role, piece: StreamPlanPiece) throws -> Data {
        if role == .subtitle { return data }
        // A synthetic range is an exact slice of one resource, not a separately sniffable media segment.
        if piece.resourceLength != nil, (piece.range?.offset ?? 0) > 0 { return data }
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
