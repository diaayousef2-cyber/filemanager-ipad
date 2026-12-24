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

/// Tiles that change size under the fingers. The list lays its tiles out only a few times on the way; between that
/// they are drawn larger or smaller (`scale`), exactly as large as the fingers ask for. Laid out anew, they look as
/// large as the moment before: only their order across the row changes.
public struct TileSizing: Equatable, Sendable {
    /// The wanted size at the start.
    public let base: Double
    private let first: Double
    /// How wide the tiles become at the ends of the range: with few of them side by side that is not the size itself.
    private let ends: ClosedRange<Double>
    /// How wide the tiles under the fingers look now, a little past those ends when the fingers go on.
    public private(set) var visual: Double
    /// The size the list is laid out for.
    public private(set) var laid: Double
    private var laidSide: Double

    /// Drawn tiles stay between these times their laid out size. Below the first the edges of the screen would be
    /// empty; above the second tiles near the fingers would push too many others out of view.
    public static let least = 0.96, most = 1.45

    /// - Parameter side: how wide tiles become for a wanted size, for the row under the fingers.
    public init(base: Double, side: (Double) -> Double) {
        self.base = max(1, base); first = max(1, side(self.base))
        let low = max(1, side(TileSize.range.lowerBound)), high = max(1, side(TileSize.range.upperBound))
        ends = min(low, first)...max(high, first)
        visual = first; laid = self.base; laidSide = first
    }
    /// What the fingers ask for, as a wanted size.
    public var wanted: Double { base * visual / first }
    public var scale: Double { visual / laidSide }

    /// - Parameter ratio: how many times farther apart the fingers are than at the start.
    public mutating func follow(ratio: Double) { if ratio.isFinite, ratio > 0 { ask(base * ratio) } }
    /// Past the ends of the range it gives less and less.
    public mutating func ask(_ size: Double) {
        guard size.isFinite, size > 0 else { return }
        let next = first * size / base, low = ends.lowerBound, high = ends.upperBound
        visual = next > high ? high * pow(next / high, 0.25) : next < low ? low * pow(next / low, 0.25) : next
    }
    /// The size to lay out now; nil while drawing the present tiles larger or smaller will do.
    public func next(side: (Double) -> Double) -> Double? {
        let scale = scale, visual = visual
        guard scale < Self.least || scale > Self.most else { return nil }
        var best: (size: Double, off: Double)?
        for size in TileSize.all {
            let width = max(1, side(size))
            // Growing: as large as fits into what is seen, so nothing jumps back. Shrinking: room to go on shrinking.
            if scale > 1 { guard width <= visual + 0.01, width > laidSide * 1.03 else { continue } } else { guard width < laidSide * 0.97 else { continue } }
            let off = abs(log(width / (scale > 1 ? visual : visual / 1.2)))
            if best == nil || off < best!.off - 1e-9 { best = (size, off) }
        }
        return best?.size
    }
    public mutating func laidOut(_ size: Double, side: Double) { laid = size; laidSide = max(1, side) }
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
        padding = (3 + 7 * part).rounded(); radius = (10 + 12 * part).rounded()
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
