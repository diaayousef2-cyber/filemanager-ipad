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
