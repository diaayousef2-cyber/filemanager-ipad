import Foundation

/// How pictures follow a finger: they may hang off the stage's edges but never leave it, throws
/// travel on, a finger at an edge docks, and corners resize around the opposite corner.
public enum StageSnap {
    public enum Corner: CaseIterable, Sendable { case topLeading, topTrailing, bottomLeading, bottomTrailing }

    /// Points a second a downward flick needs to put a picture away.
    public static let putAwaySpeed = 2200.0

    /// Only a quick flick down puts a picture away (to the shelf): mostly downward and at least
    /// `putAwaySpeed`. Throws to the sides or up, and slow ones, just carry the picture on.
    public static func thrownAway(_ frame: StageRect, velocityX: Double, velocityY: Double, bounds: StageRect) -> Bool {
        guard frame.finite, bounds.finite, velocityX.isFinite, velocityY.isFinite, frame.width > 0, frame.height > 0 else { return false }
        return velocityY >= putAwaySpeed && velocityY >= 1.6 * abs(velocityX)
    }

    /// The dock whose edge zone holds the finger: the nearest edge within `edge` points.
    public static func dockZone(x: Double, y: Double, bounds: StageRect, edge: Double) -> StageDockSide? {
        guard x.isFinite, y.isFinite, bounds.finite, bounds.contains(x: x, y: y), edge.isFinite, edge > 0 else { return nil }
        let distances: [(StageDockSide, Double)] = [(.leading, x - bounds.minX), (.trailing, bounds.maxX - x), (.top, y - bounds.minY), (.bottom, bounds.maxY - y)]
        guard let nearest = distances.min(by: { $0.1 < $1.1 }), nearest.1 <= edge else { return nil }
        return nearest.0
    }

    /// How far a finger may waver before what is shown gives way to something else.
    public static let slack = 14.0
    /// What a finger at (`x`, `y`) means, given by `answer`. What is shown `now` holds on a little: as long as it is still the answer
    /// within `slack` points of the finger, a finger resting at a border does not make it come and go.
    public static func steady<Plan: Equatable>(_ now: Plan?, x: Double, y: Double, slack: Double = slack, _ answer: (Double, Double) -> Plan?) -> Plan? {
        let next = answer(x, y)
        guard let now, next != now else { return next }
        for dx in [-slack, 0, slack] {
            for dy in [-slack, 0, slack] where (dx != 0 || dy != 0) && answer(x + dx, y + dy) == now { return now }
        }
        return next
    }

    /// Resizes from `corner` by the finger's travel, the opposite corner staying put, keeping the
    /// media's shape when it is known.
    public static func resize(_ frame: StageRect, corner: Corner, dx: Double, dy: Double, aspect: Double?, bounds: StageRect, minimum: Double) -> StageRect {
        guard frame.finite, bounds.finite, bounds.width > 0, bounds.height > 0 else { return frame.finite ? frame : .zero }
        let dx = MediaGeometry.bound(dx, -100_000...100_000, fallback: 0), dy = MediaGeometry.bound(dy, -100_000...100_000, fallback: 0)
        let left = corner == .topLeading || corner == .bottomLeading, up = corner == .topLeading || corner == .topTrailing
        var width = frame.width + (left ? -dx : dx), height = frame.height + (up ? -dy : dy)
        if let aspect, aspect.isFinite, aspect > 0.05, aspect < 20 {
            // The larger proportional change leads.
            if abs(width - frame.width) / max(1, frame.width) >= abs(height - frame.height) / max(1, frame.height) { height = width / aspect } else { width = height * aspect }
        }
        let anchorX = left ? frame.maxX : frame.minX, anchorY = up ? frame.maxY : frame.minY
        let maxWidth = left ? anchorX - bounds.minX : bounds.maxX - anchorX
        let maxHeight = up ? anchorY - bounds.minY : bounds.maxY - anchorY
        var sized = StageLayout.floating(StageRect(x: 0, y: 0, width: width, height: height), aspect: aspect,
                                         area: StageRect(x: 0, y: 0, width: max(1, maxWidth), height: max(1, maxHeight)), minimum: minimum)
        sized.x = left ? anchorX - sized.width : anchorX
        sized.y = up ? anchorY - sized.height : anchorY
        return inside(sized, bounds)
    }

    /// Moves a frame so at least `keep` points of it (or all of it, when smaller) stay on `bounds`
    /// on each axis: it may hang off any edge. The size never changes.
    public static func keepVisible(_ frame: StageRect, _ bounds: StageRect, keep: Double) -> StageRect {
        guard frame.finite, bounds.finite else { return frame.finite ? frame : .zero }
        let keepX = min(MediaGeometry.bound(keep, 0...10_000, fallback: 0), frame.width, bounds.width)
        let keepY = min(MediaGeometry.bound(keep, 0...10_000, fallback: 0), frame.height, bounds.height)
        let x = min(max(frame.x, bounds.minX - frame.width + keepX), bounds.maxX - keepX)
        let y = min(max(frame.y, bounds.minY - frame.height + keepY), bounds.maxY - keepY)
        return StageRect(x: x, y: y, width: frame.width, height: frame.height)
    }

    /// Two fingers on a picture: it scales by `factor` (keeping the media's shape, between
    /// `minimum` and `area`'s size) and moves with the fingers' midpoint by `dx`, `dy`.
    public static func pinch(_ frame: StageRect, by factor: Double, dx: Double, dy: Double, aspect: Double?, area: StageRect, minimum: Double, keep: Double) -> StageRect {
        guard frame.finite, area.finite, area.width > 0, area.height > 0 else { return frame.finite ? frame : .zero }
        let factor = MediaGeometry.bound(factor, 0.05...20, fallback: 1)
        let dx = MediaGeometry.bound(dx, -100_000...100_000, fallback: 0), dy = MediaGeometry.bound(dy, -100_000...100_000, fallback: 0)
        var sized = StageLayout.floating(StageRect(x: 0, y: 0, width: frame.width * factor, height: frame.height * factor), aspect: aspect,
                                         area: StageRect(x: 0, y: 0, width: area.width, height: area.height), minimum: minimum)
        sized.x = frame.midX + dx - sized.width / 2; sized.y = frame.midY + dy - sized.height / 2
        return keepVisible(sized, area, keep: keep)
    }

    /// Resizes from `corner` by the finger's travel, the opposite corner staying put; the picture
    /// may grow up to `area`'s size whatever its place, and keeps `keep` points on `area`.
    public static func resizeFree(_ frame: StageRect, corner: Corner, dx: Double, dy: Double, aspect: Double?, area: StageRect, minimum: Double, keep: Double) -> StageRect {
        guard frame.finite, area.finite, area.width > 0, area.height > 0 else { return frame.finite ? frame : .zero }
        let left = corner == .topLeading || corner == .bottomLeading, up = corner == .topLeading || corner == .topTrailing
        let anchorX = left ? frame.maxX : frame.minX, anchorY = up ? frame.maxY : frame.minY
        // Room for the full size on the far side of the anchor, wherever the picture is.
        let room = StageRect(x: left ? anchorX - area.width : anchorX, y: up ? anchorY - area.height : anchorY, width: area.width, height: area.height)
        let resized = resize(frame, corner: corner, dx: dx, dy: dy, aspect: aspect, bounds: room, minimum: minimum)
        return keepVisible(resized, area, keep: keep)
    }

    /// How small the full-screen player gets when pulled down by `dy` points in a window `height`
    /// tall: it follows the finger, shrinking to a third at most.
    public static func pullScale(dy: Double, height: Double) -> Double {
        guard dy.isFinite, height.isFinite, height > 0 else { return 1 }
        return max(0.3, min(1, 1 - max(0, dy) / (height * 1.1)))
    }

    /// The scale that shows a full-screen player (`width` × `height`, its media of `aspect` fitted
    /// in it) with its media `target` points wide: a picture's size, for a player swiped up.
    public static func liftScale(width: Double, height: Double, aspect: Double?, target: Double) -> Double {
        guard width.isFinite, height.isFinite, width > 0, height > 0, target.isFinite, target > 0 else { return 1 }
        let shown = fitted(StageRect(x: 0, y: 0, width: width, height: height), aspect: aspect).width
        return max(0.05, min(1, target / max(1, shown)))
    }

    /// Where a player in `frame`, pulled by (`dx`, `dy`) from a point at `anchorX`, `anchorY`
    /// (fractions of the frame), shows: shrunk around that point, which stays under the finger.
    /// `scale` overrides the pull's own shrinking (a player lifted to picture size).
    public static func pulled(_ frame: StageRect, anchorX: Double, anchorY: Double, dx: Double, dy: Double, scale override: Double? = nil) -> StageRect {
        guard frame.finite, anchorX.isFinite, anchorY.isFinite, dx.isFinite, dy.isFinite else { return frame.finite ? frame : .zero }
        let scale = override.flatMap { $0.isFinite && $0 > 0 ? min(1, $0) : nil } ?? pullScale(dy: dy, height: frame.height)
        let ax = min(1, max(0, anchorX)), ay = min(1, max(0, anchorY))
        return StageRect(x: frame.x + ax * frame.width * (1 - scale) + dx, y: frame.y + ay * frame.height * (1 - scale) + dy,
                         width: frame.width * scale, height: frame.height * scale)
    }

    /// The largest rectangle of `aspect` (width ÷ height) centered in `frame`; the frame itself when
    /// the shape is unknown.
    public static func fitted(_ frame: StageRect, aspect: Double?) -> StageRect {
        guard frame.finite, let aspect, aspect.isFinite, aspect > 0.05, aspect < 20 else { return frame }
        let width = min(frame.width, frame.height * aspect), height = width / aspect
        return StageRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

    /// Moves a frame inside `bounds`, shrinking it only when it cannot fit.
    public static func inside(_ frame: StageRect, _ bounds: StageRect) -> StageRect {
        guard frame.finite, bounds.finite else { return frame.finite ? frame : .zero }
        let width = min(frame.width, bounds.width), height = min(frame.height, bounds.height)
        return StageRect(x: min(max(frame.x, bounds.minX), bounds.maxX - width), y: min(max(frame.y, bounds.minY), bounds.maxY - height), width: width, height: height)
    }
}

/// Swiping the full-screen player up lifts it to a picture's size at once, under the finger;
/// moving back down while still holding sets it down full screen again. Each change needs a
/// clear move the other way, so it never flickers at the threshold. On the way to a side a finger
/// drifts up or down a good deal: only what goes down more than sideways sets it down.
public struct PullLift: Equatable, Sendable {
    /// Points up (from the farthest point down since the last change, and above where the finger
    /// went down) that lift; points down from the highest point that set it down.
    public static let lift = 36.0, drop = 56.0, floor = -24.0
    public private(set) var lifted = false
    private var extreme = 0.0
    /// Where the finger was sideways at `extreme`.
    private var beside = 0.0
    public init() {}

    /// `dx`, `dy`: the finger's travel since it went down (negative is left, up). `held`: a place to land is shown, which
    /// it keeps. Returns whether `lifted` changed.
    public mutating func update(dx: Double = 0, dy: Double, held: Bool = false) -> Bool {
        guard dx.isFinite, dy.isFinite else { return false }
        if lifted {
            if held || dy < extreme { extreme = dy; beside = dx }
            guard dy - extreme >= Self.drop, dy - extreme > abs(dx - beside) else { return false }
            lifted = false; extreme = dy
        } else {
            extreme = max(extreme, dy)
            guard dy <= min(Self.floor, extreme - Self.lift) else { return false }
            lifted = true; extreme = dy; beside = dx
        }
        return true
    }
}

/// A finger on an open document: what of it belongs to the file (scrolling, selecting, moving a zoomed page) and what
/// moves the document itself.
public enum DocumentPull {
    /// Whether a movement that begins now takes the document. From its bar it always does. From the page only a full-screen one,
    /// straight down, with the page at its very top and not zoomed.
    public static func takes(fromBar: Bool, full: Bool, scrolled: Double, zoomed: Bool, dx: Double, dy: Double) -> Bool {
        guard dx.isFinite, dy.isFinite, scrolled.isFinite else { return false }
        if fromBar { return true }
        return full && !zoomed && scrolled <= 1 && dy > 0 && dy > 1.5 * abs(dx)
    }
    /// Pulled down it closes. Taken to a side, or up, it becomes a window under the finger.
    public static func takesOut(dx: Double, dy: Double) -> Bool {
        guard dx.isFinite, dy.isFinite else { return false }
        return dy < PullLift.floor || (abs(dx) > 60 && abs(dx) > dy)
    }
    /// Let go close to where it was taken, it stays full screen.
    public static func returns(dx: Double, dy: Double) -> Bool { !(hypot(dx, dy) > 48) }
    /// Let go after pulling a full-screen player or document down: far enough, or flicked.
    public static func closes(dy: Double, speed: Double, fingers: Int = 1) -> Bool {
        fingers == 2 ? dy > 110 || speed > 800 : dy > 90 || (speed > 700 && dy > 20)
    }
}
