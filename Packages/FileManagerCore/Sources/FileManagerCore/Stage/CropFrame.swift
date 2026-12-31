import Foundation

/// The part of an upright, already turned picture that is kept: fractions of it, measured from its top left
/// (`VideoEdits` counts from the bottom). `shape` below is the wanted width ÷ height in these fractions:
/// the wanted aspect divided by the picture's.
public struct CropFrame: Equatable, Sendable {
    public enum Handle: CaseIterable, Sendable {
        case topLeading, top, topTrailing, trailing, bottomTrailing, bottom, bottomLeading, leading
        /// -1 the left (top) edge moves, 1 the right (bottom) one, 0 neither.
        public var x: Double { switch self { case .topLeading, .bottomLeading, .leading: return -1; case .topTrailing, .bottomTrailing, .trailing: return 1; case .top, .bottom: return 0 } }
        public var y: Double { switch self { case .topLeading, .topTrailing, .top: return -1; case .bottomLeading, .bottomTrailing, .bottom: return 1; case .leading, .trailing: return 0 } }
    }
    /// The smallest side the editor's rules allow.
    public static let least = 0.1
    public static let whole = CropFrame(x: 0, y: 0, width: 1, height: 1)
    public private(set) var x: Double, y: Double, width: Double, height: Double
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var isWhole: Bool { width > 0.9995 && height > 0.9995 }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.width = MediaGeometry.bound(width, Self.least...1, fallback: 1)
        self.height = MediaGeometry.bound(height, Self.least...1, fallback: 1)
        self.x = MediaGeometry.bound(x, 0...max(0, 1 - self.width), fallback: 0)
        self.y = MediaGeometry.bound(y, 0...max(0, 1 - self.height), fallback: 0)
    }
    public init(_ edits: VideoEdits) {
        self.init(x: edits.cropX, y: 1 - edits.cropY - edits.cropHeight, width: edits.cropWidth, height: edits.cropHeight)
    }
    public func write(to edits: inout VideoEdits) {
        if isWhole { edits.cropX = 0; edits.cropY = 0; edits.cropWidth = 1; edits.cropHeight = 1; return }
        edits.cropWidth = width; edits.cropHeight = height
        edits.cropX = min(x, 1 - width); edits.cropY = min(max(0, 1 - y - height), 1 - height)
    }

    /// Moved whole, stopping at the picture's edges.
    public func moved(dx: Double, dy: Double) -> CropFrame {
        CropFrame(x: x + (dx.isFinite ? dx : 0), y: y + (dy.isFinite ? dy : 0), width: width, height: height)
    }

    /// One handle follows the finger; the opposite edge or corner stays where it is. With a `shape` an edge
    /// grows evenly to both sides of its middle.
    public func resized(_ handle: Handle, dx: Double, dy: Double, shape: Double? = nil) -> CropFrame {
        let dx = MediaGeometry.bound(dx, -2...2, fallback: 0), dy = MediaGeometry.bound(dy, -2...2, fallback: 0)
        let midX = x + width / 2, midY = y + height / 2
        let roomX = handle.x > 0 ? 1 - x : handle.x < 0 ? maxX : 2 * min(midX, 1 - midX)
        let roomY = handle.y > 0 ? 1 - y : handle.y < 0 ? maxY : 2 * min(midY, 1 - midY)
        var w = width + handle.x * dx, h = height + handle.y * dy
        if let shape = Self.usable(shape) {
            // The edge that moved further, for its length, leads.
            let byWidth = handle.y == 0 || (handle.x != 0 && abs(w - width) / width >= abs(h - height) / height)
            if !byWidth { w = h * shape }
            let top = min(roomX, roomY * shape), low = min(top, max(Self.least, Self.least * shape))
            w = min(top, max(low, w)); h = w / shape
        } else {
            w = handle.x == 0 ? width : min(roomX, max(Self.least, w))
            h = handle.y == 0 ? height : min(roomY, max(Self.least, h))
        }
        let left = handle.x > 0 ? x : handle.x < 0 ? maxX - w : midX - w / 2
        let upper = handle.y > 0 ? y : handle.y < 0 ? maxY - h : midY - h / 2
        return CropFrame(x: left, y: upper, width: w, height: h)
    }

    /// Two fingers: the frame grows with their spread around its middle and moves with them.
    public func pinched(by scale: Double, dx: Double, dy: Double, shape: Double? = nil) -> CropFrame {
        let factor = MediaGeometry.bound(scale, 0.05...20, fallback: 1)
        var w = width * factor, h = height * factor
        if let shape = Self.usable(shape) {
            let top = min(1, shape), low = min(top, max(Self.least, Self.least * shape))
            w = min(top, max(low, w)); h = w / shape
        } else { w = min(1, max(Self.least, w)); h = min(1, max(Self.least, h)) }
        return CropFrame(x: x + width / 2 + (dx.isFinite ? dx : 0) - w / 2, y: y + height / 2 + (dy.isFinite ? dy : 0) - h / 2, width: w, height: h)
    }

    /// The largest frame of a shape around this one's middle, moved in where it would stick out.
    public func shaped(_ shape: Double) -> CropFrame {
        guard let shape = Self.usable(shape) else { return self }
        let w = min(1, shape), h = w / shape
        return CropFrame(x: x + width / 2 - w / 2, y: y + height / 2 - h / 2, width: w, height: h)
    }

    /// The same part of the picture after the picture was turned a quarter to the right.
    public var turned: CropFrame { CropFrame(x: 1 - y - height, y: x, width: height, height: width) }

    private static func usable(_ shape: Double?) -> Double? { shape.flatMap { $0.isFinite && $0 > 0.02 && $0 < 50 ? $0 : nil } }
}
