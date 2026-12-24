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
    private let open: @Sendable (_ slot: Int, _ length: Int64) async throws -> TransferSpool
    private let persist: @Sendable (CaptureState) -> Void
    private let report: @Sendable (TransferReport) -> Void
    private let limiters: [RateLimiter]
    private let recording: RecordingControl?
    private var spools: [Int: TransferSpool] = [:]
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
        self.state = state; self.limiters = limiters; self.recording = recording; self.patience = patience; self.open = open; self.persist = persist; self.report = report
    }

    /// Everything is there, or the person ended a recording. Throws what went wrong.
    var done: Bool { get throws { if let failure { throw failure }; return finished } }
    var missing: Double { state.gaps.reduce(0) { max($0, $1.upperBound - $1.lowerBound) } }

    func receive(_ message: PlayerMessage) async -> PlayerAnswer {
        guard failure == nil, !finished else { return PlayerAnswer(stop: true) }
        do { return try await handle(message) }
        catch { failure = error; return PlayerAnswer(stop: true) }
    }

    private func handle(_ message: PlayerMessage) async throws -> PlayerAnswer {
        let key = message.frame + "/\(message.buffer)", source = message.frame + "/\(message.source)"
        switch message.event {
        case "buffer": guard buffers.count < 200 else { throw FMError.tooLarge }; buffers[key] = Buffer(source: source)
        case "type": buffers[key]?.segmenter = MediaSegmenter()
        case "abort": buffers[key]?.segmenter.reset()
        case "data":
            guard let data = message.data ?? message.text.flatMap({ Data(base64Encoded: $0) }), !data.isEmpty, buffers[key] != nil else { return PlayerAnswer() }
            started = true; lastData = RateLimiter.clock(); transferred += Int64(data.count)
            let live = message.duration < 0, length = max(0, message.duration)
            if let known = sources[source] { if length > 0 || live { state.setDuration(length, live: live, of: known) } }
            else { sources[source] = state.group(duration: length, live: live); complete = nil }
            let pieces = try buffers[key]?.segmenter.append(data, offset: message.offset) ?? []
            for piece in pieces { try await keep(piece, key: key, group: sources[source] ?? 0) }
            var wait = 0.0
            for limiter in limiters { wait = max(wait, limiter.charge(data.count)) }
            try await save(force: false)
            // The page is answered later: it stops loading when too much waits.
            if wait > 0.01 { try? await Task.sleep(for: .seconds(min(wait, 20))) }
        case "end", "turn":
            if recording?.finished == true, state.live { finished = true; return PlayerAnswer(stop: true) }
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
        if spools[slot] == nil { spools[slot] = try await open(slot, state.slots[slot].track.length) }
        guard let spool = spools[slot], spool.length == state.slots[slot].track.length else { throw FMError.invalidData }
        guard state.bytes + Int64(data.count) <= DownloadPolicy.maximum else { throw FMError.tooLarge }
        if state.slots[slot].track.add(piece) { try spool.append(data) }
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
            finished = true; return PlayerAnswer(stop: true)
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
        report(TransferReport(received: state.bytes, total: state.fraction.flatMap { $0 > 0.02 ? Int64(Double(state.bytes) / $0) : nil }, transferred: transferred, fraction: state.fraction, resumable: !state.live))
    }

    /// Makes everything so far durable, then says so.
    func save(force: Bool) async throws {
        guard force || RateLimiter.clock() - lastSave > 10 else { return }
        for (_, spool) in spools { try spool.commit() }
        lastSave = RateLimiter.clock(); persist(state)
    }
    func close() { for (_, spool) in spools { spool.close() }; spools = [:] }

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
