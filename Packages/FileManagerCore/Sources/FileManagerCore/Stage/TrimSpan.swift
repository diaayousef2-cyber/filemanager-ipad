import Foundation

/// The part of a recording that is kept, under two handles. Seconds.
public struct TrimSpan: Equatable, Sendable {
    /// The shortest cut.
    public static let least = 0.1
    public private(set) var start: Double, end: Double
    public let duration: Double
    public var length: Double { end - start }
    public var isWhole: Bool { start <= 0.0005 && end >= duration - 0.0005 }
    private var gap: Double { min(Self.least, duration) }

    public init(start: Double, end: Double, duration: Double) {
        let duration = duration.isFinite ? max(0, duration) : 0, gap = min(Self.least, duration)
        self.duration = duration
        self.start = MediaGeometry.bound(start, 0...max(0, duration - gap), fallback: 0)
        self.end = MediaGeometry.bound(end, min(duration, self.start + gap)...duration, fallback: duration)
    }
    public func startingAt(_ time: Double) -> TrimSpan {
        TrimSpan(start: MediaGeometry.bound(time, 0...max(0, end - gap), fallback: start), end: end, duration: duration)
    }
    public func endingAt(_ time: Double) -> TrimSpan {
        TrimSpan(start: start, end: MediaGeometry.bound(time, min(duration, start + gap)...duration, fallback: end), duration: duration)
    }
    /// The whole cut moved along, its length kept.
    public func moved(by seconds: Double) -> TrimSpan {
        guard seconds.isFinite else { return self }
        let first = min(max(0, start + seconds), max(0, duration - length))
        return TrimSpan(start: first, end: first + length, duration: duration)
    }
    public func holding(_ time: Double) -> Double { time.isFinite ? min(end, max(start, time)) : start }
}
