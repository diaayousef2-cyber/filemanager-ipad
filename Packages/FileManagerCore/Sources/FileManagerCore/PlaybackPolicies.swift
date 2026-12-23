import Foundation

// Pure playback rules shared by the player, the editor preview and the tests.

/// Maps between the source timeline and the edited (trimmed, re-timed) preview timeline.
public struct EditTimeMap: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let speed: Double
    public init?(edits: VideoEdits, duration: Double) {
        guard (try? edits.validate(duration: duration)) != nil else { return nil }
        start = edits.trimStart; end = edits.end(duration: duration); speed = edits.speed
    }
    /// Length of the edited result.
    public var duration: Double { (end - start) / speed }
    public func edited(fromSource time: Double) -> Double {
        guard time.isFinite else { return 0 }
        return min(duration, max(0, (time - start) / speed))
    }
    public func source(fromEdited time: Double) -> Double {
        guard time.isFinite else { return start }
        return min(end, max(start, start + time * speed))
    }
}

/// A–B repeat. One action cycles: set A → set B → clear.
public struct ABLoop: Codable, Hashable, Sendable {
    public static let minimumLength = 0.2
    public var start: Double
    public var end: Double?
    public init(start: Double, end: Double? = nil) { self.start = start; self.end = end }
    public var complete: Bool { end != nil }
    public var persistable: Bool {
        guard start.isFinite, start >= 0, let end, end.isFinite else { return false }
        return end - start >= Self.minimumLength - 0.000001
    }

    /// The loop after the A–B action at `time`.
    public static func next(_ loop: ABLoop?, at time: Double, duration: Double) -> ABLoop? {
        guard time.isFinite, duration.isFinite, duration > 0 else { return nil }
        let t = min(duration, max(0, time))
        guard let loop else { return ABLoop(start: t) }
        guard loop.end == nil else { return nil }
        if t - loop.start >= minimumLength { return ABLoop(start: loop.start, end: t) }
        if loop.start - t >= minimumLength { return ABLoop(start: t, end: loop.start) }
        return loop
    }

    /// The loop with A moved to `start` and/or B to `end`, kept inside the media and at least
    /// `minimumLength` long: an edge pushed into the other stops short of it.
    public func placing(start newStart: Double? = nil, end newEnd: Double? = nil, duration: Double) -> ABLoop {
        guard duration.isFinite, duration >= Self.minimumLength else { return self }
        var a = min(duration, max(0, start.isFinite ? start : 0))
        var b = end.map { min(duration, max(0, $0.isFinite ? $0 : duration)) }
        if let newStart, newStart.isFinite { a = min(duration, max(0, newStart)) }
        if let newEnd, newEnd.isFinite, b != nil { b = min(duration, max(0, newEnd)) }
        if var bEnd = b {
            if newEnd != nil && newStart == nil { bEnd = max(bEnd, min(duration, a + Self.minimumLength)) }
            a = min(a, bEnd - Self.minimumLength)
            if a < 0 { a = 0; bEnd = Self.minimumLength }
            b = bEnd
        }
        return ABLoop(start: a, end: b)
    }
}

/// What both decoders decide the same way about a loop (A–B, or a whole item that repeats itself):
/// where a seek lands, when the copy waiting at the loop's start takes over, whether it waits in
/// the right place, how far to advance the thumb between reports.
public enum LoopTiming {
    /// The waiting copy starts this long before the loop's end: about the time it takes to show.
    public static let lead = 0.03
    /// A turn is timed once the end is nearer than this; a later report times a farther one.
    public static let horizon = 0.6

    /// VLC may dismantle the output as soon as the last picture is submitted.
    /// Reserve part of that picture's display time for protecting the surface.
    /// Never take more than one frame or 5% of a short pass.
    public static func lastPictureWindow(duration: Double, fps: Double, rate: Double) -> Double {
        guard duration.isFinite, duration > 0, duration <= 3,
              rate.isFinite, rate > 0 else { return 0 }
        return min(0.08, 0.9 / (FrameMath.fps(fps) * rate), duration * 0.05 / rate)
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

    /// Seconds until the turn, from a time reported `age` seconds ago playing at `rate`, or nil while
    /// the end is still farther than `horizon` (or the report makes no sense).
    public static func turnDelay(end: Double, reported: Double, age: Double, rate: Double,
                                 length: Double? = nil, fps: Double = 0) -> Double? {
        guard end.isFinite, reported.isFinite, age.isFinite, rate.isFinite, rate > 0, age >= 0, age < 5 else { return nil }
        let margin = fps.isFinite && fps > 0 ? min(1.0 / 120, 0.5 / (fps * rate)) : lead
        let advance = length.map { min(margin, max(0, $0 / rate * 0.05)) } ?? margin
        let remaining = (end - reported) / rate - age - advance
        guard remaining < horizon else { return nil }
        return max(0, remaining)
    }

    /// A stepped VLC output can retain the picture preceding the input cursor.
    /// Target the end of the first frame for both the step and the resume
    /// seek. Keep the user-visible start at A.
    public static func videoCue(start: Double, end: Double, fps: Double) -> Double {
        guard start.isFinite, start > 0, end.isFinite, end > start else { return 0 }
        let frame = 1 / FrameMath.fps(fps)
        let cursor = start + min(frame, (end - start) * 0.5)
        return min((cursor * 1000).rounded(.up) / 1000, end.nextDown)
    }

    /// VLC reports milliseconds. Allow rounding at A, never an earlier picture or B itself.
    /// A paused frame step can already have advanced one or two frames. The silent
    /// decoder may advance a little more between preparation and the visible cut.
    public static func cued(at time: Double, start: Double, end: Double = .infinity,
                            fps: Double = 0, advance: Double = 0) -> Bool {
        let step = fps.isFinite && fps > 0 ? min(0.5, 2 / fps + 0.002) : 0.5
        return time.isFinite && time >= 0 && time >= start - 0.001 && time < end &&
            time <= start + step + advance
    }

    /// VLC reports at quarter-second intervals. Never extrapolate across a long stall
    /// or invent a turn that the decoder hasn't made.
    public static func projected(seconds: Double, age: Double, rate: Double, end: Double) -> Double {
        guard seconds.isFinite, seconds >= 0, end.isFinite, end > 0 else { return 0 }
        guard age.isFinite, age > 0, rate.isFinite, rate > 0 else { return min(seconds, end) }
        return min(end, seconds + min(age, 0.35) * rate)
    }

    /// A short, fast loop can be shorter than VLC's normal preroll. Limit the
    /// hidden part to a fraction of a pass so it can't consume the next turn.
    public static func preroll(length: Double, rate: Double, fps: Double = 0, restart: Double? = nil) -> Double {
        guard length.isFinite, rate.isFinite, rate > 0 else { return 0 }
        // Restart is spent waiting for the first picture. Only the time
        // beyond it advances the media, so keep that part below half a frame.
        let wake = restart.flatMap { $0.isFinite ? min(0.2, max(0, $0)) : nil } ?? 0
        // A stepped input already has a prepared picture.
        let fraction = restart == nil ? 0.5 : 0.25
        let budget = fps.isFinite && fps > 0 ? min(0.025, fraction / (fps * rate)) : 0.1
        return min(max(wake, budget), max(0, length / rate * 0.25))
    }
}

/// The fastest any player runs (`PlaybackSpeed.range`).
enum PlaybackSpeedLimit { static let fastest = 4.0 }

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

    public init() {}
    public mutating func reset(seconds: Double? = nil, at: Double = 0) {
        self.seconds = seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.at = at.isFinite ? at : 0
        origin = self.seconds ?? 0; originAt = self.at; acceptedFirst = false; correction = nil
    }

    /// Advance only as fast as this input could have played. A backward
    /// correction smaller than the tolerance is not a second playback turn.
    /// A native wrap is permitted only when the previous clock could really
    /// have reached the end; a continuous movie never wraps internally.
    public mutating func accept(_ raw: Double, at now: Double, rate: Double, end: Double,
                                start: Double = 0, mayWrap: Bool = false, frameTolerance: Double? = nil) -> Double? {
        guard raw.isFinite, now.isFinite, rate.isFinite, rate > 0, rate <= PlaybackSpeedLimit.fastest,
              end.isFinite, end > start, raw >= 0, raw <= end else { correction = nil; return nil }
        guard let previous = seconds else { reset(seconds: raw, at: now); acceptedFirst = true; return raw }
        guard now >= at else { return nil }
        let elapsed = now - at
        let strict = frameTolerance.flatMap { $0.isFinite && $0 > 0 ? min(0.1, max(0.001, $0)) : nil }
        let tolerance = strict ?? min(0.3, max(0.1, 0.1 * rate))
        let projected = previous + elapsed * rate
        if !acceptedFirst, raw >= previous - tolerance, raw <= projected + (strict ?? max(tolerance, 0.25)) {
            seconds = raw; at = now; acceptedFirst = true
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

/// A loop as Apple's decoder plays it: one long timeline of the media from `lead` to the loop's
/// end, then the loop again and again (a few minutes of passes), so a turn is no switch and
/// no seek — the decoder reads ahead across it as across any cut. A copy that takes over from
/// another starts its timeline exactly where the other one is (`lead`), so it plays from its own
/// start and never needs a seek before it plays. The timeline's time maps back to the media's.
/// Cuts and seeks share a grid with common audio sample clocks and video frame clocks.
///
/// Every pass is a cut the player prepares before it plays, so a timeline is kept short: a quick
/// one (someone waits for the picture) has a dozen passes and opens at once; the ones built ahead
/// of time while another plays have more. A timeline's end hands over to the next one.
public struct LoopTimeline: Equatable, Sendable {
    /// Divisible by 44,100, 48,000, 90,000 and the 24/30/60k NTSC numerators.
    public static let timescale: Int32 = 35_280_000
    public static let span = 600.0
    public static let maxRepeats = 96
    public static let quickSpan = 60.0
    public static let quickRepeats = 12
    public let start: Double
    public let end: Double
    /// Where in the media the timeline begins (the file's start, or where a copy takes over).
    public let lead: Double
    /// Passes of the loop after the lead-in.
    public let repeats: Int

    public init?(start: Double, end: Double, lead: Double = 0, quick: Bool = false) {
        let scale = Double(Self.timescale)
        guard start.isFinite, end.isFinite, end > 0, end < Double(Int64.max) / scale / 4, lead.isFinite else { return nil }
        let a = (max(0, start) * scale).rounded() / scale, b = (end * scale).rounded() / scale
        guard b - a >= ABLoop.minimumLength - 1e-9 else { return nil }
        self.start = a; self.end = b
        // A copy starting at (or past) the loop's end starts with a pass.
        let from = (min(max(0, lead), b) * scale).rounded() / scale
        self.lead = from >= b ? a : from
        // Minutes of passes after the lead-in, however far into the media the loop is.
        let span = quick ? Self.quickSpan : Self.span, most = quick ? Self.quickRepeats : Self.maxRepeats
        repeats = min(most, max(2, Int((span / (b - a)).rounded(.up))))
    }

    private static func ticks(_ seconds: Double) -> Int64 {
        Int64((seconds * Double(timescale)).rounded())
    }
    private static func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(timescale) }
    private var passTicks: Int64 { Self.ticks(end) - Self.ticks(start) }
    private var introTicks: Int64 { Self.ticks(end) - Self.ticks(lead) }
    public var length: Double { Self.seconds(passTicks) }
    /// The lead-in: the media from `lead` to the loop's end.
    public var leadIn: Double { Self.seconds(introTicks) }
    /// The timeline's length; near it, playback goes on with a fresh copy.
    public var total: Double { Self.seconds(introTicks + Int64(repeats) * passTicks) }
    /// Where in the media the timeline is at `time`.
    public func media(at time: Double) -> Double {
        guard time.isFinite else { return lead }
        // Integer modulo keeps every cut on the same tick, including the last
        // pass of a short loop late in a long recording.
        guard time < Double(Int64.max) / Double(Self.timescale) else { return start }
        let elapsed = Self.ticks(max(0, time)) - introTicks
        if elapsed < 0 { return Self.seconds(Self.ticks(end) + elapsed) }
        return Self.seconds(Self.ticks(start) + elapsed % passTicks)
    }
    /// The timeline's time for a place in the media, or nil when this copy cannot show it (before
    /// where it begins, outside the loop, or past the loop's end).
    public func time(of media: Double) -> Double? {
        guard media.isFinite, media < end else { return nil }
        if media >= lead { return media - lead }
        if media >= start { return leadIn + (media - start) }
        return nil
    }
    /// The stretch of the timeline around `time` that plays the media without a cut: the lead-in
    /// or one pass. A seek allowed to land a little off stays inside it (it would otherwise show
    /// a picture from the other side of a turn).
    public func segment(at time: Double) -> ClosedRange<Double> {
        guard time.isFinite, time >= leadIn else { return 0...leadIn }
        var index = min(Double(repeats - 1), ((time - leadIn) / length).rounded(.down))
        // At a turn the division can land a hair to either side of it.
        if index > 0, leadIn + index * length > time { index -= 1 }
        if index < Double(repeats - 1), leadIn + (index + 1) * length <= time { index += 1 }
        // Both edges by the same sum, so neighbouring passes meet exactly (no gap a time falls into);
        // the last pass ends with the timeline.
        let begin = leadIn + index * length, next = leadIn + (index + 1) * length
        return begin...(index == Double(repeats - 1) ? max(total, next) : next)
    }

    /// Passes of the loop completed by `time` (0 while still in the lead-in).
    public func pass(at time: Double) -> Int {
        guard time.isFinite, time >= 0 else { return 0 }
        let elapsed = Self.ticks(min(total, time)) - introTicks
        guard elapsed >= 0 else { return 0 }
        return min(repeats, Int(elapsed / passTicks) + 1)
    }
}

/// Physical screen edges seek even in a right-to-left interface. The middle always
/// toggles playback, including while zoomed; two-finger gestures control the viewport.
public enum VideoTapZone: Equatable, Sendable {
    case leading, center, trailing
    public static func at(_ fraction: Double) -> Self {
        guard fraction.isFinite else { return .center }
        return fraction <= 0.15 ? .leading : (fraction >= 0.85 ? .trailing : .center)
    }
}

/// Double-tap seeking on a video edge. Repeated skips are accumulated for the HUD only.
public struct TapSeekAccumulator: Sendable {
    public static let window = 0.8
    public static let preferenceKey = "videoDoubleTapSeekSeconds"
    public static let defaultSeconds = 10
    public static let validSeconds = 1...60
    public static func boundedSeconds(_ value: Int) -> Int {
        min(validSeconds.upperBound, max(validSeconds.lowerBound, value))
    }
    public private(set) var direction = 0
    public private(set) var total = 0.0
    private var last = -Double.infinity
    public init() {}
    /// Registers a tap; returns the seconds to seek now (one step) — `total` is the running label.
    public mutating func tap(direction value: Int, at time: Double, seconds: Int = Self.defaultSeconds) -> Double {
        let sign = value >= 0 ? 1 : -1
        if sign != direction || !(time - last <= Self.window && time >= last) { total = 0 }
        let delta = Double(Self.boundedSeconds(seconds) * sign)
        direction = sign; last = time; total += delta
        return delta
    }
    /// True while a following tap would still add up.
    public func active(at time: Double) -> Bool { time >= last && time - last <= Self.window }
    public mutating func reset() { direction = 0; total = 0; last = -.infinity }
}

/// A horizontal swipe across the video seeks; the full width covers a span that grows with
/// the media's length (all of a short clip, a tenth of a long film, 90 s – 10 min).
public enum SwipeSeek {
    public static func span(duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return duration <= 90 ? duration : min(600, max(90, duration * 0.1))
    }
    /// Seek speed for a finger `height` up the video (0 at the bottom, 1 at the top): full speed in
    /// the lowest fifth, slowing smoothly to 3 % at the top. The timeline itself stays fastest.
    public static func rate(height: Double) -> Double {
        guard height.isFinite else { return 1 }
        let h = min(1, max(0, (height - 0.2) / 0.8))
        return max(0.03, (1 - h) * (1 - h))
    }
    /// The swipe's target moved by `delta` points at `rate` of the full speed, kept in the media.
    public static func moved(_ target: Double, by delta: Double, width: Double, duration: Double, rate: Double) -> Double {
        guard target.isFinite, delta.isFinite, width.isFinite, width > 0, duration.isFinite, duration > 0, rate.isFinite else { return target.isFinite ? min(max(0, target), max(0, duration.isFinite ? duration : 0)) : 0 }
        return min(duration, max(0, target + delta / width * span(duration: duration) * min(1, max(0, rate))))
    }
}

/// Playback positions remembered for long media watched part of the way.
public struct ResumePoint: Codable, Equatable, Sendable {
    public var position: Double
    public var duration: Double
    public var updated: Date
    public var name: String
    public init(position: Double, duration: Double, updated: Date, name: String) {
        self.position = position; self.duration = duration; self.updated = updated; self.name = name
    }
}

/// What a person chose for one file (its speed, subtitles, sound), used again the next time it is
/// opened. Only what differs from the defaults is kept.
public struct MediaChoices: Codable, Equatable, Sendable {
    public var rate: Double?
    /// The player's own track names: "off", "external:Film.en.srt", "embedded:0", "audio:1".
    public var subtitle: String?
    public var subtitleDelay: Double?
    public var audio: String?
    public var soundProfile: String?
    public var soundBoost: Double?
    public var updated = Date(timeIntervalSinceReferenceDate: 0)
    public init() {}
    public var isEmpty: Bool { rate == nil && subtitle == nil && subtitleDelay == nil && audio == nil && soundProfile == nil && soundBoost == nil }
    fileprivate static let textBytes = 1024
    /// Usable values only: the book also comes from backups and older versions.
    fileprivate var bounded: MediaChoices {
        var value = self
        func text(_ value: String?) -> String? { value.flatMap { !$0.isEmpty && $0.utf8.count <= Self.textBytes ? $0 : nil } }
        func number(_ value: Double?, _ range: ClosedRange<Double>) -> Double? { value.flatMap { $0.isFinite && range.contains($0) ? $0 : nil } }
        value.subtitle = text(subtitle); value.audio = text(audio); value.soundProfile = text(soundProfile)
        value.rate = number(rate, 0.1...PlaybackSpeedLimit.fastest); value.subtitleDelay = number(subtitleDelay, -30...30); value.soundBoost = number(soundBoost, 0...12)
        if !updated.timeIntervalSinceReferenceDate.isFinite { value.updated = Date(timeIntervalSinceReferenceDate: 0) }
        return value
    }
}

public struct ResumeBook: Codable, Equatable, Sendable {
    public static let capacity = 2_000
    public static let choiceCapacity = 1_000
    private static let keyBytes = 4096, nameBytes = 1024
    /// An escaped JSON byte needs at most six bytes (\u0001). The remaining
    /// 256 cover the entry syntax and three finite floating-point values. A
    /// bound on a read, not an allocation: normal books cost their actual size.
    public static let maximumEncodedBytes = capacity * ((keyBytes + nameBytes) * 6 + 256) + choiceCapacity * ((keyBytes + 3 * MediaChoices.textBytes) * 6 + 512) + 128

    private static func validKey(_ key: String) -> Bool { !key.isEmpty && key.utf8.count <= keyBytes }

    /// A display label, never a file identity. Do not split a grapheme, or
    /// allow a 255-grapheme emoji label to make an otherwise valid book unreadable.
    private static func displayName(_ name: String) -> String {
        if name.utf8.count <= 255 { return name }
        var end = name.startIndex, used = 0
        for _ in 0..<255 {
            guard end != name.endIndex else { break }
            let after = name.index(after: end), length = name[end..<after].utf8.count
            guard length <= nameBytes - used else { break }
            used += length; end = after
        }
        return String(name[..<end])
    }
    /// Only media at least this long, watched at least `minimumPosition`, are remembered.
    public static let minimumDuration = 120.0
    public static let minimumPosition = 60.0
    public private(set) var points: [String: ResumePoint] = [:]
    /// Remembered whatever the media's length, and also after it was watched to its end.
    public private(set) var choices: [String: MediaChoices] = [:]
    public init() {}

    /// Keeps `value` for `key` (nothing chosen: forgets it). True when that changed the book.
    @discardableResult
    public mutating func choose(_ value: MediaChoices, for key: String, now: Date) -> Bool {
        guard Self.validKey(key), now.timeIntervalSinceReferenceDate.isFinite else { return false }
        var next = value.bounded
        next.updated = choices[key]?.updated ?? now
        guard next != choices[key] else { return false }
        if next.isEmpty { return choices.removeValue(forKey: key) != nil }
        next.updated = now; choices[key] = next
        if choices.count > Self.choiceCapacity, let oldest = choices.min(by: { $0.value.updated < $1.value.updated })?.key { choices[oldest] = nil }
        return true
    }

    /// Nothing is remembered near the end; finishing forgets the position.
    public static func finished(position: Double, duration: Double) -> Bool {
        position >= duration - max(15, duration * 0.04)
    }

    /// A skipped update leaves the comparison point intact. Otherwise frequent
    /// subsecond reports can move forever without ever making the book dirty.
    @discardableResult
    public mutating func record(key: String, name: String, position: Double, duration: Double, now: Date, minimumAdvance: Double = 0) -> Bool {
        guard Self.validKey(key), now.timeIntervalSinceReferenceDate.isFinite, position.isFinite, duration.isFinite, duration > 0, position >= 0 else { return false }
        let clamped = min(position, duration)
        if duration < Self.minimumDuration || clamped < Self.minimumPosition || Self.finished(position: clamped, duration: duration) {
            // Watching from the start again (or to the end) forgets the old position.
            guard let old = points[key] else { return false }
            if clamped < Self.minimumPosition && clamped < old.position || Self.finished(position: clamped, duration: duration) {
                points[key] = nil; return true
            }
            return false
        }
        if let previous = points[key], previous.duration == duration,
           previous.position == clamped || abs(previous.position - clamped) < minimumAdvance { return false }
        points[key] = ResumePoint(position: clamped, duration: duration, updated: now, name: Self.displayName(name))
        if points.count > Self.capacity, let oldest = points.min(by: { $0.value.updated < $1.value.updated })?.key { points[oldest] = nil }
        return true
    }

    public func position(for key: String) -> Double? { points[key]?.position }
    public mutating func forget(_ key: String) { points[key] = nil }

    /// Most recently watched first.
    public func recent(limit: Int) -> [(key: String, point: ResumePoint)] {
        points.sorted { $0.value.updated == $1.value.updated ? $0.key < $1.key : $0.value.updated > $1.value.updated }
            .prefix(max(0, limit)).map { ($0.key, $0.value) }
    }

    /// Follows a public rename or move: `from` and every key below `from/` move to `to`.
    public mutating func relocate(from: String, to: String) {
        guard from != to, !from.isEmpty, !to.isEmpty else { return }
        relocate { key in key == from || key.hasPrefix(from + "/") ? to + key.dropFirst(from.count) : key }
    }
    public mutating func relocate(using resolve: (String) -> String?) {
        var next: [String: ResumePoint] = [:]
        for (key, original) in points {
            guard let destination = resolve(key) else { continue }
            // Keep the old identity recoverable if an invalid relocation would
            // otherwise poison the whole book on its next launch.
            let path = Self.validKey(destination) ? destination : key
            var point = original
            if path != key { point.name = Self.displayName((path as NSString).lastPathComponent) }
            if next[path].map({ $0.updated > point.updated }) != true { next[path] = point }
        }
        points = next
        var kept: [String: MediaChoices] = [:]
        for (key, value) in choices {
            guard let destination = resolve(key) else { continue }
            let path = Self.validKey(destination) ? destination : key
            if kept[path].map({ $0.updated > value.updated }) != true { kept[path] = value }
        }
        choices = kept
    }
    /// Forgets `path` and everything below it (deleted public items).
    public mutating func remove(prefix path: String) {
        points = points.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
        choices = choices.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
    }

    /// One compact canonical form for public, sealed and restored history.
    /// Sorting lets identical snapshots skip a write; paths need no JSON slash escaping.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumEncodedBytes else { throw FMError.tooLarge }
        return data
    }

    public static func decode(_ data: Data) throws -> ResumeBook {
        guard data.count <= maximumEncodedBytes else { throw FMError.tooLarge }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    private enum CodingKeys: String, CodingKey { case points, choices }
    private struct PathKey: CodingKey {
        var stringValue: String
        init(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let records = try container.nestedContainer(keyedBy: PathKey.self, forKey: .points)
        let keys = records.allKeys
        guard keys.count <= Self.capacity else { throw FMError.tooLarge }
        points.reserveCapacity(keys.count)
        for key in keys {
            guard Self.validKey(key.stringValue) else { throw FMError.invalidData }
            var point = try records.decode(ResumePoint.self, forKey: key)
            guard point.position.isFinite, point.duration.isFinite, point.updated.timeIntervalSinceReferenceDate.isFinite,
                  point.position >= 0, point.duration > 0, point.position <= point.duration else { throw FMError.invalidData }
            // Older writers used a character limit only. A long display name
            // can be normalized without losing its position or other files.
            point.name = Self.displayName(point.name)
            points[key.stringValue] = point
        }
        // Books written before choices were remembered have none; a damaged choice is only dropped.
        guard let chosen = try? container.nestedContainer(keyedBy: PathKey.self, forKey: .choices) else { return }
        for key in chosen.allKeys.prefix(Self.choiceCapacity) where Self.validKey(key.stringValue) {
            guard let value = try? chosen.decode(MediaChoices.self, forKey: key).bounded, !value.isEmpty else { continue }
            choices[key.stringValue] = value
        }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(points, forKey: .points)
        if !choices.isEmpty { try container.encode(choices, forKey: .choices) }
    }
}

/// Rules of a smart playlist, evaluated live against the library each time it is opened.
public struct SmartRules: Codable, Hashable, Sendable {
    public enum Sort: String, Codable, CaseIterable, Sendable {
        case name, newest, oldest, largest, random
        public var title: String {
            switch self { case .name: return "Name"; case .newest: return "Newest first"; case .oldest: return "Oldest first"; case .largest: return "Largest first"; case .random: return "Random" }
        }
    }
    /// File kind raw values; empty means every regular file.
    public var kinds: [String] = []
    /// A folder key (public path, or a private folder's UUID string). Nil: the whole library.
    public var folder: String?
    public var includeSubfolders = true
    public var nameContains = ""
    /// Modified within this many days. Nil: any date.
    public var modifiedWithinDays: Int?
    public var sort = Sort.newest
    public var limit: Int?
    public init() {}

    public func validate() throws {
        let allowed = Set(FileKind.allCases.filter { $0 != .folder }.map(\.rawValue))
        guard kinds.count <= allowed.count, Set(kinds).count == kinds.count, kinds.allSatisfy(allowed.contains), nameContains.utf8.count <= 256,
              (folder?.utf8.count ?? 0) <= 4096, modifiedWithinDays.map({ (1...36_500).contains($0) }) ?? true,
              limit.map({ (1...10_000).contains($0) }) ?? true else { throw FMError.invalidData }
    }
}

/// What a smart playlist rule sees of one library file.
public struct SmartCandidate: Sendable {
    public var name: String
    public var kind: String
    /// Folder keys from the top of the library down to the file's own folder.
    public var ancestors: [String]
    public var modified: Date
    public var size: Int64
    public init(name: String, kind: String, ancestors: [String], modified: Date, size: Int64) {
        self.name = name; self.kind = kind; self.ancestors = ancestors; self.modified = modified; self.size = size
    }
}

public enum SmartPlaylistEngine {
    public static let fileKinds = Set(FileKind.allCases.filter { $0 != .folder }.map(\.rawValue))

    private struct Matcher {
        let kinds: Set<String>, folder: String?, descendants: Bool, since: Date?, query: String
        init(_ rules: SmartRules, now: Date) {
            kinds = rules.kinds.isEmpty ? fileKinds : fileKinds.intersection(rules.kinds)
            folder = rules.folder; descendants = rules.includeSubfolders
            since = rules.modifiedWithinDays.map { now.addingTimeInterval(-Double($0) * 86_400) }
            query = rules.nameContains.trimmingCharacters(in: .whitespaces)
        }
        func accepts(_ item: SmartCandidate) -> Bool {
            guard kinds.contains(item.kind), since.map({ item.modified >= $0 }) ?? true else { return false }
            if let folder, !(descendants ? item.ancestors.contains(folder) : item.ancestors.last == folder) { return false }
            return query.isEmpty || item.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// The number that will appear in a rule preview. No indices, sorting or
    /// randomization; a limited rule stops at its last displayable match.
    public static func matchCount(_ rules: SmartRules, candidates: [SmartCandidate], now: Date) -> Int {
        matchCount(rules, candidates: candidates, now: now, checkpoint: {})
    }
    public static func matchCount(_ rules: SmartRules, candidates: [SmartCandidate], now: Date,
                                  checkpoint: () throws -> Void) rethrows -> Int {
        let cap = min(candidates.count, max(0, rules.limit ?? .max))
        guard cap > 0 else { return 0 }
        let matcher = Matcher(rules, now: now)
        var count = 0
        for i in candidates.indices {
            if i & 511 == 0 { try checkpoint() }
            if matcher.accepts(candidates[i]) { count += 1; if count == cap { break } }
        }
        return count
    }

    /// Deterministic for an album evaluation's seed. The standard uniform
    /// bounded sampler avoids modulo bias, including when a row arrives late.
    private struct AlbumRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var x = state
            x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
            x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
            return x ^ (x >> 31)
        }
    }

    /// The worst retained candidate is at the root. Replacing it skips allocating
    /// and ordering every match merely to choose a limited album's best k.
    private static func siftDown(_ heap: inout [Int], from start: Int, before: (Int, Int) -> Bool) {
        var root = start
        let value = heap[root]
        while root < heap.count / 2 {
            var worse = root * 2 + 1
            if worse + 1 < heap.count, before(heap[worse], heap[worse + 1]) { worse += 1 }
            if !before(value, heap[worse]) { break }
            heap[root] = heap[worse]; root = worse
        }
        heap[root] = value
    }

    /// Indices of matching candidates in album order. An unlimited album
    /// materializes every match; a small limited one retains only k indices.
    public static func evaluate(_ rules: SmartRules, candidates: [SmartCandidate], now: Date, entropy: UInt64) -> [Int] {
        evaluate(rules, candidates: candidates, now: now, entropy: entropy, checkpoint: {})
    }
    public static func evaluate(_ rules: SmartRules, candidates: [SmartCandidate], now: Date, entropy: UInt64,
                                checkpoint: () throws -> Void) rethrows -> [Int] {
        let cap = min(candidates.count, max(0, rules.limit ?? .max))
        guard cap > 0 else { return [] }
        let matcher = Matcher(rules, now: now)
        let bounded = cap <= candidates.count / 2
        var kept: [Int] = []
        if bounded { kept.reserveCapacity(min(cap, 256)) }
        if rules.sort == .random {
            var rng = AlbumRandom(state: entropy), seen = 0
            for i in candidates.indices {
                if i & 511 == 0 { try checkpoint() }
                guard matcher.accepts(candidates[i]) else { continue }
                seen += 1
                if !bounded || kept.count < cap { kept.append(i) }
                else {
                    let slot = Int.random(in: 0..<seen, using: &rng)
                    if slot < cap { kept[slot] = i }
                }
            }
            for i in kept.indices.dropFirst().reversed() {
                if i & 1023 == 0 { try checkpoint() }
                let j = Int.random(in: 0...i, using: &rng)
                kept.swapAt(i, j)
            }
        } else {
            let before: (Int, Int) -> Bool
            switch rules.sort {
            case .name:
                before = { i, j in let c = candidates[i].name.localizedStandardCompare(candidates[j].name); return c == .orderedSame ? i < j : c == .orderedAscending }
            case .oldest:
                before = { i, j in let a = candidates[i].modified, b = candidates[j].modified; return a == b ? i < j : a < b }
            case .newest:
                before = { i, j in let a = candidates[i].modified, b = candidates[j].modified; return a == b ? i < j : a > b }
            case .largest:
                before = { i, j in let a = candidates[i].size, b = candidates[j].size; return a == b ? i < j : a > b }
            case .random: preconditionFailure("Handled by the reservoir above")
            }
            var heapified = false
            for i in candidates.indices {
                if i & 511 == 0 { try checkpoint() }
                guard matcher.accepts(candidates[i]) else { continue }
                if !bounded || kept.count < cap { kept.append(i); continue }
                if !heapified {
                    for root in (0..<(kept.count / 2)).reversed() { siftDown(&kept, from: root, before: before) }
                    heapified = true
                }
                if before(i, kept[0]) { kept[0] = i; siftDown(&kept, from: 0, before: before) }
            }
            var comparisons = 0
            try kept.sort { i, j in
                comparisons &+= 1; if comparisons & 1023 == 0 { try checkpoint() }
                return before(i, j)
            }
        }
        return kept.count <= cap ? kept : Array(kept.prefix(cap))
    }
}

/// Frame-by-frame mode: frame numbers, timecodes and the seek speed under the finger.
public enum FrameMath {
    /// A usable frame rate: the media's, else 30.
    public static func fps(_ value: Double) -> Double { value.isFinite && value >= 1 && value <= 1000 ? value : 30 }
    /// The frame shown at `seconds` (counted from 0).
    public static func frame(at seconds: Double, fps rate: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int(min(Double(Int32.max), (seconds * fps(rate) + 1e-6).rounded(.down)))
    }
    /// How many frames the media has.
    public static func count(duration: Double, fps rate: Double) -> Int {
        guard duration.isFinite, duration > 0 else { return 0 }
        return max(1, Int(min(Double(Int32.max), (duration * fps(rate)).rounded(.up))))
    }
    /// A time a quarter into `frame`, so seeking there shows that frame and no neighbour.
    public static func time(ofFrame frame: Int, fps rate: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        let last = count(duration: duration, fps: rate) - 1
        let clamped = min(max(0, frame), last)
        let start = Double(clamped) / fps(rate)
        // A partial final frame can end before its usual quarter-frame probe. Stay inside
        // its actual extent rather than asking the decoder for a frame exactly at EOF.
        return min(duration.nextDown, start + min(0.25 / fps(rate), max(0, duration - start) / 2))
    }
    /// 1:02:03:14 (hours only when needed) — the frame within its second last.
    public static func timecode(_ seconds: Double, fps rate: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "–:––:––" }
        let rate = fps(rate), whole = Int(seconds), frames = min(Int(rate.rounded(.up)) - 1, Int(((seconds - Double(whole)) * rate + 1e-6).rounded(.down)))
        let body = whole >= 3600 ? String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60) : String(format: "%d:%02d", whole / 60, whole % 60)
        return body + String(format: ":%02d", max(0, frames))
    }
    /// Seek speed for a finger `height` above the timeline (0 there, 1 at the top): full speed at the
    /// timeline, slowing smoothly to 1 % near the top.
    public static func rate(height: Double) -> Double {
        guard height.isFinite else { return 1 }
        let h = min(1, max(0, height))
        return max(0.01, pow(1 - h, 3))
    }
    /// The range count is constant time even for multi-hour, high-rate media. Saturate
    /// rather than overflow for the full representable integer range.
    public static func rangeCount(from: Int, to: Int, every: Int, limit: Int = .max) -> Int {
        guard limit > 0 else { return 0 }
        let low = max(0, min(from, to)), high = max(0, max(from, to)), step = max(1, every)
        return min(limit - 1, (high - low) / step) + 1
    }
    /// The frames a range export saves: allocate only when the user actually starts the export.
    public static func frames(from: Int, to: Int, every: Int, limit: Int) -> [Int] {
        let low = max(0, min(from, to)), step = max(1, every)
        return (0..<rangeCount(from: from, to: to, every: every, limit: limit)).map { low + $0 * step }
    }
}

/// Independent reasons a decoder must stay silent. A reason ending never
/// resumes through the other; a denied interruption or explicit pause cancels
/// the saved intent for both. Duplicate callbacks are idempotent.
public struct PlaybackSuspension: Equatable, Sendable {
    public private(set) var covered = false
    public private(set) var interrupted = false
    public private(set) var resumeWanted = false
    public var active: Bool { covered || interrupted }
    public init() {}
    @discardableResult public mutating func cover(wantsPlay: Bool) -> Bool {
        guard !covered else { return false }
        if !active { resumeWanted = wantsPlay }
        covered = true; return true
    }
    @discardableResult public mutating func beginInterruption(wantsPlay: Bool) -> Bool {
        guard !interrupted else { return false }
        if !active { resumeWanted = wantsPlay }
        interrupted = true; return true
    }
    public mutating func uncover() -> Bool {
        guard covered else { return false }
        covered = false; return takeResume()
    }
    public mutating func endInterruption(shouldResume: Bool) -> Bool {
        guard interrupted else { return false }
        interrupted = false
        if !shouldResume { cancelResume() }
        return takeResume()
    }
    public mutating func cancelResume() { resumeWanted = false }
    private mutating func takeResume() -> Bool {
        guard !active, resumeWanted else { return false }
        resumeWanted = false; return true
    }
}

/// A timeout is not confirmation of a decoded frame. Superseded previews
/// yield to a newer touch; an exact final seek receives a bounded extra wait.
public enum PlaybackSeekDeadline: Equatable, Sendable {
    case supersede, waitForDecoder, abandon
    public static func action(dragging: Bool, hasNewer: Bool, extended: Bool) -> Self {
        if dragging || hasNewer { return .supersede }
        return extended ? .abandon : .waitForDecoder
    }
}

/// One pass over decoded mono PCM. The old path divided by a floating-point
/// bin width and normalized every individual sample. Walk bin boundaries once
/// and retain integer magnitudes; normalize only the at-most-4096 final bins.
public struct WaveformEnvelope: Sendable {
    private let expected: Int
    private var magnitudes: [UInt32]
    private var bin = 0, frame = 0, boundary: Int

    public init?(duration: Double, sampleRate: Int, bins: Int) {
        let frames = duration * Double(sampleRate)
        guard frames.isFinite, frames > 0, sampleRate > 0, (1...4096).contains(bins),
              frames < Double(Int.max / (bins + 1)) else { return nil }
        expected = max(1, Int(frames.rounded(.up)))
        magnitudes = Array(repeating: 0, count: bins)
        boundary = (expected + bins - 1) / bins
    }
    public mutating func append(_ samples: UnsafeBufferPointer<Int16>) {
        var i = 0
        let count = magnitudes.count
        while i < samples.count {
            while bin + 1 < count, frame >= boundary {
                bin += 1; boundary = ((bin + 1) * expected + count - 1) / count
            }
            let n = bin + 1 == count ? samples.count - i : min(samples.count - i, boundary - frame)
            var peak = magnitudes[bin]
            for index in i..<(i + n) { peak = max(peak, Int32(samples[index]).magnitude) }
            magnitudes[bin] = peak
            i += n; frame += n
        }
    }
    public func normalized() -> [Float] {
        guard frame > 0 else { return [] }
        let top = max(Float(0.05 * 32768), Float(magnitudes.max() ?? 0))
        return magnitudes.map { min(1, Float($0) / top) }
    }
}
