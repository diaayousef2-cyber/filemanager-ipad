import Foundation

/// How large the tiles of the icons view may be wanted, in points.
public enum TileSize {
    /// From small icons on a computer to a few large pictures.
    public static let range = 64.0...320.0
    public static let usual = 180.0
    /// Whole points inside the range.
    public static func settled(_ value: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value.rounded())) : usual
    }
    /// The next size for the keys: the same step to the eye whether tiles are small or large.
    public static func stepped(_ value: Double, larger: Bool) -> Double { settled(settled(value) * (larger ? 1.15 : 1 / 1.15)) }

    /// The size whose tiles come out nearest to `visual`; of several that look the same, the one nearest to `wanted`.
    /// `base` stays when it looks the same too, so that a small movement changes nothing.
    /// - Parameter side: how wide tiles become for a wanted size: they fill the row.
    public static func landing(on visual: Double, wanted: Double, base: Double, side: (Double) -> Double) -> Double {
        guard visual.isFinite, visual > 0 else { return base }
        let sizes = all.map { (size: $0, off: abs(log(max(1, side($0)) / visual))) }
        guard let least = sizes.map(\.off).min() else { return base }
        let alike = sizes.filter { $0.off <= least + 0.02 }.map(\.size)
        guard let best = alike.min(by: { abs($0 - wanted) < abs($1 - wanted) }) else { return base }
        return abs(side(base) - side(best)) < 0.5 ? base : best
    }
    static var all: [Double] { Array(stride(from: range.lowerBound, through: range.upperBound, by: 1)) }
}

/// One section of tiles that change size under the fingers. Its tiles stand in as many columns as fit beside each
/// other, from the leading edge, exactly as large as the fingers ask for; what is left of the row stays free until
/// another column fits. The list lays them out as large as that number of columns allows and they are drawn smaller
/// (`scale`), so nothing is laid out while the number stays the same, and never is a tile cut at the edge.
public struct TileSizing: Equatable, Sendable {
    /// How the tiles stood when it began.
    public let first: TileFit
    /// How they are laid out now.
    public private(set) var fit: TileFit
    /// The sizes the ends of the range give: least and most columns, and the smallest and largest tile.
    private let columns: ClosedRange<Int>, ends: ClosedRange<Double>
    private let width: Double, inset: Double, spacing: Double?
    /// How wide the tiles look now.
    public private(set) var visual: Double

    /// Tiles as wide as the row allows hold on a little while the fingers go on, so that trembling fingers do not
    /// switch between two numbers of columns.
    public static let hold = 1.04

    /// - Parameters:
    ///   - spacing: between the tiles; nil when it follows their size (`TileLook`).
    ///   - fit: how the section is laid out for a wanted size.
    public init(base: Double, width: Double, inset: Double, spacing: Double? = nil, fit: (Double) -> TileFit) {
        let now = fit(base), small = fit(TileSize.range.lowerBound), large = fit(TileSize.range.upperBound)
        first = now; self.fit = now; visual = now.side
        self.width = width; self.inset = inset; self.spacing = spacing
        columns = min(large.columns, now.columns)...max(small.columns, now.columns)
        ends = min(small.side, now.side)...max(large.side, now.side)
    }
    /// What the size is multiplied by, within the ends: past the smallest it gives less and less, past the largest nothing.
    public func held(_ ratio: Double) -> Double {
        guard ratio.isFinite, ratio > 0 else { return visual / first.side }
        let next = first.side * ratio
        return (next < ends.lowerBound ? ends.lowerBound * pow(next / ends.lowerBound, 0.2) : min(ends.upperBound, next)) / first.side
    }
    /// - Parameter ratio: of the section under the fingers, from its `held`.
    public mutating func follow(ratio: Double) {
        guard ratio.isFinite, ratio > 0 else { return }
        visual = min(ends.upperBound, max(1, first.side * ratio))
    }
    /// How large the laid out tiles are drawn.
    public var scale: Double { min(1, visual / fit.side) }
    /// The layout to change to; nil while this one will do.
    public var next: TileFit? {
        var now = fit
        while now.columns > columns.lowerBound, visual > now.side * Self.hold { now = tiles(now.columns - 1) }
        while now.columns < columns.upperBound {
            let more = tiles(now.columns + 1)
            guard visual <= more.side else { break }
            now = more
        }
        return now.columns == fit.columns ? nil : now
    }
    public mutating func lay() { if let next { fit = next } }
    /// How much more of the page than usual has to be laid out so that it is still full just before the next layout.
    public var reserve: Double {
        guard fit.columns < columns.upperBound else { return max(1, 1 / scale) * 1.05 }
        return max(1 / scale, fit.side / tiles(fit.columns + 1).side) * 1.02
    }
    private func tiles(_ count: Int) -> TileFit {
        if count == first.columns { return first }
        let rough = (width - inset * 2) / Double(count)
        return TileFit(columns: count, width: width, spacing: spacing ?? TileLook.spacing(wanted: rough), inset: inset)
    }
    /// The room between the laid out tiles.
    public var gap: Double { Self.gap(fit, width: width, inset: inset) }
    public static func gap(_ fit: TileFit, width: Double, inset: Double) -> Double {
        fit.columns > 1 ? max(0, (width - inset * 2 - fit.side * Double(fit.columns)) / Double(fit.columns - 1)) : 0
    }
    /// The wanted size to keep once the fingers are up: the tiles stay in the rows they are in and only fill them.
    /// Where the row is not full anyway, the size nearest to what is seen.
    public func landing(count: Int, base: Double, fit: (Double) -> TileFit) -> Double {
        let wanted = base * visual / first.side, target = count >= self.fit.columns ? self.fit.side : visual
        return TileSize.landing(on: target, wanted: wanted, base: base) { fit($0).side }
    }
    /// Whether a tile that is `lead` rows from the row that is held stays there. The others fade out and in.
    public static func stays(_ item: Int, from old: Int, to new: Int, held: Int?) -> Bool {
        let before = item / max(1, old) - (held.map { $0 / max(1, old) } ?? 0), after = item / max(1, new) - (held.map { $0 / max(1, new) } ?? 0)
        return before == after
    }
}

/// A page whose tiles are drawn smaller than they are laid out, everything between them as it is: where each place of
/// the layout is drawn, counted from the top of the page.
public struct TilePage: Equatable, Sendable {
    /// The rows of one section, without its title.
    public struct Rows: Equatable, Sendable {
        public let top: Double, bottom: Double, scale: Double
        public init(top: Double, bottom: Double, scale: Double) { self.top = top; self.bottom = max(top, bottom); self.scale = scale }
    }
    public let rows: [Rows]
    /// - Parameter rows: from the top down.
    public init(_ rows: [Rows]) { self.rows = rows }

    /// Where a place of the layout is drawn.
    public func drawn(_ y: Double) -> Double {
        var less = 0.0
        for part in rows {
            guard y > part.top else { break }
            less += (min(y, part.bottom) - part.top) * (1 - part.scale)
        }
        return y - less
    }
    /// The place of the layout that is drawn there.
    public func laid(_ y: Double) -> Double {
        var less = 0.0
        for part in rows {
            guard y > part.top - less else { break }
            let height = (part.bottom - part.top) * part.scale
            if y < part.top - less + height { return part.top + (y - part.top + less) / part.scale }
            less += (part.bottom - part.top) * (1 - part.scale)
        }
        return y + less
    }
    /// What the list scrolls to, as drawn. The page never leaves its ends, so nothing springs back afterwards.
    /// - Parameters:
    ///   - held: the drawn place that stays at `point` on screen. Nil: the title is in view, and everything above the
    ///     tiles stays where it is at `start`.
    public static func offset(held: Double?, point: Double, start: Double, content: Double, height: Double, top: Double, bottom: Double) -> Double {
        min(max(-top, content - height + bottom), max(-top, held.map { $0 - point } ?? start))
    }
}

/// Tiles of a section that are not equally high. Rows align at the top of their pictures. A name in two lines makes
/// only its own row taller, and a tile whose picture is lower than its neighbor's ends below its own text.
public struct TileRows: Equatable, Sendable {
    public struct Frame: Equatable, Sendable { public let column: Int, top: Double, height: Double }
    public let tiles: [Frame]
    public let height: Double
    /// - Parameters:
    ///   - pictures: the height of each tile's picture.
    ///   - texts: what each tile needs below and around it.
    public init(columns: Int, gap: Double, pictures: [Double], texts: [Double]) {
        let columns = max(1, columns), count = min(pictures.count, texts.count)
        var tiles: [Frame] = [], top = 0.0, index = 0
        tiles.reserveCapacity(count)
        while index < count {
            let row = index..<min(count, index + columns), text = texts[row].max() ?? 0
            for item in row { tiles.append(Frame(column: item - index, top: top, height: pictures[item] + text)) }
            top += (pictures[row].max() ?? 0) + text + gap; index = row.upperBound
        }
        self.tiles = tiles; height = max(0, top - gap)
    }
}

extension TileFit {
    /// A few tiles take the whole width, up to about half as large again as wanted: a page with four folders is no
    /// empty page. Small tiles stay small: who wants them small wants that also of four folders.
    public static func filling(_ count: Int, width: Double, wanted: Double, spacing: Double, inset: Double) -> TileFit {
        let usual = TileFit(width: width, wanted: wanted, spacing: spacing, inset: inset)
        guard count > 0, count < usual.columns else { return usual }
        let largest = min(340, wanted * (1 + 0.6 * min(1, max(0, (wanted - 110) / 60))))
        var best = usual
        while best.columns > max(2, count) {
            let columns = best.columns - 1, side = (width - inset * 2 - spacing * Double(columns - 1)) / Double(columns)
            guard side <= largest else { break }
            best = TileFit(width: width, wanted: side - 0.5, spacing: spacing, inset: inset)
            if best.columns > columns { break }
        }
        return best
    }
}

/// How a tile looks at its size: everything shrinks step by step, and what could not be read any more goes.
public struct TileLook: Equatable, Sendable {
    public enum Name: Int, Sendable { case tiny, small, medium, full }
    /// The width it is for, in steps, so that tiles that look the same are the same.
    public let side: Double
    /// Around the picture, inside the card.
    public let padding: Double
    public let radius: Double
    public let name: Name
    /// The count or size below the name.
    public let showsFact: Bool
    /// Without a card, its name in the middle, as icons on a computer.
    public let plain: Bool
    public init(side: Double) {
        let part = Self.part(side)
        self.side = side.isFinite ? (side / 8).rounded() * 8 : TileSize.usual
        padding = (3 + 4 * part).rounded(); radius = (10 + 12 * part).rounded()
        name = side < 84 ? .tiny : side < 112 ? .small : side < 144 ? .medium : .full
        showsFact = side >= 112; plain = side < 96
    }
    /// Between tiles, by the wanted size.
    public static func spacing(wanted: Double) -> Double { (6 + 6 * part(wanted)).rounded() }
    private static func part(_ side: Double) -> Double { side.isFinite ? min(1, max(0, (side - 64) / 86)) : 1 }
}

/// Two fingers on the icons belong to their size: from the moment the second one lands until both are up, no row is
/// selected, opened, lifted, painted or shown pressed, whichever finger came first or stays.
public struct FingerClaim: Equatable, Sendable {
    public private(set) var fingers = 0
    public private(set) var claimed = false
    public init() {}
    /// - Parameter sizes: two fingers change the size here (not in a list, nor while one finger holds for the others or rows are dragged).
    public mutating func down(_ count: Int, sizes: Bool) {
        if fingers == 0 { claimed = false }
        fingers += max(0, count)
        if fingers >= 2, sizes { claimed = true }
    }
    /// The rows hear of the last finger only after this: the claim lasts until `released`.
    public mutating func up(_ count: Int) { fingers = max(0, fingers - max(0, count)) }
    public mutating func released() { if fingers == 0 { claimed = false } }
}

/// Whether a finger resting on empty space begins to hold, so that others pick folders, or is one of two that change
/// the size of the tiles.
public enum HoldStart: Equatable, Sendable {
    case hold
    /// Another finger landed almost with it and is still down: a tap made too soon, or a pinch. Its next movement tells.
    case wait
    case size
    /// - Parameters:
    ///   - others: for every other finger still down, how many seconds after the resting one it landed.
    ///   - spread: how much farther apart or closer the first two are than when they landed.
    public static func decide(others: [Double], spread: Double) -> HoldStart {
        guard !others.isEmpty else { return .hold }
        if abs(spread) > 14 { return .size }
        return others.contains { $0 < 0.25 } ? .wait : .hold
    }
}
