import Foundation

/// Per-scene, in-memory geometry. A changing finger preview must not evict the
/// stationary baseline used to target the finger. Neither slot owns media or readers.
public struct StageLayoutCache: Sendable {
    private struct Slot: Sendable {
        let state: StageState, bounds: StageRect, safe: StageRect, aspects: [UUID: Double], minimum: Double, split: ScreenSplit?
        let layout: StageLayout
        func matches(_ state: StageState, _ bounds: StageRect, _ safe: StageRect, _ aspects: [UUID: Double], _ minimum: Double, _ split: ScreenSplit?) -> Bool {
            self.split == split && self.bounds == bounds && self.safe == safe && self.minimum == minimum && self.state == state && self.aspects == aspects
        }
    }
    private var primary: Slot?, transient: Slot?
    public init() {}
    public mutating func layout(_ state: StageState, bounds: StageRect, safe: StageRect, aspects: [UUID: Double], minimum: Double, split: ScreenSplit? = nil, preview: Bool = false) -> StageLayout {
        if let slot = preview ? transient : primary, slot.matches(state, bounds, safe, aspects, minimum, split) { return slot.layout }
        let value = StageLayout.make(state, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum, split: split)
        let slot = Slot(state: state, bounds: bounds, safe: safe, aspects: aspects, minimum: minimum, split: split, layout: value)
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
    /// The dock between the two screens, a part of `content` that neither of them has.
    public var between: StageRect?

    private init(content: StageRect, frames: [UUID: StageRect], order: [UUID], docks: [StageDockSide: StageRect], between: StageRect? = nil) {
        self.between = between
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
    /// `split`: how the app's two screens share what the docks leave, while both are there.
    /// `aspects` holds width ÷ height of each window's media when known; `minimum` is the smallest side.
    public static func make(_ state: StageState, bounds: StageRect, safe: StageRect? = nil, aspects: [UUID: Double] = [:], minimum: Double = 120, split: ScreenSplit? = nil) -> StageLayout {
        guard bounds.finite, bounds.width > 0, bounds.height > 0 else { return StageLayout(content: .zero, frames: [:], order: [], docks: [:]) }
        let area = safe.flatMap { $0.finite && $0.width > 0 && $0.height > 0 ? clip($0, to: bounds) : nil } ?? bounds
        // Docks: columns first (full height), then rows between them. The content keeps at least a fifth.
        var sides: [StageDockSide: [StageWindow]] = [:]
        for window in state.windows { if let side = window.mode.dock { sides[side, default: []].append(window) } }
        func thickness(_ side: StageDockSide) -> Double {
            guard sides[side] != nil else { return 0 }
            return (side.column ? bounds.width : bounds.height) * MediaGeometry.bound(state.docks[side], StageState.dockRange, fallback: 0.4)
        }
        var leading = thickness(.leading), trailing = thickness(.trailing), middle = thickness(.middle)
        let columns = leading + trailing + middle, maxColumns = bounds.width * 0.8
        if columns > maxColumns { leading *= maxColumns / columns; trailing *= maxColumns / columns; middle *= maxColumns / columns }
        var top = thickness(.top), bottom = thickness(.bottom)
        let rows = top + bottom, maxRows = bounds.height * 0.8
        if rows > maxRows { top *= maxRows / rows; bottom *= maxRows / rows }
        // Every edge is computed once and shared, so docks and content meet exactly.
        let left = bounds.x + leading
        var right = max(left, bounds.maxX - trailing), start: Double?
        let trailingEdge = right
        if middle > 0 {
            let first = max(area.minX, left), room = min(area.maxX, right) - first - middle
            if let split, state.main == nil, ScreenSplit.fits(room) { start = first + split.width(of: split.leading, in: room) }
            else { right = max(left, right - middle) }
        }
        let upper = bounds.y + top, lower = max(upper, bounds.maxY - bottom)
        var dockAreas: [StageDockSide: StageRect] = [:]
        if leading > 0 { dockAreas[.leading] = StageRect(x: bounds.x, y: bounds.y, width: left - bounds.x, height: bounds.height) }
        if trailing > 0 { dockAreas[.trailing] = StageRect(x: trailingEdge, y: bounds.y, width: bounds.maxX - trailingEdge, height: bounds.height) }
        if top > 0 { dockAreas[.top] = StageRect(x: left, y: bounds.y, width: right - left, height: upper - bounds.y) }
        if bottom > 0 { dockAreas[.bottom] = StageRect(x: left, y: lower, width: right - left, height: bounds.maxY - lower) }
        let content = StageRect(x: left, y: upper, width: right - left, height: lower - upper)
        if middle > 0 {
            dockAreas[.middle] = start.map { StageRect(x: $0, y: upper, width: middle, height: lower - upper) }
                ?? StageRect(x: right, y: bounds.y, width: trailingEdge - right, height: bounds.height)
        }

        var frames: [UUID: StageRect] = [:]
        var order: [UUID] = []
        if let main = state.main, state.expanded == nil { frames[main.id] = content; order.append(main.id) }
        if let expanded = state.expanded { frames[expanded.id] = bounds; order.append(expanded.id) }
        for side in StageDockSide.allCases {
            guard let members = sides[side], let dock = dockAreas[side] else { continue }
            let cells = side.column && members.count == 2 && state.abreast(side) ? row(members.count, in: dock) : tiles(members.map { aspects[$0.id] }, in: dock)
            for (window, cell) in zip(members, cells) { frames[window.id] = cell }
        }
        for window in state.windows where window.mode.dock != nil { order.append(window.id) }
        for window in state.windows where window.mode.floating {
            // New geometry (rotation, window resize or a newly known media
            // aspect) must not push a previously contained picture off screen.
            // A deliberately off-edge picture still uses the free-drag policy.
            frames[window.id] = floating(window.frame.placed(in: area), aspect: aspects[window.id], area: area,
                                         minimum: minimum, keep: window.frame.insideUnitBounds ? nil : visible)
            order.append(window.id)
        }
        return StageLayout(content: content, frames: frames, order: order, docks: dockAreas, between: start == nil ? nil : dockAreas[.middle])
    }
    /// The width the app's screens have in `safe`.
    public func room(in safe: StageRect) -> Double { max(0, min(safe.maxX, content.maxX) - max(safe.minX, content.minX) - (between?.width ?? 0)) }

    /// Equal parts of `area` beside each other.
    static func row(_ count: Int, in area: StageRect) -> [StageRect] {
        let gap = min(Self.gap, area.width / (Double(count) * 4)), width = (area.width - gap * Double(count - 1)) / Double(count)
        return (0..<count).map { StageRect(x: area.x + Double($0) * (width + gap), y: area.y, width: width, height: area.height) }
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
        // A finger that slides off the glass is still at that edge.
        let px = min(max(x, bounds.minX), bounds.maxX), py = min(max(y, bounds.minY), bounds.maxY)
        guard let side = StageSnap.dockZone(x: px, y: py, bounds: bounds, edge: edge) else { return nil }
        let peers = state.docked(side).filter { $0.id != id }
        // Two in a column usually stand one above the other, two in a row beside each other: only that direction decides, and
        // never how close the finger is to the edge, which made the right side answer otherwise than the left one.
        let frames = peers.compactMap { layout.frames[$0.id] }
        let across = frames.count > 1 ? abs(frames[0].midX - frames[1].midX) > abs(frames[0].midY - frames[1].midY) : !side.column
        var position = peers.count
        var nearest = Double.infinity
        for (n, window) in peers.enumerated() {
            guard let frame = layout.frames[window.id] else { continue }
            let distance = hypot(frame.midX - px, frame.midY - py)
            if distance < nearest { nearest = distance; position = (across ? px > frame.midX : py > frame.midY) ? n + 1 : n }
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

    /// Menu size presets are centered on the current picture where possible,
    /// but they unlike a free drag must leave the entire window reachable.
    public static func presetFloating(_ frame: StageRect, fraction: Double, aspect: Double?, area: StageRect, minimum: Double) -> StageRect {
        guard area.finite, area.width > 0, area.height > 0 else { return frame.finite ? frame : .zero }
        let fraction = MediaGeometry.bound(fraction, 0...1, fallback: StageState.defaultFrame.width)
        let size = floating(StageRect(x: area.x, y: area.y, width: fraction * area.width, height: fraction * area.height),
                            aspect: aspect, area: area, minimum: minimum)
        let centerX = frame.finite ? frame.midX : area.midX
        let centerY = frame.finite ? frame.midY : area.midY
        return StageSnap.inside(StageRect(x: centerX - size.width / 2, y: centerY - size.height / 2,
                                         width: size.width, height: size.height), area)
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
