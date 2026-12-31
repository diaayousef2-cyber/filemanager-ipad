import Foundation

/// Where the two buttons in the corners of a window stand. Everything is kept as a distance from what the window itself
/// says (its width, the height of the clock, the room its own controls take), so after turning the iPad or in Split View
/// the place is right at once. The bars only correct those distances by a few points, to be exactly in line with theirs.
public struct CornerPlaces: Equatable, Sendable {
    /// From the edge to a button's middle, and from under the clock to it, as the system's bars have them.
    public static let usualInset = 38.0, usualDrop = 27.0
    /// A button's middle further in than this stands beside something that is not always there.
    private static let ordinary = 80.0

    /// The window has been seen once.
    public private(set) var known = false
    public private(set) var width = 0.0
    /// The height of the clock.
    public private(set) var top = 24.0
    private var clear = (leading: 0.0, trailing: 0.0), inset = (leading: usualInset, trailing: usualInset), settled = (leading: false, trailing: false)
    private var drop = usualDrop
    public init() {}

    public var leading: Double { clear.leading + inset.leading }
    public var trailing: Double { clear.trailing + inset.trailing }
    public var middle: Double { top + drop }

    /// - Parameters:
    ///   - leading, trailing: the room the window's own controls take at that end.
    public mutating func fit(width: Double, top: Double, leading: Double = 0, trailing: Double = 0) {
        // Rounded corners are not in the way of a round button; only real controls are.
        func controls(_ room: Double) -> Double { room > 40 ? room : 0 }
        let room = (leading: controls(leading), trailing: controls(trailing))
        if self.width != width || clear != room {
            settled = (false, false)
            if inset.leading > Self.ordinary { inset.leading = Self.usualInset }
            if inset.trailing > Self.ordinary { inset.trailing = Self.usualInset }
        }
        known = true
        self.width = width; self.top = max(0, top); clear = room
    }
    /// A bar across the whole window has settled and says where its own outermost buttons would stand. What lies beside the
    /// gap (Back, the folder above) can push it inwards. Keep the first ordinary inset at
    /// this width, but allow a large temporary gap to become an ordinary inset.
    public mutating func measured(leading: Double?, trailing: Double?, middle: Double, width: Double) {
        func half(_ value: Double) -> Double { (value * 2).rounded() / 2 }
        // Laid out for another size, or a bar on its way.
        guard known, width == self.width, abs(middle - top - Self.usualDrop) <= 10 else { return }
        drop = half(middle - top)
        if let leading, (22...160).contains(leading) {
            let value = half(leading) - clear.leading
            if value >= 16, !settled.leading || (inset.leading > Self.ordinary && value < inset.leading) {
                inset.leading = value; settled.leading = true
            }
        }
        if let trailing, (22...80).contains(trailing) {
            let value = half(trailing) - clear.trailing
            if value >= 16, !settled.trailing {
                inset.trailing = value; settled.trailing = true
            }
        }
    }
    /// What the app itself keeps of the window: docked pictures take the rest, and the corners make room for them.
    public struct Area: Equatable, Sendable {
        public var x: Double, y: Double, width: Double
        public init(x: Double, y: Double, width: Double) { self.x = x; self.y = y; self.width = width }
    }
    /// Where the app begins below pictures docked at the top; nil: under the clock, as always.
    public func lowered(_ area: Area?) -> Double? { area.flatMap { $0.y > top + 40 ? $0.y : nil } }
    /// The buttons' middles from the window's leading and trailing edges and its top. Nil: the app has the whole window.
    public func spots(in area: Area?, rightToLeft: Bool = false) -> (leading: Double, trailing: Double, middle: Double) {
        guard let area, area.width >= 120 else { return (leading, trailing, middle) }
        let left = max(0, area.x), right = max(0, width - area.x - area.width)
        let before = rightToLeft ? right : left, after = rightToLeft ? left : right
        // The window's own controls lie at its edge only.
        return (before > 1 ? before + min(inset.leading, Self.ordinary) : leading, after > 1 ? after + min(inset.trailing, Self.ordinary) : trailing, (lowered(area) ?? top) + drop)
    }
    /// The middle of a button for a window with this frame.
    public func centre(leading side: Bool, x: Double, y: Double, width: Double, area: Area? = nil, rightToLeft: Bool = false) -> (x: Double, y: Double) {
        let spots = spots(in: area, rightToLeft: rightToLeft), inset = side ? spots.leading : spots.trailing
        return (x + (side != rightToLeft ? inset : width - inset), y + spots.middle)
    }
    public static func == (a: Self, b: Self) -> Bool {
        a.known == b.known && a.width == b.width && a.top == b.top && a.drop == b.drop && a.clear == b.clear && a.inset == b.inset && a.settled == b.settled
    }
}
