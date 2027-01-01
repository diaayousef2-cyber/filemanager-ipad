import Foundation

/// One axis of a picture moved by a finger: near the middle it is held there, gently. Everything is in points on
/// screen, so it feels the same at every zoom.
///
/// Moving slowly past the middle catches it; pushing `release` points further frees it, and it goes on from the
/// middle under the finger. So every place next to the middle can still be chosen, and nothing jumps when it comes
/// free. A quick move is never caught, nor one that starts in the middle.
public struct CenterSnap: Equatable, Sendable {
    /// How close to the middle it is caught, how far a finger pushes to free it, and the speed (points a second)
    /// above which nothing is caught.
    public static let reach = 7.0, release = 10.0, topSpeed = 420.0
    /// Held in the middle now: show the guide.
    public private(set) var held = false
    /// What the finger moved while it was held.
    private var slack = 0.0
    /// Can catch again: it was away from the middle since it was last held.
    private var ready: Bool
    /// Started close to the middle, on this side: only crossing it catches.
    private var side = 0.0
    private var last: (place: Double, time: Double)?

    public static func == (a: Self, b: Self) -> Bool { a.held == b.held && a.slack == b.slack && a.ready == b.ready && a.side == b.side }

    /// - Parameter offset: where the picture is, from the middle, when the finger takes it.
    public init(at offset: Double) {
        let near = offset.isFinite && abs(offset) <= Self.release
        ready = !near || abs(offset) > 0.5
        side = near && abs(offset) > 0.5 ? (offset > 0 ? 1 : -1) : 0
    }

    /// - Parameters:
    ///   - offset: where the finger wants the picture, from the middle.
    ///   - limit: how far it can go either way. With no room worth speaking of there is nothing to hold.
    /// - Returns: where to put it.
    public mutating func moved(to offset: Double, at time: Double, limit: Double) -> Double {
        guard offset.isFinite, time.isFinite else { return 0 }
        let speed = last.map { abs(offset - $0.place) / max(0.001, time - $0.time) } ?? 0
        last = (offset, time)
        guard limit > Self.release * 2 else { held = false; return offset }
        let place = offset - slack
        if held {
            guard abs(place) > Self.release else { return 0 }
            // Free: it goes on from the middle, not from where the finger got to.
            held = false; ready = false; side = 0; slack += place
            return 0
        }
        if !ready {
            if abs(place) > Self.release { ready = true }
            return place
        }
        if side != 0 {
            if abs(place) > Self.release { side = 0 } else if place * side > 0, abs(place) > 1 { return place }
        }
        guard abs(place) <= Self.reach, speed <= Self.topSpeed else { return place }
        held = true; side = 0
        return 0
    }
}
