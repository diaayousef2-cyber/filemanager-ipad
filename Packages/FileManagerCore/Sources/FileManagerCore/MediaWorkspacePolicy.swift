import Foundation

public enum MediaArrangement: String, CaseIterable, Codable, Sendable {
    case adaptive, columns, rows, overlay
    public var title: String {
        switch self { case .adaptive: return "Automatic"; case .columns: return "Side by side"; case .rows: return "Stacked"; case .overlay: return "Floating overlays" }
    }
    public var symbol: String {
        switch self { case .adaptive: return "rectangle.3.group"; case .columns: return "rectangle.split.3x1"; case .rows: return "rectangle.split.1x3"; case .overlay: return "pip" }
    }
}

/// Coordinates describe a fraction of the available travel, rather than pixels.
public struct MediaOverlay: Codable, Equatable, Sendable {
    public var x = 1.0, y = 1.0, size = 0.38, opacity = 1.0
    public init() {}
    public var bounded: Self {
        var result = self
        result.x = MediaGeometry.bound(x, 0...1, fallback: 1)
        result.y = MediaGeometry.bound(y, 0...1, fallback: 1)
        result.size = MediaGeometry.bound(size, 0.22...0.60, fallback: 0.38)
        result.opacity = MediaGeometry.bound(opacity, 0.2...1, fallback: 1)
        return result
    }
}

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

public struct MediaRect: Equatable, Sendable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
}

public enum MediaGeometry {
    public static let paneLimit = 3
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
    public static func bound(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
    /// Pure bounded geometry, shared by the UI and property tests.
    public static func frames(width: Double, height: Double, count: Int, arrangement: MediaArrangement, overlays: [MediaOverlay] = []) -> [MediaRect] {
        guard width.isFinite, height.isFinite, width > 0, height > 0, width <= 100_000, height <= 100_000, (1...paneLimit).contains(count) else { return [] }
        if arrangement == .overlay {
            return (0..<count).map { index in
                if index == 0 { return MediaRect(x: 0, y: 0, width: width, height: height) }
                let settings = (index < overlays.count ? overlays[index] : MediaOverlay()).bounded
                let w = min(width, max(min(190, width), width * settings.size))
                let h = min(height, max(min(140, height), height * settings.size))
                return MediaRect(x: (width - w) * settings.x, y: (height - h) * settings.y, width: w, height: h)
            }
        }
        let horizontal = arrangement == .columns || (arrangement == .adaptive && width >= height)
        let dimension = horizontal ? width : height
        let gap = min(8, dimension / Double(count * 4))
        let extent = max(0, (dimension - gap * Double(count - 1)) / Double(count))
        return (0..<count).map { index in
            MediaRect(x: horizontal ? Double(index) * (extent + gap) : 0, y: horizontal ? 0 : Double(index) * (extent + gap), width: horizontal ? extent : width, height: horizontal ? height : extent)
        }
    }
}
