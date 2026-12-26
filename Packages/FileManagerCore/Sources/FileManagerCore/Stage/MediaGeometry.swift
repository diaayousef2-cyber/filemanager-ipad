import Foundation

/// Zoom and pan of one piece of media: `x` and `y` are fractions of the view the picture moved.
public struct MediaViewport: Codable, Equatable, Sendable {
    public var zoom = 1.0, x = 0.0, y = 0.0
    public init() {}
    public var bounded: Self {
        var result = self
        result.zoom = MediaGeometry.bound(zoom, 1...8, fallback: 1)
        let travel = (result.zoom - 1) / 2
        result.x = MediaGeometry.bound(x, -travel...travel, fallback: 0)
        result.y = MediaGeometry.bound(y, -travel...travel, fallback: 0)
        return result
    }
}

/// Resistance shown past a limit while fingers pull: an offset in points and a zoom factor.
public struct MediaStretch: Equatable, Sendable {
    public var x = 0.0, y = 0.0, zoom = 1.0
    public init() {}
}

public enum MediaGeometry {
    /// Clamp travel to the scaled aspect-fit picture, excluding letterboxing.
    public static func viewport(_ value: MediaViewport, sourceWidth: Double, sourceHeight: Double, width: Double, height: Double) -> MediaViewport {
        var result = value.bounded
        let dimensions = [sourceWidth, sourceHeight, width, height]
        guard dimensions.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 100_000 }) else { return result }
        let fit = min(width / sourceWidth, height / sourceHeight)
        let tx = max(0, (sourceWidth * fit * result.zoom - width) / (2 * width))
        let ty = max(0, (sourceHeight * fit * result.zoom - height) / (2 * height))
        result.x = bound(result.x, -tx...tx, fallback: 0); result.y = bound(result.y, -ty...ty, fallback: 0)
        return result
    }
    /// How far something pulled `excess` past its limit shows: less and less the further it goes,
    /// never more than `dimension` (the resistance of a scroll view's edge).
    public static func rubber(_ excess: Double, dimension: Double) -> Double {
        guard excess.isFinite, dimension.isFinite, dimension > 0 else { return 0 }
        let shown = (1 - 1 / (abs(excess) * 0.55 / dimension + 1)) * dimension
        return excess < 0 ? -shown : shown
    }

    /// The resistance shown when fingers ask for `wanted` but only `allowed` is possible, in a view
    /// of `width` × `height` points: an offset in points and a zoom factor around the middle.
    public static func stretch(wanted: MediaViewport, allowed: MediaViewport, width: Double, height: Double) -> MediaStretch {
        guard width.isFinite, height.isFinite, width > 0, height > 0, wanted.zoom.isFinite, wanted.zoom > 0, allowed.zoom > 0 else { return MediaStretch() }
        var result = MediaStretch()
        result.x = rubber((wanted.x - allowed.x) * width, dimension: width * 0.5)
        result.y = rubber((wanted.y - allowed.y) * height, dimension: height * 0.5)
        let ratio = wanted.zoom / allowed.zoom
        result.zoom = ratio < 1 ? 1 - rubber(1 - ratio, dimension: 0.45) : 1 + rubber(ratio - 1, dimension: 0.3)
        return result
    }

    public static func bound(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
}
