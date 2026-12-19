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

/// Every media window of the app and what each one is doing. Pure, so every move is checked on
/// the host: at most one main window, one full-screen picture and `pictureLimit` pictures.
public struct StageState: Codable, Equatable, Sendable {
    public static let pictureLimit = 6
    public static let opacityRange = 0.15...1.0
    public static let dockRange = 0.2...0.75
    /// Back to front. Floating pictures draw in this order; docked ones keep it along their side.
    public private(set) var windows: [StageWindow] = []
    public private(set) var docks = StageDockSizes()
    public init() {}

    public var main: StageWindow? { windows.first { $0.mode == .main } }
    public var expanded: StageWindow? { windows.first { $0.mode.expanded } }
    public var pictureCount: Int { windows.filter { $0.mode != .main }.count }
    public var canAddPicture: Bool { pictureCount < Self.pictureLimit }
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
        guard index(id) == nil, canAddPicture else { return false }
        windows.append(StageWindow(id: id, mode: .shown(.floating), frame: Self.sanitized(frame ?? cascade())))
        return true
    }

    /// The main window becomes a floating picture.
    @discardableResult
    public mutating func toPicture(_ id: UUID, frame: StageRect? = nil) -> Bool {
        guard let i = index(id), windows[i].mode == .main, canAddPicture else { return false }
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

    /// A shown picture joins a dock (at its end).
    @discardableResult
    public mutating func dock(_ id: UUID, side: StageDockSide) -> Bool {
        guard let i = index(id), case .shown = windows[i].mode else { return false }
        var window = windows.remove(at: i)
        window.mode = .shown(.docked(side))
        windows.append(window)
        return true
    }

    /// A shown picture floats at `frame` (fractions), leaving its dock if it had one.
    @discardableResult
    public mutating func float(_ id: UUID, frame: StageRect) -> Bool {
        guard let i = index(id), case .shown = windows[i].mode else { return false }
        windows[i].mode = .shown(.floating); windows[i].frame = Self.sanitized(frame)
        return true
    }

    public mutating func bringToFront(_ id: UUID) {
        guard let i = index(id), i != windows.count - 1, windows[i].mode != .main else { return }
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

    /// Moves a docked picture to `position` among the pictures of its dock.
    public mutating func reorder(_ id: UUID, to position: Int) {
        guard let i = index(id), let side = windows[i].mode.dock else { return }
        let peers = windows.indices.filter { windows[$0].mode.dock == side }
        guard peers.count > 1, let current = peers.firstIndex(of: i) else { return }
        let target = min(peers.count - 1, max(0, position))
        guard target != current else { return }
        let window = windows.remove(at: i)
        let remaining = windows.indices.filter { windows[$0].mode.dock == side }
        let insertion = target >= remaining.count ? (remaining.last.map { $0 + 1 } ?? windows.count) : remaining[target]
        windows.insert(window, at: insertion)
    }

    /// Brings back saved windows (a library reopened) beside the ones open now: a saved main
    /// window floats when another main is open, and windows past the limit are left out.
    /// Returns the windows that came back.
    @discardableResult
    public mutating func adopt(_ saved: [StageWindow]) -> Set<UUID> {
        var adopted = Set<UUID>()
        for var window in saved where index(window.id) == nil {
            if window.mode == .main, main != nil { window.mode = .shown(.floating) }
            if window.mode != .main && !canAddPicture { continue }
            if window.mode.expanded, expanded != nil, let place = window.mode.placement { window.mode = .shown(place) }
            if window.mode == .main { windows.insert(window, at: 0) } else { windows.append(window) }
            adopted.insert(window.id)
        }
        self = sanitized(keeping: Set(windows.map(\.id)))
        return adopted.filter { index($0) != nil }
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
        for _ in 0..<Self.pictureLimit {
            guard windows.contains(where: { $0.mode.placement == .floating && abs($0.frame.x - frame.x) < 0.02 && abs($0.frame.y - frame.y) < 0.02 }) else { break }
            frame.x -= 0.03; frame.y -= 0.04
        }
        return frame
    }

    /// A stored frame made usable: finite, inside the stage, at least a tenth of it.
    public static func sanitized(_ frame: StageRect) -> StageRect {
        let width = MediaGeometry.bound(frame.width, 0.1...1, fallback: defaultFrame.width)
        let height = MediaGeometry.bound(frame.height, 0.1...1, fallback: defaultFrame.height)
        return StageRect(x: MediaGeometry.bound(frame.x, 0...(1 - width), fallback: 1 - width), y: MediaGeometry.bound(frame.y, 0...(1 - height), fallback: 1 - height), width: width, height: height)
    }

    /// A decoded state made consistent: known windows only, one main, one full-screen picture,
    /// at most `pictureLimit` pictures, parked marks only behind a full-screen picture.
    public func sanitized(keeping ids: Set<UUID>) -> StageState {
        var result = StageState()
        var seen = Set<UUID>()
        result.docks = docks
        for side in StageDockSide.allCases { result.docks[side] = docks[side] }
        for var window in windows where ids.contains(window.id) && seen.insert(window.id).inserted {
            window.frame = Self.sanitized(window.frame)
            window.opacity = MediaGeometry.bound(window.opacity, Self.opacityRange, fallback: 1)
            if window.mode == .main {
                guard result.main == nil else { continue }
                window.passThrough = false; window.parked = false
                result.windows.insert(window, at: 0); continue
            }
            guard result.canAddPicture else { continue }
            if window.mode.expanded, result.expanded != nil, let place = window.mode.placement { window.mode = .minimized(place) }
            result.windows.append(window)
        }
        let full = result.expanded != nil
        for k in result.windows.indices where result.windows[k].parked && !(full && result.windows[k].mode.minimized) { result.windows[k].parked = false }
        return result
    }
}

/// Where every window of the stage goes for a given stage size.
public struct StageLayout: Equatable, Sendable {
    /// What the docks leave: the app and the main window live here.
    public var content: StageRect
    /// Frames of windows on screen, in points.
    public var frames: [UUID: StageRect]
    /// Back to front: main, the full-screen picture, docked, floating.
    public var order: [UUID]
    /// Dock areas on screen, for their dividers.
    public var docks: [StageDockSide: StageRect]

    public static let gap = 2.0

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
            let count = Double(members.count)
            let length = side.column ? dock.height : dock.width
            let share = max(0, (length - gap * (count - 1)) / count)
            for (offset, window) in members.enumerated() {
                let start = Double(offset) * (share + gap)
                frames[window.id] = side.column ? StageRect(x: dock.x, y: dock.y + start, width: dock.width, height: share)
                                                : StageRect(x: dock.x + start, y: dock.y, width: share, height: dock.height)
            }
        }
        for window in state.windows where window.mode.dock != nil { order.append(window.id) }
        for window in state.windows where window.mode.floating {
            frames[window.id] = floating(window.frame.placed(in: area), aspect: aspects[window.id], area: area, minimum: minimum)
            order.append(window.id)
        }
        return StageLayout(content: content, frames: frames, order: order, docks: dockAreas)
    }

    /// A floating frame in points made whole: the media's shape, at least `minimum` a side when it
    /// fits, never larger than `area`, and inside it.
    public static func floating(_ frame: StageRect, aspect: Double?, area: StageRect, minimum: Double) -> StageRect {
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

/// How pictures follow a finger: edges stick to the stage and to each other, throws travel on and
/// settle, a finger at an edge docks, and corners resize around the opposite corner.
public enum StageSnap {
    public struct Guide: Equatable, Sendable {
        /// A vertical line at x = `position`, or a horizontal one at y.
        public var vertical: Bool
        public var position: Double
        public init(vertical: Bool, position: Double) { self.vertical = vertical; self.position = position }
    }
    public enum Corner: CaseIterable, Sendable { case topLeading, topTrailing, bottomLeading, bottomTrailing }

    /// Moves `frame` so its nearest edge meets an edge of `bounds` or of another picture within
    /// `threshold`, on each axis on its own; the result stays inside `bounds`.
    public static func snap(_ frame: StageRect, bounds: StageRect, others: [StageRect], threshold: Double) -> (frame: StageRect, guides: [Guide]) {
        guard frame.finite, bounds.finite, bounds.width > 0, bounds.height > 0 else { return (frame.finite ? frame : .zero, []) }
        let limit = MediaGeometry.bound(threshold, 0...200, fallback: 0)
        var result = frame, guides: [Guide] = []
        let neighbours = others.filter(\.finite)
        func best(_ lead: Double, _ trail: Double, _ center: Double, _ targets: [Double], _ middle: Double) -> (Double, Double)? {
            var choice: (Double, Double)?
            func consider(_ edge: Double, _ target: Double) {
                let delta = target - edge
                if abs(delta) <= limit, choice.map({ abs(delta) < abs($0.0) }) ?? true { choice = (delta, target) }
            }
            for target in targets { consider(lead, target); consider(trail, target) }
            consider(center, middle)
            return choice
        }
        let xTargets = [bounds.minX, bounds.maxX] + neighbours.flatMap { [$0.minX, $0.maxX] }
        if let (delta, line) = best(frame.minX, frame.maxX, frame.midX, xTargets, bounds.midX) { result.x += delta; guides.append(Guide(vertical: true, position: line)) }
        let yTargets = [bounds.minY, bounds.maxY] + neighbours.flatMap { [$0.minY, $0.maxY] }
        if let (delta, line) = best(frame.minY, frame.maxY, frame.midY, yTargets, bounds.midY) { result.y += delta; guides.append(Guide(vertical: false, position: line)) }
        result = inside(result, bounds)
        return (result, guides)
    }

    /// Where a released picture comes to rest: a throw travels on for a moment, then the frame
    /// stays inside and sticks to nearby edges.
    public static func settle(_ frame: StageRect, velocityX: Double, velocityY: Double, bounds: StageRect, others: [StageRect], threshold: Double = 28) -> StageRect {
        guard frame.finite, bounds.finite else { return frame.finite ? frame : .zero }
        let vx = MediaGeometry.bound(velocityX, -8000...8000, fallback: 0), vy = MediaGeometry.bound(velocityY, -8000...8000, fallback: 0)
        var projected = frame
        projected.x += vx * 0.12; projected.y += vy * 0.12
        return snap(inside(projected, bounds), bounds: bounds, others: others, threshold: threshold).frame
    }

    /// A hard throw toward an edge that would carry most of the picture off the stage puts it away.
    public static func thrownAway(_ frame: StageRect, velocityX: Double, velocityY: Double, bounds: StageRect) -> Bool {
        guard frame.finite, bounds.finite, velocityX.isFinite, velocityY.isFinite, frame.width > 0, frame.height > 0 else { return false }
        guard (velocityX * velocityX + velocityY * velocityY).squareRoot() > 2200 else { return false }
        let x = frame.x + velocityX * 0.2, y = frame.y + velocityY * 0.2
        let visibleX = max(0, min(x + frame.width, bounds.maxX) - max(x, bounds.minX)) / frame.width
        let visibleY = max(0, min(y + frame.height, bounds.maxY) - max(y, bounds.minY)) / frame.height
        return visibleX < 0.5 || visibleY < 0.5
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

    /// Scales around the center (a pinch), keeping the shape when known.
    public static func scale(_ frame: StageRect, by factor: Double, aspect: Double?, bounds: StageRect, minimum: Double) -> StageRect {
        guard frame.finite, bounds.finite, bounds.width > 0, bounds.height > 0 else { return frame.finite ? frame : .zero }
        let factor = MediaGeometry.bound(factor, 0.05...20, fallback: 1)
        let scaled = StageRect(x: frame.midX - frame.width * factor / 2, y: frame.midY - frame.height * factor / 2, width: frame.width * factor, height: frame.height * factor)
        var sized = StageLayout.floating(StageRect(x: 0, y: 0, width: scaled.width, height: scaled.height), aspect: aspect, area: bounds, minimum: minimum)
        sized.x = frame.midX - sized.width / 2; sized.y = frame.midY - sized.height / 2
        return inside(sized, bounds)
    }

    /// Moves a frame inside `bounds`, shrinking it only when it cannot fit.
    public static func inside(_ frame: StageRect, _ bounds: StageRect) -> StageRect {
        guard frame.finite, bounds.finite else { return frame.finite ? frame : .zero }
        let width = min(frame.width, bounds.width), height = min(frame.height, bounds.height)
        return StageRect(x: min(max(frame.x, bounds.minX), bounds.maxX - width), y: min(max(frame.y, bounds.minY), bounds.maxY - height), width: width, height: height)
    }
}
