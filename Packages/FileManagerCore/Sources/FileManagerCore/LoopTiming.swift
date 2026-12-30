import Foundation

/// What both decoders decide the same way about a loop (A–B, or a whole item that repeats itself):
/// where a seek lands, when the copy waiting at the loop's start takes over, how far
/// to advance the thumb between reports.
public enum LoopTiming {
    /// The waiting copy starts this long before the loop's end: about the time it takes to show.
    public static let lead = 0.03

    /// A whole item turns this much before its file's end, while the last picture is still shown: the
    /// decoder must not run out of file first. Never more than half of that picture's time.
    public static func endMargin(length: Double, fps: Double, rate: Double) -> Double {
        guard length.isFinite, length > 0, rate.isFinite, rate > 0 else { return 0 }
        return min(0.025, 0.5 / (FrameMath.fps(fps) * rate), length * 0.05 / rate)
    }

    /// How many players wait so that one is ready at every turn, when opening one takes `cost`
    /// seconds: one, unless the loop comes round faster than that.
    public static func waiting(length: Double, rate: Double, cost: Double, limit: Int = 4) -> Int {
        guard length.isFinite, length > 0, rate.isFinite, rate > 0, cost.isFinite, cost > 0 else { return 1 }
        return Int(min(Double(limit), max(1, (cost * 1.3 * rate / length).rounded(.up))))
    }

    /// Within this of a repeating item's end, a seek starts it over (its end is its start).
    public static let endSnap = 0.05

    /// A seek past an A–B loop's end lands at its start (the loop holds); a seek to the very end of
    /// an item that repeats itself starts it over; any other seek lands as asked.
    public static func target(_ time: Double, start: Double, end: Double, full: Bool) -> Double {
        guard time.isFinite else { return start }
        if full { return time >= end - endSnap ? start : time }
        return time > end ? start : time
    }

    /// Seconds until the turn, from a time reported `age` seconds ago playing at `rate`, or nil when the
    /// report makes no sense. An old report will do as long as nothing interrupted playback since.
    public static func turnDelay(end: Double, reported: Double, age: Double, rate: Double,
                                 length: Double? = nil, fps: Double = 0) -> Double? {
        guard end.isFinite, reported.isFinite, age.isFinite, rate.isFinite, rate > 0, age >= 0, age < 3600 else { return nil }
        let margin = fps.isFinite && fps > 0 ? min(1.0 / 120, 0.5 / (fps * rate)) : lead
        let advance = length.map { min(margin, max(0, $0 / rate * 0.05)) } ?? margin
        return max(0, (end - reported) / rate - age - advance)
    }

    /// VLC reports at quarter-second intervals. Never extrapolate across a long stall
    /// or invent a turn that the decoder hasn't made.
    public static func projected(seconds: Double, age: Double, rate: Double, end: Double) -> Double {
        guard seconds.isFinite, seconds >= 0, end.isFinite, end > 0 else { return 0 }
        guard age.isFinite, age > 0, rate.isFinite, rate > 0 else { return min(seconds, end) }
        return min(end, seconds + min(age, 0.35) * rate)
    }

    /// Dispatch deadlines are not exact. Discard a decoder-start sample only if the
    /// scheduling delay could actually account for a visible half-frame of playback.
    public static func missedHandoff(lateness: Double, fps: Double, rate: Double) -> Bool {
        guard lateness.isFinite, rate.isFinite, rate > 0 else { return true }
        return lateness > min(0.05, max(0.002, 0.5 / (FrameMath.fps(fps) * rate)))
    }

    /// The longest a waiting player is given to get going.
    public static let slowestRestart = 1.5

    /// What the next turn should allow for getting going, after one took `measured`: at once when it was
    /// far too little, else slowly, so that one late report moves nothing.
    public static func restart(_ known: Double, measured: Double) -> Double {
        guard measured.isFinite, (-0.2...slowestRestart).contains(measured) else { return known }
        let value = max(0, measured)
        return value > known + 0.1 ? value : known + (value - known) * 0.25
    }

    /// A short, fast loop can be shorter than VLC's normal preroll. Limit the
    /// hidden part to a fraction of a pass so it can't consume the next turn.
    public static func preroll(length: Double, rate: Double, fps: Double = 0, restart: Double? = nil) -> Double {
        guard length.isFinite, rate.isFinite, rate > 0 else { return 0 }
        // Restart is spent waiting for the first picture. Only the time
        // beyond it advances the media, so keep that part below half a frame.
        // (A transport stream's clock starts well ahead of its pictures.)
        let wake = restart.flatMap { $0.isFinite ? min(slowestRestart, max(0, $0)) : nil } ?? 0
        // A stepped input already has a prepared picture.
        let fraction = restart == nil ? 0.5 : 0.25
        let budget = fps.isFinite && fps > 0 ? min(0.025, fraction / (fps * rate)) : 0.1
        return min(max(wake, budget), max(0, length / rate * (wake > 0.2 ? 0.8 : 0.25)))
    }
}

/// Reject impossible VLCKit interpolation events. The pinned watch-time
/// interpolator sometimes emits a timestamp from the previous input or even
/// seconds beyond the movie. A bounded, wall-clock-consistent anchor prevents
/// that from triggering an early loop or falsely arming a far-off EOF.
public struct VLCRepeatClock: Sendable {
    public private(set) var seconds: Double?
    private var at: Double = 0
    private var origin: Double = 0
    private var originAt: Double = 0
    private var acceptedFirst = false
    private var correction: (seconds: Double, at: Double)?
    /// A short local input sometimes reports successive advancing samples with a
    /// small, constant positive offset. This is evidence of cadence, not of position.
    private var phaseLead: (seconds: Double, at: Double, rate: Double)?

    public init() {}
    public mutating func reset(seconds: Double? = nil, at: Double = 0) {
        self.seconds = seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.at = at.isFinite ? at : 0
        origin = self.seconds ?? 0; originAt = self.at; acceptedFirst = false; correction = nil; phaseLead = nil
    }

    /// A rejected callback which does not reach the filter (e.g. an invalid
    /// duration or negative timestamp) must break the consecutive-sample proof.
    /// Leave the ordinary strict clock and its separate correction untouched.
    public mutating func discardPhaseLeadCandidate() { phaseLead = nil }

    /// Advance only as fast as this input could have played. A backward
    /// correction smaller than the tolerance is not a second playback turn.
    /// A native wrap is permitted only when the previous clock could really
    /// have reached the end; a continuous movie never wraps internally.
    public mutating func accept(_ raw: Double, at now: Double, rate: Double, end: Double,
                                start: Double = 0, mayWrap: Bool = false, frameTolerance: Double? = nil,
                                recoverSmallPhaseLead: Bool = false) -> Double? {
        guard raw.isFinite, now.isFinite, rate.isFinite, rate > 0, rate <= PlaybackSpeed.range.upperBound,
              end.isFinite, end > start, raw >= 0, raw <= end else { correction = nil; phaseLead = nil; return nil }
        guard let previous = seconds else { reset(seconds: raw, at: now); acceptedFirst = true; return raw }
        guard now >= at else { phaseLead = nil; return nil }
        let elapsed = now - at
        let strict = frameTolerance.flatMap { $0.isFinite && $0 > 0 ? min(0.1, max(0.001, $0)) : nil }
        let tolerance = strict ?? min(0.3, max(0.1, 0.1 * rate))
        let projected = previous + elapsed * rate
        if !acceptedFirst, raw >= previous - tolerance, raw <= projected + (strict ?? max(tolerance, 0.25)) {
            seconds = raw; at = now; acceptedFirst = true; phaseLead = nil
            // A prepared first picture has a known physical origin. Keep its
            // wall bound rather than spending the same tolerance twice.
            if strict == nil { origin = raw; originAt = now }
            return raw
        }
        let phase = origin + (now - originAt) * rate
        // A native A-B wrap may report the first new timestamp a few frames
        // ahead of the old interpolation origin (decoder/notification latency).
        // Once both old clocks could have reached B, accept a bounded new-pass
        // anchor rather than rejecting every subsequent timestamp in that pass.
        let wrapSlack = min(0.25, (end - start) * 0.15)
        let wrapLimit = start + min((end - start) * 0.5, max(tolerance, projected - end + tolerance) + wrapSlack)
        if mayWrap, min(projected, phase) >= end - tolerance, raw < previous - tolerance,
           raw >= start - 0.001, raw <= wrapLimit {
            reset(seconds: raw, at: now); acceptedFirst = true; return raw
        }
        if recoverSmallPhaseLead, let strict, raw > phase + strict, raw <= phase + 2 * strict {
            // This window is only for gathering evidence: a candidate raw
            // sample may lead the physical origin by at most one nominal
            // frame. Never publish that lead. Require consecutive progressing
            // samples, with a delta matching real elapsed time.
            correction = nil
            guard let prior = phaseLead else {
                phaseLead = (raw, now, rate)
                return nil
            }
            let dt = now - prior.at, advanced = raw - prior.seconds
            let priorPhase = origin + (prior.at - originAt) * rate
            guard prior.rate == rate, dt > 0, dt <= 0.5,
                  prior.seconds > priorPhase + strict, prior.seconds <= priorPhase + 2 * strict,
                  advanced > 0, abs(advanced - dt * rate) <= min(strict, max(0.003, dt * rate * 0.35)) else {
                // A duplicate, freeze, stale or implausible delta is not a
                // new anchor, and must not seed the next pair.
                phaseLead = nil
                return nil
            }
            phaseLead = (raw, now, rate)
            let bounded = min(raw, phase, end)
            guard bounded > previous else { return nil }
            seconds = bounded; at = now; acceptedFirst = true
            return bounded
        }
        phaseLead = nil
        if let strict, raw > projected + strict, raw <= phase + strict {
            // One delayed source tick must not permanently pin the thumb or
            // miss B. The prepared picture gives an independent, immutable
            // upper bound. Require two *advancing* samples, at the actual
            // playback rate, inside that bound before refreshing the local
            // anchor. An isolated jump or a frozen/repeated sample is not proof.
            if let prior = correction {
                let dt = now - prior.at, advanced = raw - prior.seconds
                guard dt > 0 else { return nil }
                if dt <= 0.5, advanced > 0,
                   abs(advanced - dt * rate) <= min(strict, max(0.003, dt * rate * 0.35)) {
                    correction = nil; seconds = raw; at = now; acceptedFirst = true
                    return raw
                }
            }
            correction = (raw, now)
            return nil
        }
        correction = nil
        guard raw >= previous - tolerance, raw <= min(projected, phase) + tolerance else { return nil }
        // Retain the original anchor across small forward corrections; the
        // tolerance must not accumulate into a false early boundary. Rebase
        // only if the real input has fallen behind the wall clock.
        if raw > previous {
            seconds = raw; at = now
            if strict == nil, raw < phase - tolerance { origin = raw; originAt = now }
            return raw
        }
        return previous
    }
}
