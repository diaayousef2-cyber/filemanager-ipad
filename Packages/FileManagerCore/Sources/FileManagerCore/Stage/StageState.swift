import Foundation

/// A rectangle in points, or in fractions of the stage when stored.
public struct StageRect: Codable, Equatable, Sendable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
    public static let zero = StageRect(x: 0, y: 0, width: 0, height: 0)
    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var finite: Bool { x.isFinite && y.isFinite && width.isFinite && height.isFinite && width >= 0 && height >= 0 }
    public func contains(x px: Double, y py: Double) -> Bool { px >= minX && px <= maxX && py >= minY && py <= maxY }
    /// Preserve the distinction between fully visible stored pictures and ones
    /// the owner deliberately left hanging off an edge. Allow rounding at 1.
    var insideUnitBounds: Bool {
        finite && minX >= -1e-9 && minY >= -1e-9 && maxX <= 1 + 1e-9 && maxY <= 1 + 1e-9
    }
    /// This rectangle (points) as fractions of `bounds`.
    public func normalized(in bounds: StageRect) -> StageRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return StageRect(x: (x - bounds.x) / bounds.width, y: (y - bounds.y) / bounds.height, width: width / bounds.width, height: height / bounds.height)
    }
    /// Fractions back to points in `bounds`.
    public func placed(in bounds: StageRect) -> StageRect {
        StageRect(x: bounds.x + x * bounds.width, y: bounds.y + y * bounds.height, width: width * bounds.width, height: height * bounds.height)
    }
}

public enum StageDockSide: String, Codable, CaseIterable, Sendable {
    /// `middle` lies between the two screens of the app. While only one of them is there it is a column at the trailing side.
    case leading, trailing, top, bottom, middle
    /// Columns run the full height; rows sit between them.
    public var column: Bool { self != .top && self != .bottom }
}

/// Where a picture lives while it is on screen.
public enum StagePlacement: Codable, Hashable, Sendable {
    case floating
    case docked(StageDockSide)
}

public enum StageMode: Codable, Hashable, Sendable {
    /// Opened normally: full screen under the pictures, inside what docks leave.
    case main
    /// A picture on screen.
    case shown(StagePlacement)
    /// On the shelf, remembering where it goes back to.
    case minimized(StagePlacement)
    /// A picture opened full screen over everything; it goes back to its place.
    case expanded(StagePlacement)

    public var placement: StagePlacement? {
        switch self {
        case .main: return nil
        case let .shown(place), let .minimized(place), let .expanded(place): return place
        }
    }
    public var minimized: Bool { if case .minimized = self { return true }; return false }
    public var expanded: Bool { if case .expanded = self { return true }; return false }
    public var dock: StageDockSide? { if case let .shown(.docked(side)) = self { return side }; return nil }
    public var floating: Bool { self == .shown(.floating) }
}

public struct StageWindow: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var mode: StageMode
    /// The floating frame as fractions of the stage, kept while docked, minimized or full screen.
    public var frame: StageRect
    public var opacity = 1.0
    /// Touches go to what is behind the picture (its grab handle still takes them).
    public var passThrough = false
    /// Minimized only because another picture went full screen: it comes back when that one leaves.
    public var parked = false
    public init(id: UUID, mode: StageMode, frame: StageRect) { self.id = id; self.mode = mode; self.frame = frame }
}

/// How wide each dock is, as a fraction of the stage's width (columns) or height (rows).
public struct StageDockSizes: Codable, Equatable, Sendable {
    public var leading = 0.4, trailing = 0.4, top = 0.4, bottom = 0.4
    /// Optional, so that what was stored before still reads.
    private var between: Double?
    public var middle: Double { between ?? 0.4 }
    public init() {}
    public subscript(side: StageDockSide) -> Double {
        get { switch side { case .leading: return leading; case .trailing: return trailing; case .top: return top; case .bottom: return bottom; case .middle: return middle } }
        set {
            let value = MediaGeometry.bound(newValue, StageState.dockRange, fallback: 0.4)
            switch side { case .leading: leading = value; case .trailing: trailing = value; case .top: top = value; case .bottom: bottom = value; case .middle: between = value == 0.4 ? nil : value }
        }
    }
}

/// Where a dragged picture lands among the docked ones: at a place of a dock (pictures after it
/// move along), or in the place of another docked picture, which takes the dragged one's place.
public enum StageDockTarget: Equatable, Sendable {
    case dock(StageDockSide, Int)
    case swap(UUID)
}

/// Every media window of the app and what each one is doing. Pure, so every move is checked on
/// the host: at most one main window and one full-screen picture; any number of pictures, docked
/// or not.
public struct StageState: Codable, Equatable, Sendable {
    /// The part of a floating picture (fraction of the stage) that always stays on it.
    public static let visibleFraction = 0.05
    public static let opacityRange = 0.15...1.0
    public static let dockRange = 0.2...0.75
    /// Back to front. Floating pictures draw in this order; docked ones keep it along their side.
    public private(set) var windows: [StageWindow] = []
    public private(set) var docks = StageDockSizes()
    /// Docks whose two pictures stand beside each other whatever their shape: one of them took the place of a screen there.
    /// Optional, so that what was stored before still reads.
    private var rows: Set<StageDockSide>?
    public func abreast(_ side: StageDockSide) -> Bool { rows?.contains(side) == true }
    public init() {}

    public var main: StageWindow? { windows.first { $0.mode == .main } }
    public var expanded: StageWindow? { windows.first { $0.mode.expanded } }
    public var minimized: [StageWindow] { windows.filter { $0.mode.minimized } }
    public func window(_ id: UUID) -> StageWindow? { windows.first { $0.id == id } }
    /// Something covers the app: the main window, or a picture opened full screen.
    public var covering: Bool { windows.contains { $0.mode == .main || $0.mode.expanded } }
    public func docked(_ side: StageDockSide) -> [StageWindow] { windows.filter { $0.mode.dock == side } }

    private func index(_ id: UUID) -> Int? { windows.firstIndex { $0.id == id } }

    /// Opens `id` normally. Returns the main window it replaced, which the caller closes.
    @discardableResult
    public mutating func openMain(_ id: UUID) -> UUID? {
        guard index(id) == nil else { return nil }
        if expanded != nil { collapse() }
        let replaced = main?.id
        if let replaced { windows.removeAll { $0.id == replaced } }
        windows.insert(StageWindow(id: id, mode: .main, frame: Self.defaultFrame), at: 0)
        return replaced
    }

    /// Opens `id` straight into a floating picture.
    @discardableResult
    public mutating func openPicture(_ id: UUID, frame: StageRect? = nil) -> Bool {
        guard index(id) == nil else { return false }
        windows.append(StageWindow(id: id, mode: .shown(.floating), frame: Self.sanitized(frame ?? cascade())))
        return true
    }

    /// The main window becomes a floating picture.
    @discardableResult
    public mutating func toPicture(_ id: UUID, frame: StageRect? = nil) -> Bool {
        guard let i = index(id), windows[i].mode == .main else { return false }
        var window = windows.remove(at: i)
        window.mode = .shown(.floating); window.frame = Self.sanitized(frame ?? cascade())
        windows.append(window)
        return true
    }

    /// A picture covers everything; the other pictures go to the shelf until it leaves.
    @discardableResult
    public mutating func expand(_ id: UUID) -> Bool {
        guard let i = index(id), case let .shown(place) = windows[i].mode else { return false }
        if expanded != nil { collapse() }
        guard let j = index(id) else { return false }
        for k in windows.indices where k != j {
            if case let .shown(other) = windows[k].mode { windows[k].mode = .minimized(other); windows[k].parked = true }
        }
        windows[j].mode = .expanded(place); windows[j].parked = false
        return true
    }

    /// The full-screen picture goes back to its place and the pictures it put away come back.
    @discardableResult
    public mutating func collapse() -> Bool {
        guard let i = windows.firstIndex(where: { $0.mode.expanded }), let place = windows[i].mode.placement else { return false }
        windows[i].mode = .shown(place)
        unpark()
        return true
    }

    @discardableResult
    public mutating func minimize(_ id: UUID) -> Bool {
        guard let i = index(id) else { return false }
        switch windows[i].mode {
        case let .shown(place): windows[i].mode = .minimized(place); windows[i].parked = false; return true
        case let .expanded(place): windows[i].mode = .minimized(place); windows[i].parked = false; unpark(); return true
        case .main, .minimized: return false
        }
    }

    /// Back from the shelf, in front of the others (also over a full-screen picture).
    @discardableResult
    public mutating func restore(_ id: UUID) -> Bool {
        guard let i = index(id), case let .minimized(place) = windows[i].mode else { return false }
        var window = windows.remove(at: i)
        window.mode = .shown(place); window.parked = false
        windows.append(window)
        return true
    }

    @discardableResult
    public mutating func close(_ id: UUID) -> Bool {
        guard let i = index(id) else { return false }
        let wasExpanded = windows[i].mode.expanded
        windows.remove(at: i)
        if wasExpanded { unpark() }
        return true
    }

    /// A shown picture joins the end of a dock.
    @discardableResult
    public mutating func dock(_ id: UUID, side: StageDockSide) -> Bool {
        guard window(id)?.mode.dock != side else { return false }
        return place(id, at: .dock(side, Int.max))
    }

    /// A shown picture goes to `target`: a place of a dock (also moving within its own), or the
    /// place of another docked picture. Swapping two docked pictures exchanges their places; a
    /// floating picture dropped on a docked one takes its place and pushes it along.
    @discardableResult
    public mutating func place(_ id: UUID, at target: StageDockTarget) -> Bool {
        guard let i = index(id), case .shown = windows[i].mode else { return false }
        switch target {
        case let .swap(other):
            guard other != id, let j = index(other), let side = windows[j].mode.dock else { return false }
            if windows[i].mode.dock != nil {
                let mode = windows[i].mode
                windows[i].mode = windows[j].mode; windows[j].mode = mode
                windows.swapAt(i, j)
                return true
            }
            let position = docked(side).firstIndex { $0.id == other } ?? 0
            return place(id, at: .dock(side, position))
        case let .dock(side, position):
            // Sent there, not moved within it: the two stand as their shapes suit.
            if windows[i].mode.dock != side { rows?.remove(side) }
            var window = windows.remove(at: i)
            window.mode = .shown(.docked(side))
            let peers = windows.indices.filter { windows[$0].mode.dock == side }
            let insertion = position < 0 ? (peers.first ?? windows.count) : (position < peers.count ? peers[position] : (peers.last.map { $0 + 1 } ?? windows.count))
            windows.insert(window, at: insertion)
            return true
        }
    }

    /// A shown picture takes the place of a docked one, which goes to the shelf. From there it comes back afloat: its place is taken.
    @discardableResult
    public mutating func replace(_ old: UUID, with new: UUID) -> Bool {
        guard old != new, window(old)?.mode.dock != nil, let i = index(new), case .shown = windows[i].mode else { return false }
        let side = window(old)?.mode.dock, wasAbreast = side.map(abreast) ?? false
        guard place(new, at: .swap(old)), let j = index(old) else { return false }
        // Two docked ones changed places: the old one leaves from where the new one was.
        windows[j].mode = .minimized(.floating); windows[j].parked = false
        if wasAbreast, let side { rows = (rows ?? []).union([side]) }
        return true
    }

    /// A shown picture takes the place of a screen of the app that stood at `side`: a dock of its own as wide as `size`, or beside
    /// the pictures docked there, on their inner side.
    @discardableResult
    public mutating func takeRoom(_ id: UUID, side: StageDockSide, size: Double) -> Bool {
        let between = docked(.middle).contains { $0.id != id }
        if between { leaveMiddle(for: side) }
        let joins = docked(side).contains { $0.id != id }, inner = side == .leading || side == .top
        // What lay between the screens stays on the inner side of it.
        guard place(id, at: .dock(side, inner != between ? Int.max : 0)) else { return false }
        if joins { rows = (rows ?? []).union([side]) }
        docks[side] = size
        return true
    }

    /// One of the two screens has gone: what lay between them keeps its size, at the side of the one that left.
    @discardableResult
    public mutating func leaveMiddle(for side: StageDockSide) -> Bool {
        let ids = docked(.middle).map(\.id)
        guard !ids.isEmpty, side != .middle else { return false }
        let joins = !docked(side).isEmpty, size = docks.middle
        for id in side == .leading ? ids : ids.reversed() { place(id, at: .dock(side, side == .leading ? Int.max : 0)) }
        docks[side] = joins ? docks[side] + size : size
        if docked(side).count == 2 { rows = (rows ?? []).union([side]) }
        return true
    }

    /// A docked picture goes to the shelf, from where it comes back afloat. Of two standing beside each other it takes its part of
    /// the dock with it.
    @discardableResult
    public mutating func leaveRoom(_ id: UUID) -> Bool {
        guard let i = index(id), let side = windows[i].mode.dock else { return false }
        if abreast(side), docked(side).count == 2 { docks[side] = docks[side] / 2; rows?.remove(side) }
        windows[i].mode = .minimized(.floating); windows[i].parked = false
        return true
    }

    /// Takes windows off the stage (another library is opening) and returns them, to come back
    /// with `adopt`. A full-screen picture taken away brings back the pictures it put away.
    public mutating func take(_ ids: Set<UUID>) -> [StageWindow] {
        let taken = windows.filter { ids.contains($0.id) }
        guard !taken.isEmpty else { return [] }
        windows.removeAll { ids.contains($0.id) }
        if taken.contains(where: \.mode.expanded) { unpark() }
        return taken
    }

    /// Brings back windows taken away or sealed with a library, beside the ones open now: a main
    /// window floats when another main is open, a second full-screen picture goes back to its
    /// place. Returns the windows that came back.
    @discardableResult
    public mutating func adopt(_ saved: [StageWindow]) -> Set<UUID> {
        var adopted = Set<UUID>()
        for var window in saved where index(window.id) == nil {
            if window.mode == .main, main != nil { window.mode = .shown(.floating) }
            if window.mode.expanded, expanded != nil, let place = window.mode.placement { window.mode = .shown(place) }
            if window.mode == .main { windows.insert(window, at: 0) } else { windows.append(window) }
            adopted.insert(window.id)
        }
        self = sanitized(keeping: Set(windows.map(\.id)))
        return adopted.filter { index($0) != nil }
    }

    /// A shown picture floats at `frame` (fractions), leaving its dock if it had one.
    @discardableResult
    public mutating func float(_ id: UUID, frame: StageRect) -> Bool {
        guard let i = index(id), case .shown = windows[i].mode else { return false }
        windows[i].mode = .shown(.floating); windows[i].frame = Self.sanitized(frame)
        return true
    }

    /// A floating picture comes in front of the others. Docked ones keep their places.
    public mutating func bringToFront(_ id: UUID) {
        guard let i = index(id), i != windows.count - 1, windows[i].mode != .main, windows[i].mode.dock == nil else { return }
        windows.append(windows.remove(at: i))
    }

    public mutating func setOpacity(_ id: UUID, _ value: Double) {
        guard let i = index(id) else { return }
        windows[i].opacity = MediaGeometry.bound(value, Self.opacityRange, fallback: 1)
    }

    public mutating func setPassThrough(_ id: UUID, _ value: Bool) {
        guard let i = index(id) else { return }
        windows[i].passThrough = value && windows[i].mode != .main
    }

    public mutating func setDock(_ side: StageDockSide, size: Double) { docks[side] = size }

    /// Every picture on screen goes to the shelf.
    @discardableResult
    public mutating func minimizeAll() -> Bool {
        var changed = false
        for k in windows.indices { if case let .shown(place) = windows[k].mode { windows[k].mode = .minimized(place); windows[k].parked = false; changed = true } }
        return changed
    }

    /// Floating pictures tiled in a grid over the stage, in their order: columns and rows suit the
    /// count and the stage's shape (`size` in points), and each picture is as large as its cell
    /// allows for its media's shape (`aspects`: width ÷ height). Cells never go below a tenth of the
    /// stage, so very many pictures overlap a little rather than shrink to nothing.
    @discardableResult
    public mutating func arrange(size: StageRect, aspects: [UUID: Double]) -> Bool {
        let members = windows.indices.filter { windows[$0].mode.floating }
        guard !members.isEmpty, size.finite, size.width > 0, size.height > 0 else { return false }
        let count = Double(members.count)
        // Columns for 16:9 pictures on this stage: a wide stage takes more of them.
        let ratio = size.width / size.height / (16.0 / 9)
        let columns = Int(min(count, max(1, (count * ratio).squareRoot().rounded(.up))))
        let rows = Int((count / Double(columns)).rounded(.up))
        let cellWidth = 1 / Double(columns), cellHeight = 1 / Double(rows), margin = 0.006
        for (n, k) in members.enumerated() {
            var width = cellWidth - 2 * margin, height = cellHeight - 2 * margin
            if let aspect = aspects[windows[k].id], aspect.isFinite, aspect > 0.05, aspect < 20 {
                let points = min(width * size.width, height * size.height * aspect)
                width = points / size.width; height = points / aspect / size.height
            }
            let x = Double(n % columns) * cellWidth + (cellWidth - width) / 2
            let y = Double(n / columns) * cellHeight + (cellHeight - height) / 2
            windows[k].frame = Self.sanitized(StageRect(x: x, y: y, width: width, height: height))
        }
        return true
    }

    /// Every picture of a dock goes to the shelf (its divider pushed to the edge).
    @discardableResult
    public mutating func minimizeDock(_ side: StageDockSide) -> Bool {
        var changed = false
        for k in windows.indices where windows[k].mode.dock == side { windows[k].mode = .minimized(.docked(side)); windows[k].parked = false; changed = true }
        return changed
    }

    private mutating func unpark() {
        for k in windows.indices where windows[k].parked {
            if case let .minimized(place) = windows[k].mode { windows[k].mode = .shown(place) }
            windows[k].parked = false
        }
    }

    /// Bottom-trailing, about a third of the stage.
    public static let defaultFrame = StageRect(x: 0.62, y: 0.6, width: 0.34, height: 0.34)

    /// A new picture's frame: the first free corner (bottom-trailing, top-trailing, bottom-leading,
    /// top-leading), else stepped up and left from the default corner past pictures already there.
    private func cascade() -> StageRect {
        let size = Self.defaultFrame.width
        let corners = [Self.defaultFrame, StageRect(x: 0.62, y: 0.04, width: size, height: size),
                       StageRect(x: 0.04, y: 0.6, width: size, height: size), StageRect(x: 0.04, y: 0.04, width: size, height: size)]
        func taken(_ frame: StageRect) -> Bool { windows.contains { $0.mode.placement == .floating && abs($0.frame.x - frame.x) < 0.1 && abs($0.frame.y - frame.y) < 0.1 } }
        if let free = corners.first(where: { !taken($0) }) { return free }
        var frame = Self.defaultFrame
        for _ in 0..<windows.count {
            guard windows.contains(where: { $0.mode.placement == .floating && abs($0.frame.x - frame.x) < 0.02 && abs($0.frame.y - frame.y) < 0.02 }) else { break }
            frame.x -= 0.03; frame.y -= 0.04
        }
        return frame
    }

    /// A stored frame made usable: finite, at least a tenth of the stage, and on it at least by
    /// `visibleFraction` (pictures may hang off any edge).
    public static func sanitized(_ frame: StageRect) -> StageRect {
        let width = MediaGeometry.bound(frame.width, 0.1...1, fallback: defaultFrame.width)
        let height = MediaGeometry.bound(frame.height, 0.1...1, fallback: defaultFrame.height)
        // Raising an unusually small contained frame to the minimum stored size
        // should not turn it into an intentionally parked/off-edge frame.
        if frame.insideUnitBounds {
            return StageRect(x: MediaGeometry.bound(frame.x, 0...max(0, 1 - width), fallback: 1 - width),
                             y: MediaGeometry.bound(frame.y, 0...max(0, 1 - height), fallback: 1 - height),
                             width: width, height: height)
        }
        let keep = visibleFraction
        return StageRect(x: MediaGeometry.bound(frame.x, (keep - width)...(1 - keep), fallback: 1 - width),
                         y: MediaGeometry.bound(frame.y, (keep - height)...(1 - keep), fallback: 1 - height), width: width, height: height)
    }

    /// A decoded state made consistent: known windows only, one main, one full-screen picture,
    /// parked marks only behind a full-screen picture.
    public func sanitized(keeping ids: Set<UUID>) -> StageState {
        var result = StageState()
        var seen = Set<UUID>()
        for side in StageDockSide.allCases { result.docks[side] = docks[side] }
        result.rows = rows
        for var window in windows where ids.contains(window.id) && seen.insert(window.id).inserted {
            window.frame = Self.sanitized(window.frame)
            window.opacity = MediaGeometry.bound(window.opacity, Self.opacityRange, fallback: 1)
            if window.mode == .main {
                guard result.main == nil else { continue }
                window.passThrough = false; window.parked = false
                result.windows.insert(window, at: 0); continue
            }
            if window.mode.expanded, result.expanded != nil, let place = window.mode.placement { window.mode = .minimized(place) }
            result.windows.append(window)
        }
        let full = result.expanded != nil
        for k in result.windows.indices where result.windows[k].parked && !(full && result.windows[k].mode.minimized) { result.windows[k].parked = false }
        return result
    }
}
