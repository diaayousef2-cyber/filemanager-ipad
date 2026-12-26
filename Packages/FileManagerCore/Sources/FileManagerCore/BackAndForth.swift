import Foundation

// Back and Forth: a loop goes from A to B, back to A, and so on. The way back is a copy of the
// pictures in the opposite order, made ahead in memory. Everything about it that can be decided
// without a decoder is here. Times are whole ticks of `LoopTimeline.timescale`, so no turn drifts.

/// The pictures of a copy that runs backward, by their times in the media.
///
/// Forward 1 2 3 4, backward 3 2, forward again: the pictures at both ends are shown once at each turn, and
/// every picture stays as long as it does forward. The copy's time 0 is the media at its last picture's
/// beginning; from there it runs down.
public struct BackwardPictures: Equatable, Sendable {
    /// A picture this close to A or B counts as beginning there (times come from clocks of many rates).
    static let slack = Int64(LoopTimeline.timescale) / 1000
    /// When each picture begins, rising.
    private let times: [Int64]
    private let from: Int64
    private let to: Int64

    init?(times: [Int64], from: Int64, to: Int64) {
        guard !times.isEmpty, from < to, zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        self.times = times; self.from = from; self.to = to
    }

    /// Whether the copy was made from all of `start..<end`.
    public func covers(_ start: Double, _ end: Double) -> Bool {
        guard let a = LoopTimeline.ticks(checked: start), let b = LoopTimeline.ticks(checked: end) else { return false }
        return a >= from - Self.slack && b <= to + Self.slack
    }

    /// The part of the media the way back from `end` to `start` runs through, from its upper end down to its
    /// lower one: every picture but the first and the last. Nil where the copy does not reach, and for one or
    /// two pictures, where back and forth is the same as forward.
    public func stretch(_ start: Double, _ end: Double) -> ClosedRange<Double>? {
        guard covers(start, end), let a = LoopTimeline.ticks(checked: start), let b = LoopTimeline.ticks(checked: end) else { return nil }
        let second = first { $0 > a + Self.slack }, after = first { $0 >= b - Self.slack }
        guard second < times.count, after > 0, times[after - 1] > times[second] else { return nil }
        return LoopTimeline.seconds(times[second])...LoopTimeline.seconds(times[after - 1])
    }

    /// Where in the copy the way back from `upper` begins.
    public func place(of upper: Double) -> Double {
        LoopTimeline.seconds(max(0, times[times.count - 1] - (LoopTimeline.ticks(checked: upper) ?? 0)))
    }

    /// The first index whose time passes `test`, which holds from some picture on.
    private func first(_ test: (Int64) -> Bool) -> Int {
        var low = 0, high = times.count
        while low < high { let middle = (low + high) / 2; if test(times[middle]) { high = middle } else { low = middle + 1 } }
        return low
    }
}

/// Reads a stretch of a video from its end to its beginning in windows of at most `room` decoded pictures, and
/// says when each picture is shown in the backward copy. A decoder only runs forward, so each window is
/// decoded forward and written out from its last picture to its first.
///
///     while let window = windows.next { let times = …decode…; for picture in windows.took(times, …) { … } }
public struct BackwardWindows: Sendable {
    public struct Placed: Equatable, Sendable {
        /// Which picture of the window just taken.
        public let picture: Int
        /// When it is shown in the copy, and for how long.
        public let at: Int64
        public let lasts: Int64
    }
    public let room: Int
    private let from: Int64
    private let to: Int64
    private var end: Int64
    private var span: Int64
    /// The picture that follows the next one to be placed, and the last of all.
    private var following: Int64?
    private var last: Int64?
    /// Falling.
    private var times: [Int64] = []

    public init?(from: Double, to: Double, fps: Double, room: Int) {
        guard let a = LoopTimeline.ticks(checked: max(0, from)), let b = LoopTimeline.ticks(checked: to), a < b, room > 0 else { return nil }
        self.from = a; self.to = b; self.room = room; end = b
        // A little less than fits at a steady rate: a picture too many would be decoded twice.
        let estimated = Double(room) * 0.9 / FrameMath.fps(fps) * Double(LoopTimeline.timescale)
        span = estimated >= Double(b - a) ? b - a : max(1, Int64(estimated))
    }

    /// The stretch to decode next; nil when all is done.
    public var next: Range<Int64>? { end > from ? max(from, end - min(span, end - from))..<end : nil }

    /// The window's pictures, rising: at most `room`, the latest ones when there were more (`dropped`; the
    /// others come with the next window). Returns them in the order they are written.
    public mutating func took(_ window: [Int64], dropped: Bool = false) -> [Placed] {
        guard let range = next else { return [] }
        if dropped, let first = window.first { span = max(1, end - first); end = first } else {
            end = range.lowerBound
            // Few pictures (a low or uneven rate): look farther at once.
            if window.count * 2 < room { span = span > Int64.max / 4 ? span : span * 2 }
        }
        var placed: [Placed] = []
        placed.reserveCapacity(window.count)
        for picture in window.indices.reversed() {
            let time = window[picture]
            // The very last picture is only where the way back begins.
            if let following, let last { placed.append(Placed(picture: picture, at: last - following, lasts: following - time)) } else { last = time }
            following = time; times.append(time)
        }
        return placed
    }

    /// The copy's length so far, in ticks.
    public var length: Int64 { (last ?? 0) - (following ?? 0) }
    /// What the copy holds, once `next` is nil.
    public var pictures: BackwardPictures? { BackwardPictures(times: times.reversed(), from: from, to: to) }
}

/// Size and bit rate of a backward copy, so that it fits the memory there is: as good as the original where
/// it can be, then compressed more, then smaller, but never below 720 lines (or the original's own, if fewer).
public struct BackwardPlan: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bitRate: Int
    /// What the copy is expected to take.
    public let bytes: Int

    /// Bits for each picture point, at best and at least.
    private static let best = 0.12, least = 0.05
    private static let lines = 720.0
    /// Part of the room that is planned with: encoders do not meet a rate exactly.
    private static let planned = 0.85

    public init?(seconds: Double, width: Double, height: Double, fps: Double, room: Int) {
        guard seconds.isFinite, seconds > 0, room > 0, let points = Self.points(width, height, fps) else { return nil }
        let allowed = Double(room) * 8 * Self.planned / seconds
        var scale = 1.0
        if allowed < points * Self.least {
            scale = (allowed / (points * Self.least)).squareRoot()
            guard scale >= Self.smallest(width, height) else { return nil }
        }
        func even(_ value: Double) -> Int { max(2, Int((value * scale / 2).rounded()) * 2) }
        self.width = even(width); self.height = even(height)
        bitRate = Int(max(100_000, min(allowed, points * scale * scale * Self.best)))
        let estimate = Double(bitRate) / 8 * seconds / Self.planned
        // Double(Int.max) rounds up. Clamp in floating point before converting a possibly
        // enormous estimate (the encoder's minimum bitrate may exceed the requested budget).
        bytes = estimate >= Double(room) ? room : min(room, max(1_048_576, Int(estimate)))
    }

    /// Budget for decoded 4:2:0 pixel planes (decoder overhead is separate),
    /// distinct from the compressed movie budget. An oversized picture is refused, not multiplied
    /// into an overflowing byte count or silently rounded up to four full frames.
    public static func decodedFrames(width: Int, height: Int, hdr: Bool, room: Int) -> Int? {
        guard (1...16_384).contains(width), (1...16_384).contains(height), room > 0 else { return nil }
        // 4:2:0 planes, rounding odd chroma dimensions up, 16-bit components for HDR.
        let pixels = width * height + 2 * ((width + 1) / 2) * ((height + 1) / 2)
        let bytes = pixels * (hdr ? 2 : 1)
        let count = min(240, room / bytes)
        return count > 0 ? count : nil
    }

    /// The longest stretch, in seconds, that fits into `room`.
    public static func longest(width: Double, height: Double, fps: Double, room: Int) -> Double {
        guard room > 0, let points = points(width, height, fps) else { return 0 }
        let scale = smallest(width, height)
        return Double(room) * 8 * planned / (points * least * scale * scale)
    }

    private static func smallest(_ width: Double, _ height: Double) -> Double { min(1, lines / min(width, height)) }
    /// Picture points a second. Above 120 pictures a second neighbours hardly differ.
    private static func points(_ width: Double, _ height: Double, _ fps: Double) -> Double? {
        guard width.isFinite, height.isFinite, width >= 2, height >= 2, width <= 16_384, height <= 16_384 else { return nil }
        return width * height * min(120, FrameMath.fps(fps))
    }
}
