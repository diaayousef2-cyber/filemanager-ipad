import Foundation

/// What a player is doing, as one value for the interface to follow and animate.
public enum PlaybackActivity: String, Equatable, Sendable, CaseIterable {
    /// Nothing to show yet: the file is being opened.
    case opening
    case playing, paused
    /// Playing, but waiting for data or the decoder.
    case buffering
    /// Still on its way to a place asked for a moment ago.
    case seeking
    /// A finger moves the picture.
    case scrubbing
    /// Held back by the system or the privacy cover; it goes on by itself.
    case suspended
    case ended, failed, closed
}

/// The one state machine behind play, pause, scrubbing, the end, covers and interruptions. The
/// decoders follow it and never decide: every change is one of the events below, so a combination
/// that makes no sense (playing under a finger, playing while covered) cannot be reached.
public struct PlaybackTransport: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case idle, opening, open, ended, closed }
    public enum Intent: Equatable, Sendable {
        case paused, playing
        /// Still while a seek or a scrub finishes; then it plays.
        case playAfterSeek
    }

    public private(set) var phase = Phase.idle
    public private(set) var intent: Intent
    /// The decoder was told to play: what the play button and the Lock Screen show.
    public private(set) var running = false
    public private(set) var scrubbing = false
    public private(set) var suspension = PlaybackSuspension()

    public init(playing: Bool) { intent = playing ? .playing : .paused }

    public var wantsPlay: Bool { intent == .playing }
    public var resumesAfterSeek: Bool { intent == .playAfterSeek }
    public var suspended: Bool { suspension.active }
    public var started: Bool { phase != .idle }
    public var closed: Bool { phase == .closed }
    public var ended: Bool { phase == .ended }
    /// Whether it plays once nothing holds it back any more: what a snapshot remembers.
    public var wouldPlay: Bool { suspended ? suspension.resumeWanted : intent != .paused }

    // MARK: Events

    /// The first start only; false for a second one.
    @discardableResult public mutating func open() -> Bool { guard phase == .idle else { return false }; phase = .opening; return true }
    /// A decoder can show the media.
    public mutating func opened() { if phase == .opening { phase = .open } }
    public mutating func close() { phase = .closed; intent = .paused; running = false; scrubbing = false }

    /// Asked to play. False while something holds it back (that remembers the wish instead).
    @discardableResult public mutating func play() -> Bool {
        guard !closed, !suspended else { return false }
        intent = .playing; scrubbing = false
        return true
    }
    /// The decoder was told to play (or opened playing).
    public mutating func run() {
        running = wantsPlay && !suspended && !scrubbing && !closed
        if running { leaveEnd() }
    }
    /// `keepingResume`: a cover or an interruption pauses it, and it goes on afterwards.
    public mutating func pause(keepingResume: Bool = false) {
        if !keepingResume { suspension.cancelResume() }
        intent = .paused; running = false
    }
    /// The picture is seeked first and plays on from there.
    public mutating func playAfterSeek() { if !closed, intent == .paused { intent = .playAfterSeek } }

    @discardableResult public mutating func beginScrub() -> Bool {
        guard !closed, !scrubbing else { return false }
        if intent == .playing { intent = .playAfterSeek }
        scrubbing = true; running = false; leaveEnd()
        return true
    }
    public mutating func endScrub() { scrubbing = false }
    /// The seek could not land: it stays where it is, silent, rather than play from somewhere else.
    public mutating func seekFailed() { if intent == .playAfterSeek { intent = .paused } }
    /// Another decoder takes over in the middle of a seek: the wish goes with it.
    public mutating func seekDropped() { if intent == .playAfterSeek { intent = .playing } }

    public mutating func reachEnd() { guard !closed else { return }; phase = .ended; intent = .paused; running = false }
    public mutating func leaveEnd() { if phase == .ended { phase = .open } }

    /// True when it was not covered before: the caller pauses, keeping the wish to resume.
    public mutating func cover() -> Bool { suspension.cover(wantsPlay: intent != .paused) }
    public mutating func uncover() -> Bool { suspension.uncover() }
    /// `pausedMomentsAgo`: the system stopped the player just before it said why.
    public mutating func interrupt(pausedMomentsAgo: Bool) -> Bool { suspension.beginInterruption(wantsPlay: intent != .paused || pausedMomentsAgo) }
    public mutating func endInterruption(shouldResume: Bool) -> Bool { suspension.endInterruption(shouldResume: shouldResume) }

    /// The state for the interface, with what the decoder reports beside it.
    public func activity(failed: Bool, ready: Bool, waiting: Bool, seeking: Bool) -> PlaybackActivity {
        if closed { return .closed }
        if failed { return .failed }
        if suspended { return .suspended }
        if scrubbing { return .scrubbing }
        if ended { return .ended }
        if !ready { return .opening }
        if seeking { return .seeking }
        if running { return waiting ? .buffering : .playing }
        return .paused
    }
}

/// Seeks asked for faster than a decoder can answer: one is under way at a time, and of those that
/// come meanwhile only the newest is sought next. A picture therefore follows a finger as fast as
/// the decoder allows and always ends at the last place asked for.
public struct SeekQueue: Equatable, Sendable {
    public private(set) var pending: Double?
    /// The seek under way; an answer with another number is an old one.
    public private(set) var inFlight: Int?
    public private(set) var token = 0
    /// A slow exact seek was already given extra time.
    public private(set) var extended = false
    /// How long pictures take on this file: far from a key frame, many must be decoded.
    public private(set) var cost = 0.0
    public var busy: Bool { inFlight != nil || pending != nil }
    public init() {}

    public enum Landing: Equatable, Sendable { case stale, next, settled(finished: Bool) }

    public mutating func ask(_ target: Double) { if target.isFinite { pending = target } }
    /// The next seek to make, or nil while one is under way.
    public mutating func start() -> (token: Int, target: Double)? {
        guard inFlight == nil, let target = pending else { return nil }
        pending = nil; token &+= 1; inFlight = token; extended = false
        return (token, target)
    }
    /// `seconds`: how long a preview under a finger took (nil when it says nothing about the file).
    public mutating func land(_ token: Int, finished: Bool, seconds: Double? = nil) -> Landing {
        guard inFlight == token else { return .stale }
        inFlight = nil; extended = false
        // Falls slowly, so a few fast key-frame seeks do not switch exactness back on at once.
        if finished, let seconds, seconds.isFinite, seconds >= 0 { cost = max(seconds, cost * 0.97) }
        return pending != nil ? .next : .settled(finished: finished)
    }
    /// The seek under way took too long.
    public mutating func overdue(_ token: Int, dragging: Bool) -> PlaybackSeekDeadline? {
        guard inFlight == token else { return nil }
        let action = PlaybackSeekDeadline.action(dragging: dragging, hasNewer: pending != nil, extended: extended)
        if action == .waitForDecoder { extended = true }
        return action
    }
    /// Nothing asked for so far matters any more.
    public mutating func cancel() { token &+= 1; pending = nil; inFlight = nil; extended = false }

    /// How far a picture may be from the place under a finger, in seconds: next to nothing, unless
    /// this file is slow to seek; then a nearby key frame that keeps up beats an exact one that
    /// comes late. Near means near on the media's own scale.
    public func slack(duration: Double, streamed: Bool = false) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return min(streamed ? 0.5 : cost > 0.12 ? max(2, min(12, duration / 60)) : 0.08, max(0.04, duration * 0.03))
    }
}
