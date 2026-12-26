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
/// clear move the other way, so it never flickers at the threshold.
public struct PullLift: Equatable, Sendable {
    /// Points up (from the farthest point down since the last change, and above where the finger
    /// went down) that lift; points down from the highest point that set it down.
    public static let lift = 36.0, drop = 56.0, floor = -24.0
    public private(set) var lifted = false
    private var extreme = 0.0
    public init() {}

    /// `dy`: the finger's travel since it went down (negative is up). Returns whether `lifted` changed.
    public mutating func update(dy: Double) -> Bool {
        guard dy.isFinite else { return false }
        if lifted {
            extreme = min(extreme, dy)
            guard dy - extreme >= Self.drop else { return false }
            lifted = false; extreme = dy
        } else {
            extreme = max(extreme, dy)
            guard dy <= min(Self.floor, extreme - Self.lift) else { return false }
            lifted = true; extreme = dy
        }
        return true
    }
}
