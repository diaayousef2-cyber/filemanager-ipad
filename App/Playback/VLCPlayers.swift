import AVFoundation
import VLCKit
import FileManagerCore

/// What belongs to one VLC player: its events, the streams it reads, and how its clock maps to the file.
struct VLCInput {
    var relay: VLCRelay?
    /// A private file, decrypted as VLC reads it.
    var stream: EncryptedInputStream?
    /// A short clip repeated in memory, and the length of one pass.
    var repeated: RepeatMovieStream?
    var period: Double?
    /// libVLC's :start-time shifts BOTH its clock/length and all subsequent
    /// seeks: input time zero is the requested position in the original file.
    var origin = 0.0
    /// The loop VLC's own A–B loop holds.
    var ownLoop: PlaybackController.LoopRange?
    func retire() { stream?.retire(); repeated?.retire() }
}

/// A player opened at a loop's start (`cue`), silent and paused. `ready`: it has that picture to show.
struct VLCStandby {
    let player: VLCMediaPlayer
    let cue: Double
    let opened: CFTimeInterval
    var ready = false
}

/// The file opened again to take the front player's place at `target`.
struct VLCSuccessor {
    let player: VLCMediaPlayer
    var target: Double
    /// Playback goes on meanwhile and is to reach `target` as this one takes over.
    let inStep: Bool
    /// It has a picture; which place that is after a seek.
    var open = false
    var sought: Double?
    var waited = false
}

/// The source of a short clip's continuous repeat, built once per item.
struct RepeatSource {
    var movie: RepeatMovie?
    var build: Task<Void, Never>?
    var attempted = false
    var builtMuted = false
    var generation = 0
}

/// One VLC player's events. VLC calls its delegate on its own threads, and sometimes synchronously
/// from inside our own calls while it holds its player lock (a seek reports the new time at once).
/// Reading the player then would lock it again and abort (B-198). Events are therefore always
/// handled on a later turn of the main queue — in order, never inside a VLC call — and carry which
/// player sent them (the one in front and the one waiting at a loop's start trade places).
final class VLCRelay: NSObject, VLCMediaPlayerDelegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    let player: ObjectIdentifier
    init(owner: PlaybackController, player: VLCMediaPlayer) { self.owner = owner; self.player = ObjectIdentifier(player) }
    private func later(_ body: @escaping @MainActor @Sendable (PlaybackController, ObjectIdentifier) -> Void) {
        let id = player
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { if let owner = self?.owner { body(owner, id) } } }
    }
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        let at = CACurrentMediaTime()
        later { $0.vlcState(newState, from: $1, at: at) }
    }
    func mediaPlayerLengthChanged(_ length: Int64) {
        let at = CACurrentMediaTime()
        later { $0.vlcLength(length, from: $1, at: at) }
    }
    func mediaPlayerBufferingChanged(_ progress: Float) {
        let at = CACurrentMediaTime()
        later { $0.vlcBuffering(progress < 1, from: $1, at: at) }
    }
    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        // VLCKit interpolates its clock immediately before this callback. A new
        // decoder time point can overwrite it before the main queue runs.
        let measuredAt = CACurrentMediaTime()
        let milliseconds = (aNotification.object as? VLCMediaPlayer)?.time.value?.doubleValue
        later { $0.vlcTimeReport(from: $1, milliseconds: milliseconds, at: measuredAt) }
    }
    /// A frame step drew its picture (the selectors spelled out: the delegate methods are optional).
    @objc(mediaPlayer:nextFrameSteppedWithResult:)
    func mediaPlayer(_ player: VLCMediaPlayer, nextFrameSteppedWith result: VLCMediaPlayerFrameStepResult) {
        later { $0.vlcFrame(result, from: $1) }
    }
    @objc(mediaPlayer:previousFrameSteppedWithResult:)
    func mediaPlayer(_ player: VLCMediaPlayer, previousFrameSteppedWith result: VLCMediaPlayerFrameStepResult) {
        later { $0.vlcFrame(result, from: $1) }
    }
}

/// A VLC player let go. Stopping runs on VLC's own threads, which may still read the file and draw
/// for a moment: the player — and with it its media, the stream it reads and the view it draws in —
/// stays alive until VLC reports it stopped (eight seconds at most), and only then goes. Freeing
/// it while it still opened or stopped was what crashed when VLC items were opened and closed
/// quickly. Its stream refuses reads from the start, so it stops at once.
final class VLCRetirement: NSObject, VLCMediaPlayerDelegate, @unchecked Sendable {
    @MainActor private static var retiring: [ObjectIdentifier: VLCRetirement] = [:]
    private let player: VLCMediaPlayer
    private let stream: EncryptedInputStream?
    private init(_ player: VLCMediaPlayer, stream: EncryptedInputStream?) { self.player = player; self.stream = stream }

    @MainActor static func retire(_ player: VLCMediaPlayer, stream: EncryptedInputStream?) {
        let retirement = VLCRetirement(player, stream: stream)
        retiring[ObjectIdentifier(player)] = retirement
        stream?.retire()
        player.delegate = retirement
        // play() queues work on VLCKit's background queue, but stop()
        // is submitted immediately. A cached idle state is not a fence.
        // Queue pause behind any submitted play as well as stopping now.
        player.audio?.isMuted = true
        player.pause()
        player.stop()
        retirement.finish(after: 8, deadline: true)
    }

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        // Never call back into libVLC from its state callback/lock.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, Self.retiring[ObjectIdentifier(self.player)] === self else { return }
                switch newState {
                case .opening, .playing, .paused:
                    self.player.audio?.isMuted = true; self.player.stop()
                case .stopped, .error: self.finish(after: 0.5, deadline: false)
                default: break
                }
            }
        }
    }

    @MainActor private func finish(after delay: Double, deadline: Bool) {
        let id = ObjectIdentifier(player)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, VLCRetirement.retiring[id] === self else { return }
                let state = self.player.state
                if state != .stopped && state != .error && state != .nothingSpecial {
                    self.player.audio?.isMuted = true; self.player.stop()
                    guard deadline else { return }
                }
                self.player.delegate = nil
                VLCRetirement.retiring[id] = nil
            }
        }
    }
}

#if DEBUG
/// A fixture can opt in without writing or printing on the timing-critical playback path.
/// Identifiers are paired with open/front epochs, since native player addresses may be reused.
@MainActor final class VLCLoopTrace {
    let began = CACurrentMediaTime()
    private let limit = 512
    private(set) var records: [String] = []
    private var counts: [String: Int] = [:]
    private(set) var omitted = 0
    private let timingLimit = 128
    private(set) var timings: [String] = []
    private(set) var timingOmitted = 0
    private var observationCount = 0
    private var observationTotal = 0.0
    private var observationMax = 0.0
    private var longestObservation = "-"

    /// Observe actual use of the scheduled prepared A-B turn, at most once per epoch.
    private(set) var omittedABGuardEpochs: Set<CFTimeInterval> = []

    func noteOmittedABGuard(epoch: CFTimeInterval) -> Bool {
        guard omittedABGuardEpochs.count < 32 else { return false }
        return omittedABGuardEpochs.insert(epoch).inserted
    }

    /// Separate forced-fallback experiment only, off for ordinary playback.
    var omitEarlyFullRepeatStandbyPause = false
    private(set) var omittedStandbyPauseOpens: Set<CFTimeInterval> = []

    func noteOmittedStandbyPause(opened: CFTimeInterval) -> Bool {
        guard omittedStandbyPauseOpens.count < 32 else { return false }
        return omittedStandbyPauseOpens.insert(opened).inserted
    }

    /// Record the cost of the trace itself separately from the native call.
    /// No printing or extra native queries on the timing-critical path.
    func observation(_ event: String, cost: CFTimeInterval) {
        observationCount += 1; observationTotal += cost
        if cost > observationMax { observationMax = cost; longestObservation = event }
    }

    var observationSummary: String {
        "count=\(observationCount) totalMS=\(ms(observationTotal)) maxMS=\(ms(observationMax)) maxEvent=\(longestObservation)"
    }

    func addTiming(_ message: @autoclosure () -> String) {
        let began = CACurrentMediaTime()
        defer { observation("timing-record", cost: CACurrentMediaTime() - began) }
        guard timings.count < timingLimit else { timingOmitted += 1; return }
        timings.append(message())
    }

    func add(_ message: @autoclosure () -> String) {
        guard records.count < limit else { omitted += 1; return }
        records.append(message())
    }

    func take(_ key: String, limit: Int) -> Bool {
        guard records.count < self.limit else { return false }
        let n = counts[key, default: 0]
        guard n < limit else { return false }
        counts[key] = n + 1
        return true
    }

    func ms(_ delta: Double) -> String {
        guard delta.isFinite, abs(delta) < 1e12 else { return "invalid" }
        return String(Int((delta * 1000).rounded()))
    }
    func stamp(_ at: CFTimeInterval?) -> String { at.map { ms($0 - began) } ?? "-" }

    func native(_ player: VLCMediaPlayer, tracks: Bool) -> String {
        let selected = tracks ? player.audioTracks.enumerated().filter { $0.element.isSelected }.map { String($0.offset) }.joined(separator: ",") : "-"
        let muted = player.audio.map { String($0.isMuted) } ?? "-"
        return "id=\(ObjectIdentifier(player)) state=\(player.state.rawValue) playing=\(player.isPlaying) rawMS=\(player.time.value?.intValue ?? -1) vout=\(player.hasVideoOut) muted=\(muted) selectedAudio=\(selected)"
    }
}

extension PlaybackController {
    /// Trace actual observations only. The fixture owns the trace; ordinary debug playback does not allocate one.
    func traceVLCLoop(_ event: String, player: VLCMediaPlayer? = nil, tracks: Bool = false, detail: @autoclosure () -> String = "") {
        guard let trace = vlcLoopTrace else { return }
        let now = CACurrentMediaTime()
        defer { trace.observation(event, cost: CACurrentMediaTime() - now) }
        let delay = turnDeadline.map { trace.ms(now - $0) } ?? "-"
        let front = vlc.map { String(describing: ObjectIdentifier($0)) } ?? "-"
        trace.add("t=\(trace.stamp(now)) \(event) front=\(front) epoch=\(trace.stamp(frontSince)) seekEpoch=\(trace.stamp(seekSince)) " +
                  "deadline=\(trace.stamp(turnDeadline)) deadlineDeltaMS=\(delay) preroll=\(trace.stamp(prerolledAt)) " +
                  "acceptedMS=\(trace.ms(seconds)) lastReport=\(trace.stamp(lastReport?.at)) buffering=\(buffering) wantedAudio=\(audioChoice) " +
                  "\(player.map { trace.native($0, tracks: tracks) } ?? "") \(detail())")
    }

    /// Observe callbacks even when their owner/epoch will cause them to be discarded.
    func traceVLCCallback(_ event: String, from id: ObjectIdentifier, at measuredAt: CFTimeInterval,
                          detail: @autoclosure () -> String, limit: Int? = nil, nativeState: Bool = false) {
        guard let trace = vlcLoopTrace else { return }
        let front = vlc.map { ObjectIdentifier($0) == id } ?? false
        let waiting = standbys.first { ObjectIdentifier($0.player) == id }
        let role: String
        if front { role = "front" }
        else if waiting != nil { role = "standby" }
        else if let successor, ObjectIdentifier(successor.player) == id { role = "successor" }
        else if let leaving, ObjectIdentifier(leaving.player) == id { role = "leaving" }
        else { role = "retired" }
        let epoch = front ? trace.stamp(frontSince) : waiting.map { trace.stamp($0.opened) } ?? "-"
        if let limit, !trace.take("\(event)|\(id)|\(role)|\(epoch)", limit: limit) { return }
        let freshFront = front && measuredAt >= frontSince
        let freshTime = freshFront && measuredAt >= max(seekSince, lastReport?.at ?? 0)
        let observedPlayer: VLCMediaPlayer? = nativeState ? (front ? vlc : waiting?.player) : nil
        traceVLCLoop(event, player: observedPlayer,
                     detail: "source=\(id) role=\(role) sourceEpoch=\(epoch) measured=\(trace.stamp(measuredAt)) deliveryMS=\(trace.ms(CACurrentMediaTime() - measuredAt)) freshFront=\(freshFront) freshTime=\(freshTime) \(detail())")
    }
}
#endif
