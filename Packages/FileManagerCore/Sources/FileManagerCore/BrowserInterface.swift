import Foundation

// How the browser's bars, tab strip and tab history behave (pure, host-checked). All lengths are points.

/// The bars hang on the page. Near its top they move with it point for point; further down they leave
/// with the finger and stay away, however slowly or often the page is scrolled back, until a flick
/// towards the top brings them back. Only offsets count, so momentum and the finger feel the same.
public struct BrowserBarScroll: Equatable, Sendable {
    /// A flick towards the top of at least this speed (points a second) shows the bars.
    public static let revealSpeed = 1_300.0
    /// A move of more than this many bar heights between two frames is the page jumping (WebKit
    /// restoring or moving it as content changes), never a finger: it leaves the bars as they are.
    public static let jump = 3.0
    public private(set) var visibility = 1.0
    /// How much of the bars stays over the page, apart from what the page's own top makes room for.
    private var held = 1.0
    private var last: Double?

    public init() {}

    /// The page stands `offset` below its rest at the top, and can go `range` further down.
    public mutating func move(offset: Double, range: Double, height: Double, byFinger: Bool) {
        guard offset.isFinite, range.isFinite, height.isFinite, height > 0 else { return }
        guard range >= height * 1.5 else { held = 1; visibility = 1; last = nil; return }
        // Past either end the page only stretches.
        let place = min(range, max(0, offset))
        let moved = place - (last ?? place)
        last = place
        if byFinger, abs(moved) <= height * Self.jump {
            if moved > 0 { held = max(0, held - moved / height) }
            // Bars that are still on their way out turn back with the finger.
            else if held > 0 { held = min(1, held - moved / height) }
        }
        visibility = max(held, Self.room(place, height))
    }

    /// The finger lifts. `velocity` is negative towards the top. Returns a better place to come to rest
    /// when the page would stop with the bars cut in half.
    public mutating func release(velocity: Double, target: Double, height: Double) -> Double? {
        guard velocity.isFinite, target.isFinite, height > 0 else { return nil }
        if velocity <= -Self.revealSpeed { held = 1; visibility = 1; return nil }
        guard held < 1, target > 0, target < height else { return nil }
        return target < height / 2 ? 0 : height
    }

    /// The page stands still: the bars are either there or not. Returns where the page has to go for that.
    public mutating func settle(offset: Double, height: Double) -> Double? {
        guard offset.isFinite, height > 0, visibility > 0, visibility < 1 else { return nil }
        if visibility >= 0.5 { held = 1; visibility = 1; return nil }
        held = 0
        visibility = Self.room(max(0, offset), height)
        return visibility > 0 ? height : nil
    }

    public mutating func reset() { self = Self() }

    private static func room(_ offset: Double, _ height: Double) -> Double { max(0, min(1, 1 - offset / height)) }
}

/// Ordinary tabs in one strip, joined without gaps. They share it evenly, the open one a little wider for its close
/// button; when they would get too narrow the strip scrolls. The open tab goes along until it reaches an end, stays there,
/// shrinks to its icon and title, and the others pass beneath it, so it can always be seen.
public struct BrowserTabStripLayout: Equatable, Sendable {
    public static let narrowest = 123.0, extra = 44.0, stuck = 119.0
    public let count: Int
    public let selected: Int?
    public let viewport: Double
    /// Of an ordinary tab, and of the open one while it lies whole in the strip.
    public let width: Double, active: Double

    public init(count: Int, selected: Int?, viewport: Double) {
        self.count = max(0, count)
        self.selected = selected.flatMap { (0..<max(0, count)).contains($0) ? $0 : nil }
        self.viewport = viewport.isFinite ? max(0, viewport) : 0
        let extra = self.selected == nil || count < 2 ? 0 : Self.extra
        let share = (self.viewport - extra) / Double(max(1, count))
        width = max(min(Self.narrowest, max(72, self.viewport)), share)
        active = min(width + extra, max(self.viewport, 72))
    }

    public func width(_ index: Int) -> Double { index == selected ? active : width }
    /// The leading edge of a tab, counted from the first.
    public func start(_ index: Int) -> Double { Double(index) * width + (selected.map { index > $0 } == true ? active - width : 0) }
    public var contentWidth: Double { count == 0 ? 0 : start(count - 1) + width(count - 1) }
    public var furthest: Double { max(0, contentWidth - viewport) }

    /// Where a tab shows in the strip scrolled by `offset`, and how wide.
    public func place(_ index: Int, offset: Double) -> (x: Double, width: Double) { place(index, at: start(index) - offset) }
    /// The same for a tab whose own place is at `x` now. Only the open one is held at the ends.
    public func place(_ index: Int, at x: Double) -> (x: Double, width: Double) {
        let own = width(index)
        guard index == selected, contentWidth > viewport else { return (x, own) }
        let least = min(own, Self.stuck)
        if x < 0 { return (0, max(least, own + x)) }
        if x + own > viewport { let shown = max(least, min(own, viewport - x)); return (min(x, viewport - shown), shown) }
        return (x, own)
    }

    /// Where a tab whose leading edge is held at `x` would be put down.
    public func slot(at x: Double, offset: Double) -> Int {
        guard count > 1, x.isFinite, offset.isFinite else { return 0 }
        return max(0, min(count - 1, Int(((x + offset) / width).rounded())))
    }

    /// The scroll position that puts a tab in the middle, as far as the strip goes.
    public func centering(_ index: Int) -> Double { max(0, min(furthest, start(index) - (viewport - width(index)) / 2)) }
}

/// Pinned tabs: circles before the strip. They come first in a session, in an order of their own.
public enum BrowserTabPins {
    public static let side = 44.0, gap = 7.0
    /// Pinned tabs first, both kinds in the order they have.
    public static func ordered<Tab>(_ tabs: [Tab], pinned: (Tab) -> Bool) -> [Tab] { tabs.filter(pinned) + tabs.filter { !pinned($0) } }
    /// Where a tab may be put when `index` is asked for: pinned ones among the pinned, the others behind them.
    public static func place(_ index: Int, pinned: Bool, count: Int, total: Int) -> Int {
        pinned ? min(max(0, index), count) : max(count, min(total, index))
    }
    /// What closing many tabs at once leaves alone: everything pinned.
    public static func closing<Tab>(_ tabs: [Tab], pinned: (Tab) -> Bool) -> [Tab] { tabs.filter { !pinned($0) } }
    /// How wide the row of circles is: never more than a third of the room, then it scrolls.
    public static func width(_ count: Int, room: Double) -> Double {
        guard count > 0 else { return 0 }
        return min(Double(count) * side + Double(count - 1) * gap, max(side, room / 3))
    }
    /// The place of a circle held at `x`, in a row scrolled by `offset`.
    public static func slot(at x: Double, offset: Double, count: Int) -> Int {
        guard x.isFinite, offset.isFinite else { return 0 }
        return max(0, min(count - 1, Int(((x + offset) / (side + gap)).rounded())))
    }
}

/// Tabs opened from links remember the tab they came from, so Back can return to it.
public enum BrowserTabChain {
    /// The nearest tab before `id` that is still open.
    public static func origin<ID: Hashable>(of id: ID, openers: [ID: ID], open: Set<ID>) -> ID? {
        var seen: Set<ID> = [id], current = id
        while let next = openers[current], seen.insert(next).inserted {
            if open.contains(next) { return next }
            current = next
        }
        return nil
    }

    /// Every tab with the tab it came from: only open ones, and never in a circle.
    public static func resolved<ID: Hashable>(_ order: [ID], openers: [ID: ID]) -> [ID: ID] {
        let open = Set(order)
        var result: [ID: ID] = [:]
        for id in order {
            guard let found = origin(of: id, openers: openers, open: open) else { continue }
            var current: ID? = found
            while let step = current, step != id { current = result[step] }
            if current == nil { result[id] = found }
        }
        return result
    }

    /// The tab shown once `closing` are gone: the next one opened from the same page, else the page the
    /// closed tab came from, else its neighbour.
    public static func successor<ID: Hashable>(of selected: ID, closing: Set<ID>, order: [ID], openers: [ID: ID]) -> ID? {
        guard closing.contains(selected) else { return selected }
        guard let index = order.firstIndex(of: selected) else { return order.first { !closing.contains($0) } }
        let next = order[(index + 1)...].first { !closing.contains($0) }
        if let next, let opener = openers[selected], openers[next] == opener { return next }
        let open = Set(order).subtracting(closing)
        return origin(of: selected, openers: openers, open: open) ?? next ?? order[..<index].last { !closing.contains($0) }
    }
}

/// The page a tab was closed from with Back: Forward brings the tab back only from there.
/// WebKit makes new list entries when it restores a page, so the place in the list and the address count.
public struct BrowserForwardMark: Equatable, Sendable {
    public enum Place: Equatable, Sendable {
        /// On the page itself; on one before it; or the page has been left for another.
        case here, behind, gone
    }
    private struct Address: Equatable, Sendable {
        let scheme: String, host: String, port: Int?, path: String
    }
    private let depth: Int
    private let address: Address?

    public init(depth: Int, url: URL?) { self.depth = depth; address = Self.key(url) }

    public func place(depth now: Int, url: URL?, ahead: [URL]) -> Place {
        if now == depth { return Self.key(url) == address ? .here : .gone }
        let distance = depth - now - 1
        return ahead.indices.contains(distance) && Self.key(ahead[distance]) == address ? .behind : .gone
    }

    /// A page may rewrite its query and fragment; a different origin or encoded path is never the same page.
    private static func key(_ url: URL?) -> Address? {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = parts.scheme?.lowercased() ?? "", host = parts.host?.lowercased() ?? ""
        let port = parts.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil)
        let path = parts.percentEncodedPath
        return Address(scheme: scheme, host: host, port: port, path: path.isEmpty && !host.isEmpty ? "/" : path)
    }
}

/// Where a tab carried by the finger goes. Along the strip it keeps to the strip's row, so a sideways
/// move only ever moves it sideways and a wobbling finger changes nothing. It leaves the row only once
/// the finger is clearly below the strip, and the page makes room for it (side by side) only once the
/// finger is well inside the page. Both edges have some give, so the tab does not flicker between them.
public struct BrowserTabCarry: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        /// A place in the strip; one half of the page; nowhere (let go, it goes back).
        case strip, page(leading: Bool), none
    }
    /// How far below the strip the finger may stray and still carry the tab along the row, and how far
    /// back up it has to come to take it back there.
    public static let rowSlack = 44.0, rowReturn = 22.0
    /// How far into the page the finger has to go before the page makes room, and how far up it can
    /// come back before the page takes that back.
    public static let pageDepth = 110.0, pageExit = 64.0
    /// A half of the page changes only this far past the middle.
    public static let sideGive = 28.0
    /// Sideways, the row reaches this far past the strip's ends.
    public static let rowReach = 40.0

    public private(set) var target = Target.strip
    public var inRow: Bool { target == .strip }

    public init() {}

    /// The finger is at (`x`, `y`). The strip spans `stripX` across and ends at `stripBottom`; the page
    /// starts at `pageTop` and spans `pageX`, or `pageX` is nil when the page is too narrow for two.
    @discardableResult
    public mutating func move(x: Double, y: Double, stripX: ClosedRange<Double>, stripTop: Double, stripBottom: Double,
                              pageTop: Double, pageX: ClosedRange<Double>?) -> Target {
        guard x.isFinite, y.isFinite else { return target }
        let reach = (stripX.lowerBound - Self.rowReach)...(stripX.upperBound + Self.rowReach)
        let rowFloor = stripBottom + (inRow ? Self.rowSlack : Self.rowReturn)
        if reach.contains(x), y >= stripTop - Self.rowSlack, y <= rowFloor {
            target = .strip
            return target
        }
        guard let pageX, pageX.upperBound - pageX.lowerBound > 0, pageX.contains(x) else { target = .none; return target }
        let depth: Double
        if case .page = target { depth = Self.pageExit } else { depth = Self.pageDepth }
        guard y >= pageTop + depth else { target = .none; return target }
        let middle = (pageX.lowerBound + pageX.upperBound) / 2
        if case .page(let leading) = target {
            target = .page(leading: leading ? x < middle + Self.sideGive : x < middle - Self.sideGive)
        } else {
            target = .page(leading: x < middle)
        }
        return target
    }

    public mutating func reset() { target = .strip }
}
