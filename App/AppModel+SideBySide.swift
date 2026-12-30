import CoreGraphics
import FileManagerCore

/// Files and the browser beside each other. `beside` says how; the explorer is then the open place (`destination` stays one of
/// its own) and the browser stands next to it. It lasts until one of them is closed or the app ends: when the private library
/// opens or locks, both go on with the other library, so they always show the same one.
extension AppModel {
    /// Both are on screen. In a window too narrow for that, only the one used last is, until there is room again.
    var bothShown: Bool { beside != nil && roomForTwo }
    /// The browser is on screen, alone or beside Files.
    var showsBrowser: Bool { beside.map { roomForTwo || $0.used == .browser } ?? (destination == .browser) }
    var showsFiles: Bool { beside.map { roomForTwo || $0.used == .files } ?? (destination != .browser) }
    /// The place another library comes back to: with both open, the browser is not a place of its own.
    func placeBeside(_ place: Destination, behind: Destination?) -> Destination {
        guard beside != nil, place == .browser else { return place }
        return breadcrumbs.first?.albumID != nil ? .albums : behind ?? .files
    }
    /// Keys and commands concern the explorer: it is alone, or was used last.
    var explorerInFront: Bool { destination.explorer && beside?.used != .browser }
    var canStandBeside: Bool { roomForTwo && !windowClosed && !unlockPrompt && !obscured && opened == nil && !stage.state.covering }

    /// What is on screen now.
    var arrangement: ScreenArrangement {
        ScreenArrangement(split: bothShown ? beside : nil, alone: beside?.used ?? (destination == .browser ? .browser : .files))
    }
    /// Keys go to the browser. What a carried screen only shows takes none.
    var browserTakesKeys: Bool { beside.map { $0.used == .browser } ?? (destination == .browser) }

    /// `screen` takes this side (leading: the left one) and the other one keeps the rest. With both open already they change sides.
    func openBeside(_ screen: ScreenSplit.Screen, leading: Bool) {
        guard canStandBeside else { return }
        // Asked for without a finger: the picture at that side makes room.
        if beside == nil, let full = stage.space?.full, let taken = stage.replacement(at: CGPoint(x: leading ? full.minX : full.maxX, y: full.midY), for: nil), roomInstead(of: taken) != nil {
            stand(screen, .over(taken))
        } else { stand(screen, .beside(leading: leading)) }
    }

    // MARK: A carried screen

    /// What letting go of a carried screen does.
    enum ScreenPlan: Equatable {
        case beside(leading: Bool)
        /// With three beside each other already: in the place of one of them.
        case over(SnapReplacement)
        /// Of two, the carried one closes.
        case away
    }
    /// Let go so far above the lower edge, one of two closes.
    private static let closing: CGFloat = 80

    /// What letting `screen` go at `point` (stage points) does. Only the stage before the drag and the point decide, so what moves
    /// meanwhile never changes the answer. `now`: what is shown, which holds on a little.
    func screenPlan(for screen: ScreenSplit.Screen, at point: CGPoint, now: ScreenPlan? = nil) -> ScreenPlan? {
        guard let space = stage.space else { return nil }
        let area = stage.appArea(stage.layout(stage.state, full: space.full, safe: space.safe))
        var held: Bool?
        if case .beside(let leading)? = now { held = leading }
        func side(_ y: CGFloat) -> Bool? { ScreenSplit.landsLeft(x: point.x - area.minX, y: y - area.minY, in: area.width, now: held) }
        guard bothShown else {
            if sharesFull { return replaced(byScreenAt: point, below: area.minY + ScreenSplit.cornerDepth).map { .over($0) } }
            return canStandBeside ? side(point.y).map { .beside(leading: $0) } : nil
        }
        guard canStandBeside, let split = beside, point.y <= area.maxY else { return nil }
        if point.y >= area.maxY - Self.closing - (now == .away ? 24 : 0) { return .away }
        // It may be carried over along the bars. On its own side it stays.
        return side(max(point.y, area.minY + ScreenSplit.cornerDepth)).flatMap { $0 == (split.leading == screen) ? nil : .beside(leading: $0) }
    }

    /// The docks and the two screens once `screen` has gone where `plan` says. Shown while it is carried, and done as it is let go.
    func arranged(_ screen: ScreenSplit.Screen, _ plan: ScreenPlan) -> (state: StageState, screens: ScreenArrangement)? {
        var next = stage.state
        switch plan {
        case .beside(let leading):
            guard canStandBeside else { return nil }
            let first = leading ? screen : screen.other
            var split = beside ?? ScreenSplit(leading: first)
            split.used = screen
            if split.leading != first { split.swap() }
            return (next, ScreenArrangement(split: split, alone: screen))
        case .over(let taken):
            guard sharesFull else { return nil }
            guard case let .picture(id) = taken.target, let room = roomInstead(of: taken) else { return (next, ScreenArrangement(alone: screen)) }
            next.leaveRoom(id)
            // As wide as the picture was, where there is nothing else of it left.
            let own = room.own > 0 ? room.own / room.width : 0.5
            var split = ScreenSplit(leading: room.leading ? screen : screen.other, used: screen)
            split.setShare(room.leading ? own : 1 - own, in: room.width)
            return (next, ScreenArrangement(split: split, alone: screen))
        case .away:
            guard let split = beside else { return nil }
            next.leaveMiddle(for: split.leading == screen ? .leading : .trailing)
            return (next, ScreenArrangement(alone: screen.other))
        }
    }

    /// Everything moves as it would be after letting go. Nothing is settled yet.
    @discardableResult
    func show(_ screen: ScreenSplit.Screen, _ plan: ScreenPlan) -> ScreenArrangement? {
        guard let next = arranged(screen, plan) else { stage.endPreview(); return nil }
        stage.show(next.screens, landing: next.screens.shows(screen) ? screen : nil, on: next.state)
        return next.screens
    }

    /// `screen` goes where `plan` says.
    func stand(_ screen: ScreenSplit.Screen, _ plan: ScreenPlan) {
        guard let next = arranged(screen, plan) else { return }
        if plan == .away { endBeside(keeping: screen.other); return }
        guard let split = next.screens.split else {
            if screen == .browser { openBrowser() } else { leaveBrowser() }
            return
        }
        // Only the sides change: whatever is open stays open.
        if case .beside = plan, beside != nil { beside = split; return }
        closePresented()
        // Files as they were left, as when the browser closes. Nothing is drawn before both are set.
        if destination == .browser { show(.files) }
        if case .over = plan {
            // First the room, then the screen: the other way round it came in far too narrow, over the one beside it.
            stage.apply { $0 = next.state }
            roomForTwo = true
        }
        beside = split
    }

    // MARK: No room for one more

    private var free: Bool { !windowClosed && !unlockPrompt && !obscured && opened == nil && !stage.state.covering }
    /// One screen and docked pictures share the window, and another screen fits only in the place of one of them.
    var sharesFull: Bool { free && !bothShown && (stage.snapsFull() || (!roomForTwo && stage.state.windows.contains { $0.mode.dock?.column == true })) }
    /// The docked picture under a carried screen, or the open screen itself (`below` its bar, where the button starts out).
    func replaced(byScreenAt point: CGPoint, below top: CGFloat) -> SnapReplacement? {
        guard sharesFull, let space = stage.space else { return nil }
        if let picture = stage.dockedPicture(at: point), roomInstead(of: picture) != nil { return picture }
        let content = stage.layout(stage.state, full: space.full, safe: space.safe).content.cgRect
        return content.contains(point) && point.y >= top ? SnapReplacement(target: .screen(destination == .browser || beside?.used == .browser ? .browser : .files), frame: content) : nil
    }
    /// What both screens have once that picture is gone, and which side it left; nil when that is too narrow for them.
    private func roomInstead(of taken: SnapReplacement) -> (width: Double, own: Double, leading: Bool)? {
        guard case let .picture(id) = taken.target, let space = stage.space else { return nil }
        var next = stage.state
        next.leaveRoom(id)
        let before = stage.layout(stage.state, full: space.full, safe: space.safe).content, after = StageLayout.make(next, bounds: space.full, safe: space.safe, minimum: 140).content
        let width = min(space.safe.maxX, after.maxX) - max(space.safe.minX, after.minX)
        return ScreenSplit.fits(width) ? (width, max(0, after.width - before.width), Double(taken.frame.midX) < before.midX) : nil
    }
    /// The other screen beside the one that is open, or the one used last alone again.
    func toggleBeside() {
        if let split = beside { endBeside(keeping: split.used) }
        else { openBeside(destination == .browser ? .files : .browser, leading: false) }
    }
    func endBeside(keeping screen: ScreenSplit.Screen) {
        guard let split = beside else { return }
        closePresented()
        stage.leaveMiddle(for: split.leading == screen ? .trailing : .leading)
        if screen == .files {
            for tab in activeBrowser.visibleTabs { activeBrowser.captureNow(tab) }
            beside = nil
            returnToDocument()
        } else { beside = nil; show(.browser) }
    }
    func useBeside(_ screen: ScreenSplit.Screen) {
        if let split = beside, split.used != screen { beside?.used = screen }
    }
}

extension ScreenSplit.Screen {
    var title: String { self == .files ? "Files" : "Browser" }
    var symbol: String { self == .files ? "folder" : "globe" }
}
