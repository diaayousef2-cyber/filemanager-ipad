import Foundation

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

/// A loop as Apple's decoder plays it: one long timeline of the media from `lead` to the loop's
/// end, then the loop again and again (a few minutes of passes), so a turn is no switch and
/// no seek — the decoder reads ahead across it as across any cut. A copy that takes over from
/// another starts its timeline exactly where the other one is (`lead`), so it plays from its own
/// start and never needs a seek before it plays. The timeline's time maps back to the media's.
/// Cuts and seeks share a grid with common audio sample clocks and video frame clocks.
///
/// Back and forth (`back`), the way back stands before every pass and once more at the end, so the next
/// timeline begins with the media at A as it does for a plain loop.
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
    /// A tenth of a millisecond: how far inside a picture the way back is cut and read, so that rounding never
    /// shows the picture beside it.
    public static let inside = 0.0001
    public let start: Double
    public let end: Double
    /// Where in the media the timeline begins (the file's start, or where a copy takes over).
    public let lead: Double
    /// Passes of the loop after the lead-in.
    public let repeats: Int
    /// The media the way back runs through, from the upper end down (nil: the loop only goes forward).
    public let back: ClosedRange<Double>?

    public init?(start: Double, end: Double, lead: Double = 0, back: ClosedRange<Double>? = nil, quick: Bool = false) {
        let scale = Double(Self.timescale)
        guard start.isFinite, end.isFinite, end > 0, end < Double(Int64.max) / scale / 4, lead.isFinite else { return nil }
        let a = (max(0, start) * scale).rounded() / scale, b = (end * scale).rounded() / scale
        guard b - a >= ABLoop.minimumLength - 1e-9 else { return nil }
        self.start = a; self.end = b
        // A copy starting at (or past) the loop's end starts with a pass.
        let from = (min(max(0, lead), b) * scale).rounded() / scale
        self.lead = from >= b ? a : from
        self.back = back.flatMap { $0.lowerBound >= a - Self.inside && $0.upperBound <= b + Self.inside && $0.upperBound > $0.lowerBound ? $0 : nil }
        // Minutes of passes after the lead-in, however far into the media the loop is.
        let span = quick ? Self.quickSpan : Self.span, most = quick ? Self.quickRepeats : Self.maxRepeats
        let round = b - a + (self.back.map { $0.upperBound - $0.lowerBound } ?? 0)
        repeats = min(most, max(2, Int((span / round).rounded(.up))))
        // A malicious long-duration header can fit one pass (and its reverse)
        // in Int64, yet overflow when repetitions and the intro are added.
        // Reserve enough headroom for conversion to seconds and back, too.
        let (body, repeatedOverflow) = roundTicks.multipliedReportingOverflow(by: Int64(repeats))
        let (forwardEnd, introOverflow) = body.addingReportingOverflow(introTicks)
        let (whole, tailOverflow) = forwardEnd.addingReportingOverflow(backTicks)
        guard !repeatedOverflow, !introOverflow, !tailOverflow, whole < Int64.max - 4096 else { return nil }
    }

    static func ticks(_ seconds: Double) -> Int64 {
        Int64((seconds * Double(timescale)).rounded())
    }
    /// The same for a time from outside: nil when it is none.
    static func ticks(checked seconds: Double) -> Int64? {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max) / Double(timescale) / 4 else { return nil }
        return ticks(seconds)
    }
    static func seconds(_ ticks: Int64) -> Double { Double(ticks) / Double(timescale) }
    private var passTicks: Int64 { Self.ticks(end) - Self.ticks(start) }
    private var introTicks: Int64 { Self.ticks(end) - Self.ticks(lead) }
    private var backTicks: Int64 { back.map { Self.ticks($0.upperBound) - Self.ticks($0.lowerBound) } ?? 0 }
    /// The way back and the pass after it.
    private var roundTicks: Int64 { backTicks + passTicks }
    /// One pass forward.
    public var length: Double { Self.seconds(passTicks) }
    /// The way back (0: none).
    public var backLength: Double { Self.seconds(backTicks) }
    /// The lead-in: the media from `lead` to the loop's end.
    public var leadIn: Double { Self.seconds(introTicks) }
    /// The timeline's length; near it, playback goes on with a fresh copy.
    public var total: Double { Self.seconds(introTicks + Int64(repeats) * roundTicks + backTicks) }

    /// Ticks since the lead-in ended (negative within it).
    private func elapsed(_ time: Double) -> Int64 { Self.ticks(max(0, time)) - introTicks }

    /// Where in the media the timeline is at `time`.
    public func media(at time: Double) -> Double {
        guard time.isFinite else { return lead }
        // Integer modulo keeps every cut on the same tick, including the last
        // pass of a short loop late in a long recording.
        guard let tick = Int64(exactly: (max(0, time) * Double(Self.timescale)).rounded()) else { return start }
        let elapsed = tick - introTicks
        if elapsed < 0 { return Self.seconds(Self.ticks(end) + elapsed) }
        let phase = elapsed % roundTicks
        if let back, phase < backTicks { return max(start, Self.seconds(Self.ticks(back.upperBound) - phase) - Self.inside) }
        return Self.seconds(Self.ticks(start) + phase - backTicks)
    }
    /// Whether the picture runs backward at `time`.
    public func goesBack(at time: Double) -> Bool {
        guard back != nil, time.isFinite, time < total else { return false }
        let elapsed = elapsed(time)
        return elapsed >= 0 && elapsed % roundTicks < backTicks
    }
    /// The timeline's time for a place in the media, always on a way forward, or nil when this copy cannot
    /// show it (before where it begins, outside the loop, or past the loop's end).
    public func time(of media: Double) -> Double? {
        guard media.isFinite, media < end else { return nil }
        if media >= lead { return media - lead }
        if media >= start { return leadIn + backLength + (media - start) }
        return nil
    }

    /// The pieces after the lead-in, each without a cut: passes, or ways back and passes in turn.
    private var pieces: Int { back == nil ? repeats : repeats * 2 + 1 }
    /// When piece `index` begins (the timeline's end, after the last one).
    private func edge(_ index: Int) -> Double {
        guard back != nil else { return Self.seconds(introTicks + Int64(index) * passTicks) }
        return Self.seconds(introTicks + Int64(index / 2) * roundTicks + Int64(index % 2) * backTicks)
    }
    private func piece(_ elapsed: Int64) -> Int {
        let (rounds, phase) = max(0, elapsed).quotientAndRemainder(dividingBy: roundTicks)
        let index = back == nil ? Int(rounds) : Int(rounds) * 2 + (phase < backTicks ? 0 : 1)
        return min(pieces - 1, index)
    }
    /// The stretch of the timeline around `time` that plays the media without a cut: the lead-in, one pass or
    /// one way back. A seek allowed to land a little off stays inside it (it would otherwise show
    /// a picture from the other side of a turn).
    public func segment(at time: Double) -> ClosedRange<Double> {
        guard time.isFinite, time >= leadIn else { return 0...leadIn }
        var index = piece(elapsed(min(time, total)))
        // At a turn the rounding can land a hair to either side of it.
        while index > 0, edge(index) > time { index -= 1 }
        while index < pieces - 1, edge(index + 1) <= time { index += 1 }
        return edge(index)...edge(index + 1)
    }

    /// Turns made by `time` (0 while still in the lead-in): passes begun, and ways back.
    public func pass(at time: Double) -> Int {
        guard time.isFinite, time >= 0 else { return 0 }
        let elapsed = elapsed(min(total, time))
        return elapsed < 0 ? 0 : piece(elapsed) + 1
    }
}
