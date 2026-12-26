import Foundation
import FileManagerCore

/// A page to open out of sight, as the browser profile that wants it.
struct PageVisit: Sendable {
    var page: URL
    var session: UUID?
    var userAgent: String?
    var privately: Bool
    /// Lines of picture wanted, for players that choose by the size of their window; nil: all there are.
    var height: Int?
}

/// What the script in the page says (`PagePlayer.js`).
struct PlayerMessage: Sendable {
    var frame = "", event = ""
    var buffer = 0, source = 0
    var offset = 0.0
    /// Zero: not known yet. Less than zero: live.
    var duration = 0.0
    var data: Data?
    /// The same as it comes from the page, in Base64.
    var text: String?
    var buffered = 0.0
    /// Turns (half seconds) in which nothing new was loaded.
    var idle = 0
}
/// What the script is told in return.
struct PlayerAnswer: Sendable, Equatable { var stop = false; var seek: Double? }

/// Parts of the video the player would not load.
struct CaptureIncomplete: LocalizedError {
    var seconds: Double
    var errorDescription: String? { "The page’s player left out \(seconds < 1.5 ? "a second" : "\(Int(seconds.rounded())) seconds") of the video. Everything else is saved: resume to try again, or save the video without it." }
}
struct PlayerSilent: LocalizedError {
    var errorDescription: String? { "The video did not start on its page. Open the page, check that it plays (some want a sign-in or a tap first), then resume." }
}

/// Collects what a page's player loads into one spool for each track. The player is moved along as fast as the
/// network brings the video, and sent back for whatever is missing. Can be stopped and continued at any time.
actor PlayerCollector {
    private(set) var state: CaptureState
    /// What is surely on the disk: only this may be written down when saving failed.
    private(set) var durable: CaptureState
    private let open: @Sendable (_ slot: Int, _ length: Int64) async throws -> TransferSpool
    private let persist: @Sendable (CaptureState) -> Void
    private let report: @Sendable (TransferReport) -> Void
    private let limiters: [RateLimiter]
    private let recording: RecordingControl?
    private var spools: [Int: TransferSpool] = [:]
    private var dirtySpools = Set<Int>()
    private var metadataChanged = false
    private struct Buffer { var source: String; var segmenter = MediaSegmenter(); var slot: Int? }
    private var buffers: [String: Buffer] = [:]
    private var sources: [String: Int] = [:]
    private var tries: [Int: Int] = [:]
    /// A part in a smaller picture, asked for again.
    private var again: Range<Double>?, asked = Set<Int>()
    private var transferred: Int64 = 0, lastSave = RateLimiter.clock(), lastReport = 0.0
    private var failure: Error?, finished = false
    private(set) var lastData = RateLimiter.clock()
    private(set) var started = false
    /// When everything of a short video was there; another may follow it.
    private var complete: Double?
    /// Seconds to wait for a video after what may have been an advertisement.
    private let patience: Double

    init(state: CaptureState, limiters: [RateLimiter] = [], recording: RecordingControl? = nil, patience: Double = 8, open: @escaping @Sendable (Int, Int64) async throws -> TransferSpool,
         persist: @escaping @Sendable (CaptureState) -> Void, report: @escaping @Sendable (TransferReport) -> Void) {
        self.state = state; durable = state; self.limiters = limiters; self.recording = recording; self.patience = patience; self.open = open; self.persist = persist; self.report = report
    }

    /// Everything is there, or the person ended a recording. Throws what went wrong.
    var done: Bool { get throws { if let failure { throw failure }; return finished } }
    var missing: Double { state.gaps.reduce(0) { max($0, $1.upperBound - $1.lowerBound) } }

    // Actor methods can re-enter while opening a vault spool or pacing the page. Preserve
    // SourceBuffer message order across those awaits, and bound other frames' queued payloads.
    private var handling = false, sealed = false, closed = false, queuedBytes = 0
    private var pacing: Task<Void, Never>?
    private var waiting: [(cost: Int, turn: CheckedContinuation<Void, Never>)] = []
    private var drained: [CheckedContinuation<Void, Never>] = []

    func receive(_ message: PlayerMessage) async -> PlayerAnswer {
        if !sealed, failure == nil, message.event == "capacity" {
            capacityFailure(); return PlayerAnswer(stop: true)
        }
        guard !sealed, failure == nil, !finished else { return PlayerAnswer(stop: true) }
        if handling {
            let cost = max(message.data?.count ?? 0, message.text?.utf8.count ?? 0)
            guard waiting.count < 64, cost <= (32 << 20) - queuedBytes else {
                capacityFailure()
                return PlayerAnswer(stop: true)
            }
            queuedBytes += cost
            await withCheckedContinuation { waiting.append((cost, $0)) }
        } else { handling = true }
        defer {
            if waiting.isEmpty {
                handling = false
                let wakes = drained; drained.removeAll(keepingCapacity: false)
                for wake in wakes { wake.resume() }
            } else {
                let next = waiting.removeFirst(); queuedBytes -= next.cost; next.turn.resume()
            }
        }
        guard !closed, !Task.isCancelled, failure == nil, !finished else { return PlayerAnswer(stop: true) }
        do { return try await handle(message) }
        catch {
            if error is ProtectedMedia { forget() }
            failure = error
            return PlayerAnswer(stop: true)
        }
    }

    private func capacityFailure() {
        state.needsReplay = true; metadataChanged = true
        failure = FMError.unsupported("The page sent media faster than it could be saved. Earlier parts were kept; resume to try again.")
    }
    private func finishCleanly() -> PlayerAnswer {
        if state.needsReplay == true && !started { return PlayerAnswer() }
        if state.needsReplay != nil { state.needsReplay = nil; metadataChanged = true }
        finished = true; return PlayerAnswer(stop: true)
    }
    /// Once the browser visit ends, no new messages can change the source of the final checkpoint.
    func sealInput() async {
        sealed = true; pacing?.cancel()
        if handling { await withCheckedContinuation { drained.append($0) } }
    }

    private func handle(_ message: PlayerMessage) async throws -> PlayerAnswer {
        guard message.duration.isFinite, abs(message.duration) <= 1e9, message.buffered.isFinite,
              message.offset.isFinite, abs(message.offset) < 1e9, message.frame.utf8.count <= 256 else { throw FMError.invalidData }
        let key = message.frame + "/\(message.buffer)", source = message.frame + "/\(message.source)"
        switch message.event {
        case "buffer": guard buffers.count < 200 else { throw FMError.tooLarge }; buffers[key] = Buffer(source: source)
        case "type": buffers[key]?.segmenter = MediaSegmenter()
        case "abort": buffers[key]?.segmenter.reset()
        case "data":
            guard let data = message.data ?? message.text.flatMap({ Data(base64Encoded: $0) }), !data.isEmpty, buffers[key] != nil else { return PlayerAnswer() }
            started = true; lastData = RateLimiter.clock(); transferred += Int64(data.count)
            let live = message.duration < 0, length = max(0, message.duration)
            if let known = sources[source] {
                if (length > 0 || live), state.groups[known].duration != length || state.groups[known].live != live {
                    state.setDuration(length, live: live, of: known); metadataChanged = true
                }
            } else {
                guard sources.count < 256, state.groups.count < 256 else { throw FMError.tooLarge }
                let count = state.groups.count
                sources[source] = state.group(duration: length, live: live); complete = nil
                metadataChanged = metadataChanged || state.groups.count != count
            }
            let pieces = try buffers[key]?.segmenter.append(data, offset: message.offset) ?? []
            for piece in pieces { try await keep(piece, key: key, group: sources[source] ?? 0) }
            var wait = 0.0
            for limiter in limiters { wait = max(wait, limiter.charge(data.count)) }
            try await save(force: false)
            // The page is answered later: it stops loading when too much waits.
            if wait > 0.01, !sealed {
                let delay = min(wait, 20)
                let sleeper = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay)) }
                pacing = sleeper
                await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
                pacing = nil; try Task.checkCancellation()
            }
        case "end", "turn":
            if recording?.finished == true, state.live { return finishCleanly() }
            return message.event == "turn" ? turn(message) : PlayerAnswer()
        default: break
        }
        return PlayerAnswer()
    }

    private func keep(_ piece: MediaSegmenter.Piece, key: String, group: Int) async throws {
        let data: Data
        switch piece {
        case .header(let info, let bytes): data = bytes; buffers[key]?.slot = try state.slot(group: group, sound: !info.video)
        case .segment(let bytes, _, _): data = bytes
        }
        guard let slot = buffers[key]?.slot else { return }
        if spools[slot] == nil {
            let opened = try await open(slot, state.slots[slot].track.length)
            guard !closed, failure == nil else { opened.close(); throw CancellationError() }
            spools[slot] = opened
        }
        guard let spool = spools[slot], spool.length == state.slots[slot].track.length else { throw FMError.invalidData }
        guard state.bytes + Int64(data.count) <= DownloadPolicy.maximum else { throw FMError.tooLarge }
        // Refusing a new piece at a resource limit is not an ordinary duplicate or an EOF.
        switch piece {
        case .header: guard state.slots[slot].track.headers.count < 500_000 else { throw FMError.tooLarge }
        case .segment: guard state.slots[slot].track.segments.count < 500_000 else { throw FMError.tooLarge }
        }
        if try state.slots[slot].track.add(piece, writing: { try spool.append($0) }) { dirtySpools.insert(slot) }
    }

    /// Whether all is there; else where the player has to go back to.
    private func turn(_ message: PlayerMessage) -> PlayerAnswer {
        tell()
        guard let main = state.main, let length = state.duration, abs(length - message.duration) < 1.5 else { return PlayerAnswer() }
        let gaps = state.gaps
        // Every buffer of the video has to have brought something: sound may come later than the picture.
        let quiet = buffers.values.contains { sources[$0.source] == main && $0.slot == nil }
        if gaps.isEmpty, !quiet {
            if let again, message.buffered < again.upperBound + 1, message.idle < 12 { return PlayerAnswer() }
            again = nil
            if let slot = state.tracks.first(where: { !state.slots[$0].sound }) {
                for part in state.slots[slot].track.weak().prefix(20) where asked.insert(Int(part.lowerBound * 10)).inserted {
                    again = part
                    return PlayerAnswer(seek: max(0, part.lowerBound))
                }
            }
            let now = RateLimiter.clock(), since = complete ?? now
            complete = since
            guard state.certain || now - since > (state.expected.map { $0 > length + 5 } == true ? patience * 3 : patience) else { return PlayerAnswer() }
            return finishCleanly()
        }
        complete = nil
        guard message.buffered >= length - 0.7 || message.idle >= 12 else { return PlayerAnswer() }
        for gap in gaps {
            let place = Int(gap.lowerBound)
            guard tries[place, default: 0] < 5 else { continue }
            tries[place, default: 0] += 1
            return PlayerAnswer(seek: max(0, gap.lowerBound - (tries[place] == 1 ? 0.1 : 2 * Double(tries[place]!))))
        }
        if gaps.isEmpty { return PlayerAnswer() }
        failure = CaptureIncomplete(seconds: gaps.reduce(0) { $0 + $1.upperBound - $1.lowerBound })
        return PlayerAnswer(stop: true)
    }

    private func tell() {
        let now = RateLimiter.clock()
        guard now - lastReport > 0.4 else { return }
        lastReport = now
        let bytes = state.bytes, fraction = state.fraction
        report(TransferReport(received: bytes, total: fraction.flatMap { $0 > 0.02 ? Int64(Double(bytes) / $0) : nil }, transferred: transferred, fraction: fraction, resumable: !state.live))
    }

    /// Makes everything so far durable, then says so.
    func save(force: Bool) async throws {
        guard (!dirtySpools.isEmpty || metadataChanged), force || RateLimiter.clock() - lastSave > 10 else { return }
        for slot in dirtySpools {
            guard let spool = spools[slot], try spool.commit() == state.slots[slot].track.length else { throw FMError.invalidData }
        }
        lastSave = RateLimiter.clock(); durable = state; persist(state)
        dirtySpools.removeAll(keepingCapacity: true); metadataChanged = false
    }
    /// Encrypted after a clear beginning: that beginning goes too.
    private func forget() {
        for spool in spools.values { try? spool.truncate(to: 0); _ = try? spool.commit() }
        state = CaptureState(expected: state.expected); durable = state; persist(state)
        buffers = [:]; sources = [:]; dirtySpools = []; metadataChanged = false
    }
    func close() { closed = true; sealed = true; pacing?.cancel(); for (_, spool) in spools { spool.close() }; spools = [:] }

    /// The tracks as one movie. (After `save`.)
    func inputs() async throws -> [MP4Muxer.Input] {
        var result: [MP4Muxer.Input] = []
        let separate = state.hasSeparateSound
        for slot in state.tracks {
            if spools[slot] == nil { spools[slot] = try await open(slot, state.slots[slot].track.length) }
            guard let opened = spools[slot] else { throw FMError.invalidData }
            let track = state.slots[slot].track, slices = track.slices(), webm = track.container == .webm, spool = Owned(opened)
            let kinds: Set<MediaTrackKind> = state.slots[slot].sound ? [.audio] : separate ? [.video] : [.video, .audio]
            result.append(MP4Muxer.Input(kinds: kinds) {
                let bytes = SliceSource(slices) { try spool.value.reader() }
                return webm ? WebMSampleSource(bytes, kinds: kinds) as MediaSampleSource : FragmentSampleSource(bytes, kinds: kinds)
            })
        }
        return result
    }
}
