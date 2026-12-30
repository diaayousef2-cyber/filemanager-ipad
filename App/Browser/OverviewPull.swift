import Observation
import SwiftUI

enum OverviewPullPhase {
    /// 0: the page; 1: the page is its card.
    case moved(CGFloat)
    /// Upwards, in points per second.
    case ended(velocity: CGFloat)
    /// The system took the finger away.
    case cancelled
}

/// The tab overview while the address is pulled up: how far it is, and what becomes of it once the finger lets go.
@MainActor @Observable final class OverviewPull {
    struct Outcome: Equatable {
        let open: Bool
        /// How fast it goes on in that direction, in points per second, and what is left of the way.
        let velocity: CGFloat, rest: CGFloat
    }
    /// The way of the finger: the address is close to the upper edge.
    static let way: ClosedRange<CGFloat> = 60...120

    private(set) var progress: CGFloat
    private(set) var outcome: Outcome?
    @ObservationIgnored private var willOpen: Bool

    init(_ progress: CGFloat) { self.progress = progress; willOpen = progress > 0.5 }

    static func progress(_ up: CGFloat, from start: CGFloat) -> CGFloat { min(1, max(0, up / min(way.upperBound, max(way.lowerBound, start - 10)))) }

    func move(to value: CGFloat) {
        guard outcome == nil else { return }
        progress = value
        if (value > 0.5) != willOpen { willOpen.toggle(); Haptics.select() }
    }
    func end(velocity: CGFloat) {
        guard outcome == nil else { return }
        let way = Self.way.upperBound, open = Design.Motion.projected(progress * way, velocity: velocity) > way / 2
        outcome = Outcome(open: open, velocity: open ? velocity : -velocity, rest: way * (open ? 1 - progress : progress))
    }
    func cancel() { if outcome == nil { outcome = Outcome(open: false, velocity: 0, rest: 0) } }
}
