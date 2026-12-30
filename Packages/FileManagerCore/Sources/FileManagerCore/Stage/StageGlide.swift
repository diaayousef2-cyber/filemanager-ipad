import Foundation

/// A thrown picture's flight. It leaves at the finger's speed and slows quickly; past an edge of
/// `bounds` a spring takes over, so it runs on beyond the edge a little and comes back to rest
/// against it, whole. Each axis moves on its own: a diagonal throw stays diagonal until an edge
/// turns it. Pure, and stepped by its caller (once a display frame).
public struct StageGlide: Equatable, Sendable {
    /// Seconds over which friction takes the speed down by e: on open ground a throw travels its
    /// speed times this (a quick flick of 2000 points a second about 260 points).
    public static let friction = 0.13
    /// The edges' spring (per second², per second), critically damped: a picture comes back in
    /// one smooth move and settles against the edge without bouncing.
    public static let stiffness = 160.0, damping = 2 * 160.0.squareRoot()
    /// Under this speed (points a second), at its place, it is at rest.
    public static let rest = 8.0
    /// At most this far past an edge (and never more than half the picture).
    public static let overshoot = 150.0
    /// A flight never lasts longer than this (seconds); it then lands where it rests.
    public static let longest = 3.0

    public private(set) var frame: StageRect
    public private(set) var vx: Double
    public private(set) var vy: Double
    public let bounds: StageRect
    /// Set, the picture may rest hanging off an edge with this much of it (points) still on
    /// `bounds` (a gentle release keeps it tucked away); nil, it rests whole inside (a throw).
    public let keep: Double?
    public private(set) var elapsed = 0.0
    public private(set) var settled = false

    public init(frame: StageRect, velocityX: Double, velocityY: Double, bounds: StageRect, keep: Double? = nil) {
        self.frame = frame.finite ? frame : .zero
        self.bounds = bounds.finite ? bounds : .zero
        self.keep = keep.map { MediaGeometry.bound($0, 0...10_000, fallback: 0) }
        vx = MediaGeometry.bound(velocityX, -8000...8000, fallback: 0)
        vy = MediaGeometry.bound(velocityY, -8000...8000, fallback: 0)
        if !frame.finite || !bounds.finite { settled = true }
    }

    /// The range of the frame's origin that keeps it whole inside `bounds` on one axis (centered
    /// when it is larger), or with `keep`, at least that much of it on them.
    static func range(_ size: Double, _ low: Double, _ length: Double, keep: Double? = nil) -> ClosedRange<Double> {
        if let keep {
            let shown = min(keep, size, length)
            return (low - size + shown)...(low + length - shown)
        }
        let high = low + length - size
        return high >= low ? low...high : (low + (length - size) / 2)...(low + (length - size) / 2)
    }

    /// Where the frame rests: the nearest place inside its range.
    public var resting: StageRect {
        let x = Self.range(frame.width, bounds.x, bounds.width, keep: keep), y = Self.range(frame.height, bounds.y, bounds.height, keep: keep)
        return StageRect(x: min(max(frame.x, x.lowerBound), x.upperBound), y: min(max(frame.y, y.lowerBound), y.upperBound), width: frame.width, height: frame.height)
    }

    /// Moves the flight on by `dt` seconds; returns whether it has come to rest.
    @discardableResult
    public mutating func step(_ dt: Double) -> Bool {
        guard !settled else { return true }
        let dt = MediaGeometry.bound(dt, 0...0.1, fallback: 0)
        elapsed += dt
        let xs = Self.range(frame.width, bounds.x, bounds.width, keep: keep), ys = Self.range(frame.height, bounds.y, bounds.height, keep: keep)
        let limitX = min(Self.overshoot, frame.width / 2), limitY = min(Self.overshoot, frame.height / 2)
        var left = dt
        while left > 1e-9 {
            let h = min(left, 1.0 / 240)
            left -= h
            Self.advance(&frame.x, &vx, xs, limit: limitX, h)
            Self.advance(&frame.y, &vy, ys, limit: limitY, h)
        }
        let inX = xs.contains(frame.x) || abs(frame.x - min(max(frame.x, xs.lowerBound), xs.upperBound)) < 0.5
        let inY = ys.contains(frame.y) || abs(frame.y - min(max(frame.y, ys.lowerBound), ys.upperBound)) < 0.5
        if (inX && inY && abs(vx) < Self.rest && abs(vy) < Self.rest) || elapsed >= Self.longest {
            frame = resting; vx = 0; vy = 0; settled = true
        }
        return settled
    }

    /// The largest speed at an edge that carries a picture at most `limit` past it (the spring's
    /// greatest stretch for a speed v is v times this factor).
    static let reach: Double = {
        let omega = stiffness.squareRoot(), zeta = damping / (2 * omega)
        guard zeta < 1 else { return 1 / (omega * exp(1.0)) }
        let root = (1 - zeta * zeta).squareRoot()
        return exp(-zeta / root * atan(root / zeta)) / omega
    }()

    private static func advance(_ p: inout Double, _ v: inout Double, _ range: ClosedRange<Double>, limit: Double, _ h: Double) {
        if range.contains(p) {
            v *= exp(-h / friction)
            p += v * h
            // Leaving over an edge: no faster than what carries it `limit` past it.
            if !range.contains(p) {
                let cap = max(0, limit) / reach
                v = min(max(v, -cap), cap)
            }
        } else {
            let edge = p < range.lowerBound ? range.lowerBound : range.upperBound
            v += (-stiffness * (p - edge) - damping * v) * h
            p += v * h
            // Back over the edge: it rests against it (a step may carry it a hair too far).
            if range.contains(p) { p = edge; v = 0 }
        }
    }
}
