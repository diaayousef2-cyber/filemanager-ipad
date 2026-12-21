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

// MARK: - Stage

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
    case leading, trailing, top, bottom
    /// Columns run the full height; rows sit between them.
    public var column: Bool { self == .leading || self == .trailing }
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
    public init() {}
    public subscript(side: StageDockSide) -> Double {
        get { switch side { case .leading: return leading; case .trailing: return trailing; case .top: return top; case .bottom: return bottom } }
        set {
            let value = MediaGeometry.bound(newValue, StageState.dockRange, fallback: 0.4)
            switch side { case .leading: leading = value; case .trailing: trailing = value; case .top: top = value; case .bottom: bottom = value }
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
            var window = windows.remove(at: i)
            window.mode = .shown(.docked(side))
            let peers = windows.indices.filter { windows[$0].mode.dock == side }
            let insertion = position < 0 ? (peers.first ?? windows.count) : (position < peers.count ? peers[position] : (peers.last.map { $0 + 1 } ?? windows.count))
            windows.insert(window, at: insertion)
            return true
        }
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

/// Per-scene, in-memory geometry. A changing finger preview must not evict the
/// stationary baseline used to target the finger. Neither slot owns media or readers.
public struct StageLayoutCache: Sendable {
    private struct Slot: Sendable {
        let state: StageState, bounds: StageRect, safe: StageRect, aspects: [UUID: Double], minimum: Double
        let layout: StageLayout
        func matches(_ state: StageState, _ bounds: StageRect, _ safe: StageRect, _ aspects: [UUID: Double], _ minimum: Double) -> Bool {
            self.bounds == bounds && self.safe == safe && self.minimum == minimum && self.state == state && self.aspects == aspects
        }
    }
    private var primary: Slot?, transient: Slot?
    public init() {}
    public mutating func layout(_ state: StageState, bounds: StageRect, safe: StageRect, aspects: [UUID: Double], minimum: Double, preview: Bool = false) -> StageLayout {
        if let slot = preview ? transient : primary, slot.matches(state, bounds, safe, aspects, minimum) { return slot.layout }
        let value = StageLayout.make(state, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum)
        let slot = Slot(state: state, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum, layout: value)
        if preview { transient = slot } else { primary = slot }
        return value
    }
}

/// Where every window of the stage goes for a given stage size.
public struct StageLayout: Equatable, Sendable {
    /// What the docks leave: the app and the main window live here.
    public var content: StageRect
    /// Frames of windows on screen, in points.
    public var frames: [UUID: StageRect]
    /// Back to front: main, the full-screen picture, docked, floating.
    public let order: [UUID]
    private let depths: [UUID: Int]
    /// Dock areas on screen, for their dividers.
    public var docks: [StageDockSide: StageRect]

    private init(content: StageRect, frames: [UUID: StageRect], order: [UUID], docks: [StageDockSide: StageRect]) {
        self.content = content; self.frames = frames; self.order = order; self.docks = docks
        // Even at 120 Hz, one/two-picture layouts need no extra allocation.
        // For a larger stage build the index once, not once per picture/redraw.
        depths = order.count <= 4 ? [:] : Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }
    public func depth(of id: UUID) -> Int? { depths.isEmpty ? order.firstIndex(of: id) : depths[id] }

    public static let gap = 2.0
    /// Points of a floating picture that always stay on screen, so it can be pulled back.
    public static let visible = 60.0

    /// `bounds` is the whole stage; floating pictures stay inside `safe` (the area free of system bars).
    /// `aspects` holds width ÷ height of each window's media when known; `minimum` is the smallest side.
    public static func make(_ state: StageState, bounds: StageRect, safe: StageRect? = nil, aspects: [UUID: Double] = [:], minimum: Double = 120) -> StageLayout {
        guard bounds.finite, bounds.width > 0, bounds.height > 0 else { return StageLayout(content: .zero, frames: [:], order: [], docks: [:]) }
        let area = safe.flatMap { $0.finite && $0.width > 0 && $0.height > 0 ? clip($0, to: bounds) : nil } ?? bounds
        // Docks: columns first (full height), then rows between them. The content keeps at least a fifth.
        var sides: [StageDockSide: [StageWindow]] = [:]
        for window in state.windows { if let side = window.mode.dock { sides[side, default: []].append(window) } }
        func thickness(_ side: StageDockSide) -> Double {
            guard sides[side] != nil else { return 0 }
            return (side.column ? bounds.width : bounds.height) * MediaGeometry.bound(state.docks[side], StageState.dockRange, fallback: 0.4)
        }
        var leading = thickness(.leading), trailing = thickness(.trailing)
        let columns = leading + trailing, maxColumns = bounds.width * 0.8
        if columns > maxColumns { leading *= maxColumns / columns; trailing *= maxColumns / columns }
        var top = thickness(.top), bottom = thickness(.bottom)
        let rows = top + bottom, maxRows = bounds.height * 0.8
        if rows > maxRows { top *= maxRows / rows; bottom *= maxRows / rows }
        // Every edge is computed once and shared, so docks and content meet exactly.
        let left = bounds.x + leading, right = max(left, bounds.maxX - trailing)
        let upper = bounds.y + top, lower = max(upper, bounds.maxY - bottom)
        var dockAreas: [StageDockSide: StageRect] = [:]
        if leading > 0 { dockAreas[.leading] = StageRect(x: bounds.x, y: bounds.y, width: left - bounds.x, height: bounds.height) }
        if trailing > 0 { dockAreas[.trailing] = StageRect(x: right, y: bounds.y, width: bounds.maxX - right, height: bounds.height) }
        if top > 0 { dockAreas[.top] = StageRect(x: left, y: bounds.y, width: right - left, height: upper - bounds.y) }
        if bottom > 0 { dockAreas[.bottom] = StageRect(x: left, y: lower, width: right - left, height: bounds.maxY - lower) }
        let content = StageRect(x: left, y: upper, width: right - left, height: lower - upper)

        var frames: [UUID: StageRect] = [:]
        var order: [UUID] = []
        if let main = state.main, state.expanded == nil { frames[main.id] = content; order.append(main.id) }
        if let expanded = state.expanded { frames[expanded.id] = bounds; order.append(expanded.id) }
        for side in StageDockSide.allCases {
            guard let members = sides[side], let dock = dockAreas[side] else { continue }
            for (window, cell) in zip(members, tiles(members.map { aspects[$0.id] }, in: dock)) { frames[window.id] = cell }
        }
        for window in state.windows where window.mode.dock != nil { order.append(window.id) }
        for window in state.windows where window.mode.floating {
            frames[window.id] = floating(window.frame.placed(in: area), aspect: aspects[window.id], area: area, minimum: minimum, keep: visible)
            order.append(window.id)
        }
        return StageLayout(content: content, frames: frames, order: order, docks: dockAreas)
    }

    /// Cells for media of the given shapes (width ÷ height; unknown counts as 16:9) in `area`, row
    /// by row: the grid of rows and columns (a shorter last row's cells widen to fill it) that shows
    /// the most of the media, side by side or one above the other as the area's shape suits.
    public static func tiles(_ aspects: [Double?], in area: StageRect) -> [StageRect] {
        let count = aspects.count
        guard count > 0, area.finite, area.width > 0, area.height > 0 else { return [] }
        if count == 1 { return [area] }
        // Gaps never take more than a quarter of a tiny area.
        let gap = min(Self.gap, area.width / (Double(count) * 4), area.height / (Double(count) * 4))
        let shapes = aspects.map { value -> Double in
            guard let value, value.isFinite, value > 0.05, value < 20 else { return 16.0 / 9 }
            return value
        }
        func shown(_ width: Double, _ height: Double, _ aspect: Double) -> Double {
            let visible = min(max(0, width), max(0, height) * aspect)
            return visible * visible / aspect
        }
        var best = (score: -1.0, columns: 1)
        for columns in 1...count {
            let rows = (count + columns - 1) / columns
            let height = (area.height - gap * Double(rows - 1)) / Double(rows)
            let lastStart = (rows - 1) * columns, lastCount = count - lastStart
            let fullWidth = (area.width - gap * Double(columns - 1)) / Double(columns)
            let lastWidth = lastCount == columns ? fullWidth : (area.width - gap * Double(lastCount - 1)) / Double(lastCount)
            var score = 0.0
            // All complete rows have identical cell widths. Keep the same floating
            // point accumulation order and tie policy without two divisions per cell.
            for n in 0..<lastStart { score += shown(fullWidth, height, shapes[n]) }
            for n in lastStart..<count { score += shown(lastWidth, height, shapes[n]) }
            if score > best.score + 0.5 { best = (score, columns) }
        }
        let columns = best.columns, rows = (count + columns - 1) / columns
        let height = (area.height - gap * Double(rows - 1)) / Double(rows)
        return (0..<count).map { n in
            let row = n / columns, inRow = row == rows - 1 ? count - row * columns : columns, column = n - row * columns
            let width = (area.width - gap * Double(inRow - 1)) / Double(inRow)
            return StageRect(x: area.x + Double(column) * (width + gap), y: area.y + Double(row) * (height + gap), width: max(0, width), height: max(0, height))
        }
    }

    /// Where a picture dragged to (`x`, `y`) would land. A docked picture swaps with another docked
    /// picture under the finger (or keeps its own place). Any other picture docks only at the edge
    /// zone of a side, between the docked pictures nearest the finger: over a docked picture it
    /// simply floats over it. `layout` is the stage's layout before the drag.
    public static func target(x: Double, y: Double, dragging id: UUID, state: StageState, layout: StageLayout, bounds: StageRect, edge: Double) -> StageDockTarget? {
        guard x.isFinite, y.isFinite else { return nil }
        let draggedDock = state.window(id)?.mode.dock
        if draggedDock != nil {
            for window in state.windows where window.id != id {
                guard window.mode.dock != nil, let frame = layout.frames[window.id], frame.contains(x: x, y: y) else { continue }
                return .swap(window.id)
            }
        }
        if let side = draggedDock, let own = layout.frames[id], own.contains(x: x, y: y) {
            return .dock(side, state.docked(side).firstIndex { $0.id == id } ?? 0)
        }
        guard let side = StageSnap.dockZone(x: x, y: y, bounds: bounds, edge: edge) else { return nil }
        let peers = state.docked(side).filter { $0.id != id }
        var position = peers.count
        var nearest = Double.infinity
        for (n, window) in peers.enumerated() {
            guard let frame = layout.frames[window.id] else { continue }
            let distance = hypot(frame.midX - x, frame.midY - y)
            if distance < nearest { nearest = distance; position = (x > frame.midX + frame.width / 4 || y > frame.midY + frame.height / 4) ? n + 1 : n }
        }
        return .dock(side, position)
    }

    /// The place in the dock on `side` a file dropped at (`x`, `y`) takes: before the docked picture
    /// under (or nearest) the point, or after it past its middle (down a column, along a row).
    /// Measured on `layout` from before the drag, so the room the dock makes never moves the answer.
    public static func dropPosition(x: Double, y: Double, side: StageDockSide, state: StageState, layout: StageLayout) -> Int? {
        guard x.isFinite, y.isFinite else { return nil }
        var best: (index: Int, frame: StageRect, distance: Double)?
        for (index, window) in state.docked(side).enumerated() {
            guard let frame = layout.frames[window.id] else { continue }
            let dx = max(frame.minX - x, 0, x - frame.maxX), dy = max(frame.minY - y, 0, y - frame.maxY)
            let distance = (dx * dx + dy * dy).squareRoot()
            if best.map({ distance < $0.distance }) ?? true { best = (index, frame, distance) }
        }
        guard let best else { return nil }
        let after = side.column ? y > best.frame.midY : x > best.frame.midX
        return after ? best.index + 1 : best.index
    }

    /// A floating frame in points made whole: the media's shape, at least `minimum` a side when it
    /// fits, never larger than `area`, and inside it, or with `keep` set, at least that much of it
    /// on `area`.
    public static func floating(_ frame: StageRect, aspect: Double?, area: StageRect, minimum: Double, keep: Double? = nil) -> StageRect {
        let floor = min(MediaGeometry.bound(minimum, 1...10_000, fallback: 120), area.width, area.height)
        var width = MediaGeometry.bound(frame.width, floor...area.width, fallback: area.width * StageState.defaultFrame.width)
        var height = MediaGeometry.bound(frame.height, floor...area.height, fallback: area.height * StageState.defaultFrame.height)
        if let aspect, aspect.isFinite, aspect > 0.05, aspect < 20 {
            height = width / aspect
            if height > area.height { height = area.height; width = height * aspect }
            if width > area.width { width = area.width; height = width / aspect }
            if height < floor && width < area.width { height = min(floor, area.height); width = min(area.width, height * aspect) }
            if width < floor && height < area.height { width = min(floor, area.width); height = min(area.height, width / aspect) }
        }
        if let keep {
            let sized = StageRect(x: frame.x.isFinite ? frame.x : area.maxX - width, y: frame.y.isFinite ? frame.y : area.maxY - height, width: width, height: height)
            return StageSnap.keepVisible(sized, area, keep: keep)
        }
        // Rounding can put maxX − width a hair below x: the range must never invert.
        let x = MediaGeometry.bound(frame.x, area.x...max(area.x, area.maxX - width), fallback: max(area.x, area.maxX - width))
        let y = MediaGeometry.bound(frame.y, area.y...max(area.y, area.maxY - height), fallback: max(area.y, area.maxY - height))
        return StageRect(x: x, y: y, width: width, height: height)
    }

    static func clip(_ rect: StageRect, to bounds: StageRect) -> StageRect? {
        let x = max(rect.minX, bounds.minX), y = max(rect.minY, bounds.minY)
        let maxX = min(rect.maxX, bounds.maxX), maxY = min(rect.maxY, bounds.maxY)
        guard maxX > x, maxY > y else { return nil }
        return StageRect(x: x, y: y, width: maxX - x, height: maxY - y)
    }
}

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

/// A thrown picture's flight. It leaves at the finger's speed and slows quickly; past an edge of
/// `bounds` a spring takes over, so it runs on beyond the edge a little and comes back to rest
/// against it, whole. Each axis moves on its own: a diagonal throw stays diagonal until an edge
/// turns it. Pure, and stepped by its caller (once a display frame).
public struct StageGlide: Equatable, Sendable {
    /// Seconds over which friction takes the speed down by e: on open ground a throw travels its
    /// speed times this (a quick flick of 2000 points a second about 260 points).
    public static let friction = 0.13
    /// The edges' spring (per second², per second), critically damped: a picture comes back in
    /// one smooth move and settles against the edge without bouncing.
    public static let stiffness = 160.0, damping = 2 * 160.0.squareRoot()
    /// Under this speed (points a second), at its place, it is at rest.
    public static let rest = 8.0
    /// At most this far past an edge (and never more than half the picture).
    public static let overshoot = 150.0
    /// A flight never lasts longer than this (seconds); it then lands where it rests.
    public static let longest = 3.0

    public private(set) var frame: StageRect
    public private(set) var vx: Double
    public private(set) var vy: Double
    public let bounds: StageRect
    /// Set, the picture may rest hanging off an edge with this much of it (points) still on
    /// `bounds` (a gentle release keeps it tucked away); nil, it rests whole inside (a throw).
    public let keep: Double?
    public private(set) var elapsed = 0.0
    public private(set) var settled = false

    public init(frame: StageRect, velocityX: Double, velocityY: Double, bounds: StageRect, keep: Double? = nil) {
        self.frame = frame.finite ? frame : .zero
        self.bounds = bounds.finite ? bounds : .zero
        self.keep = keep.map { MediaGeometry.bound($0, 0...10_000, fallback: 0) }
        vx = MediaGeometry.bound(velocityX, -8000...8000, fallback: 0)
        vy = MediaGeometry.bound(velocityY, -8000...8000, fallback: 0)
        if !frame.finite || !bounds.finite { settled = true }
    }

    /// The range of the frame's origin that keeps it whole inside `bounds` on one axis (centered
    /// when it is larger), or with `keep`, at least that much of it on them.
    static func range(_ size: Double, _ low: Double, _ length: Double, keep: Double? = nil) -> ClosedRange<Double> {
        if let keep {
            let shown = min(keep, size, length)
            return (low - size + shown)...(low + length - shown)
        }
        let high = low + length - size
        return high >= low ? low...high : (low + (length - size) / 2)...(low + (length - size) / 2)
    }

    /// Where the frame rests: the nearest place inside its range.
    public var resting: StageRect {
        let x = Self.range(frame.width, bounds.x, bounds.width, keep: keep), y = Self.range(frame.height, bounds.y, bounds.height, keep: keep)
        return StageRect(x: min(max(frame.x, x.lowerBound), x.upperBound), y: min(max(frame.y, y.lowerBound), y.upperBound), width: frame.width, height: frame.height)
    }

    /// Moves the flight on by `dt` seconds; returns whether it has come to rest.
    @discardableResult
    public mutating func step(_ dt: Double) -> Bool {
        guard !settled else { return true }
        let dt = MediaGeometry.bound(dt, 0...0.1, fallback: 0)
        elapsed += dt
        let xs = Self.range(frame.width, bounds.x, bounds.width, keep: keep), ys = Self.range(frame.height, bounds.y, bounds.height, keep: keep)
        let limitX = min(Self.overshoot, frame.width / 2), limitY = min(Self.overshoot, frame.height / 2)
        var left = dt
        while left > 1e-9 {
            let h = min(left, 1.0 / 240)
            left -= h
            Self.advance(&frame.x, &vx, xs, limit: limitX, h)
            Self.advance(&frame.y, &vy, ys, limit: limitY, h)
        }
        let inX = xs.contains(frame.x) || abs(frame.x - min(max(frame.x, xs.lowerBound), xs.upperBound)) < 0.5
        let inY = ys.contains(frame.y) || abs(frame.y - min(max(frame.y, ys.lowerBound), ys.upperBound)) < 0.5
        if (inX && inY && abs(vx) < Self.rest && abs(vy) < Self.rest) || elapsed >= Self.longest {
            frame = resting; vx = 0; vy = 0; settled = true
        }
        return settled
    }

    /// The largest speed at an edge that carries a picture at most `limit` past it (the spring's
    /// greatest stretch for a speed v is v times this factor).
    static let reach: Double = {
        let omega = stiffness.squareRoot(), zeta = damping / (2 * omega)
        guard zeta < 1 else { return 1 / (omega * exp(1.0)) }
        let root = (1 - zeta * zeta).squareRoot()
        return exp(-zeta / root * atan(root / zeta)) / omega
    }()

    private static func advance(_ p: inout Double, _ v: inout Double, _ range: ClosedRange<Double>, limit: Double, _ h: Double) {
        if range.contains(p) {
            v *= exp(-h / friction)
            p += v * h
            // Leaving over an edge: no faster than what carries it `limit` past it.
            if !range.contains(p) {
                let cap = max(0, limit) / reach
                v = min(max(v, -cap), cap)
            }
        } else {
            let edge = p < range.lowerBound ? range.lowerBound : range.upperBound
            v += (-stiffness * (p - edge) - damping * v) * h
            p += v * h
            // Back over the edge: it rests against it (a step may carry it a hair too far).
            if range.contains(p) { p = edge; v = 0 }
        }
    }
}

/// How a video track's edit list maps its file: one piece played as recorded is a plain recording;
/// a recording trimmed in Photos (a window of the file), slowed in places (slow motion) or cut in
/// pieces is an edited one. A short offset at the start is only the encoder's own delay.
public struct TrackSegmentTimes: Equatable, Sendable {
    public var sourceStart: Double, sourceDuration: Double, targetStart: Double, targetDuration: Double
    public var empty: Bool
    public init(sourceStart: Double, sourceDuration: Double, targetStart: Double, targetDuration: Double, empty: Bool) {
        self.sourceStart = sourceStart; self.sourceDuration = sourceDuration; self.targetStart = targetStart; self.targetDuration = targetDuration; self.empty = empty
    }
}

public enum EditedRecording {
    public static let encoderDelay = 0.25
    /// Whether these segments play the file as it was recorded.
    public static func plain(_ segments: [TrackSegmentTimes]) -> Bool {
        guard segments.count == 1, let only = segments.first, !only.empty else { return segments.isEmpty }
        let values = [only.sourceStart, only.sourceDuration, only.targetStart, only.targetDuration]
        guard values.allSatisfy(\.isFinite) else { return false }
        return only.targetStart == 0 && only.sourceStart <= encoderDelay && abs(only.sourceDuration - only.targetDuration) < 0.001
    }
}
