import Foundation

/// Files and the browser side by side in one window: which of them leads, and how much of the width it has.
public struct ScreenSplit: Codable, Equatable, Sendable {
    public enum Screen: String, Codable, Sendable {
        case files, browser
        public var other: Screen { self == .files ? .browser : .files }
    }
    /// Neither gets narrower than this.
    public static let least = 340.0
    /// Pushed to less than this, a screen closes as the finger lets go.
    public static let closing = 170.0
    /// The left half begins this far below the top of the app: the button starts out in that corner.
    public static let cornerDepth = 110.0

    public private(set) var leading: Screen
    /// The leading screen's part of the width, as it was asked for.
    public private(set) var share: Double
    /// The one touched last. Keys go to it.
    public var used: Screen

    public init(leading: Screen, share: Double = 0.5, used: Screen? = nil) {
        self.leading = leading; self.share = share.isFinite ? min(1, max(0, share)) : 0.5; self.used = used ?? leading
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(leading: try values.decode(Screen.self, forKey: .leading), share: try values.decode(Double.self, forKey: .share), used: try values.decode(Screen.self, forKey: .used))
    }

    public static func fits(_ width: Double) -> Bool { width.isFinite && width >= 2 * least }

    /// The leading screen's width. A window that is too narrow for both, for a moment, is halved.
    public static func leadingWidth(_ share: Double, in width: Double) -> Double {
        guard width.isFinite, width > 0, share.isFinite else { return 0 }
        guard fits(width) else { return (width / 2).rounded() }
        return min(width - least, max(least, (width * share).rounded()))
    }
    public func width(of screen: Screen, in width: Double) -> Double {
        let first = Self.leadingWidth(share, in: width)
        return screen == leading ? first : max(0, width - first)
    }
    /// The middle of a screen, from the left, with something `between` the two.
    public func middle(of screen: Screen, in width: Double, between: Double = 0) -> Double {
        let own = self.width(of: screen, in: width)
        return screen == leading ? own / 2 : width + between - own / 2
    }
    public mutating func setShare(_ value: Double, in width: Double) {
        guard value.isFinite, width.isFinite, width > 0 else { return }
        share = Self.leadingWidth(value, in: width) / width
    }
    /// The share with which `screen` stays `points` wide in another width: what changed, the other one takes. Only when that one
    /// has its least does `screen` give way too.
    public func holding(_ screen: Screen, at points: Double, in width: Double) -> Double {
        guard points.isFinite, points > 0, width.isFinite, width > 0 else { return share }
        return Self.leadingWidth(screen == leading ? points / width : 1 - points / width, in: width) / width
    }
    /// The two change sides and keep their widths.
    public mutating func swap() { leading = leading.other; share = 1 - share }

    /// The divider under a finger, `x` from the leading edge: the share it stands for, and what would close there.
    public func divided(at x: Double, in width: Double) -> (share: Double, closes: Screen?) {
        guard x.isFinite, width.isFinite, width > 0 else { return (share, nil) }
        let closes = x < Self.closing ? leading : x > width - Self.closing ? leading.other : nil
        // The middle holds on a little.
        let wanted = abs(x / width - 0.5) < 0.012 ? 0.5 : x / width
        return (Self.leadingWidth(wanted, in: width) / width, closes)
    }

    /// Where the carried corner button would put its screen: true at the left, false at the right, nil nowhere.
    /// `x` and `y` are measured from the top left of what the app has of the window. The side shown `now` holds on a little: a finger
    /// that rests at its border must not move both screens again and again.
    public static func landsLeft(x: Double, y: Double, in width: Double, now: Bool? = nil) -> Bool? {
        guard fits(width), x.isFinite, y.isFinite else { return nil }
        if x >= width * (now == false ? 0.55 : 0.6) { return false }
        return x <= width * (now == true ? 0.45 : 0.4) && y >= cornerDepth - (now == true ? 24 : 0) ? true : nil
    }
}
