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
    public enum Direction { case pending, seek, pull }
    /// Decide once. Small diagonal corrections while beginning a seek must not lift the player.
    public static func direction(x: Double, y: Double) -> Direction {
        guard x.isFinite, y.isFinite, hypot(x, y) >= 12 else { return .pending }
        return abs(y) > 2 * abs(x) ? .pull : .seek
    }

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
