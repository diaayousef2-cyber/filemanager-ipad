import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FileManagerCore

extension UTType {
    static let browserTabOrder = UTType(exportedAs: "local.personal.filemanager.browser-tab")
}

struct BrowserTabDrag: Codable, Transferable {
    let owner: UUID
    let session: UUID
    let tab: UUID
    /// Held by the address of its pane.
    var fromAddress = false

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .browserTabOrder)
    }
}

/// The browser's own space for UIKit touches. A finger's place is taken through this view, which lies in
/// the browser's layout, never through the window: inside LiveContainer the window can be turned against
/// the interface, so window coordinates swap x and y (a sideways move came out as a vertical one).
final class BrowserTouchSpace: UIView {
    /// Where this view lies in SwiftUI's global space.
    var origin = CGPoint.zero
    @MainActor private static var spaces: [ObjectIdentifier: WeakSpace] = [:]
    private struct WeakSpace { weak var view: BrowserTouchSpace? }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        Self.spaces = Self.spaces.filter { $0.value.view?.window != nil }
        if let window { Self.spaces[ObjectIdentifier(window)] = WeakSpace(view: self) }
    }

    /// The browser's space in the window of `view`, if the browser is there.
    @MainActor static func space(of view: UIView) -> BrowserTouchSpace? {
        guard let window = view.window, let space = spaces[ObjectIdentifier(window)]?.view, space.window === window else { return nil }
        return space
    }

    /// A place and frame of `view` in SwiftUI's global space.
    @MainActor static func global(_ point: CGPoint, frame: CGRect, of view: UIView) -> (CGPoint, CGRect) {
        guard let space = space(of: view) else { return (view.convert(point, to: nil), view.convert(frame, to: nil)) }
        let place = view.convert(point, to: space), box = view.convert(frame, to: space)
        return (CGPoint(x: place.x + space.origin.x, y: place.y + space.origin.y), box.offsetBy(dx: space.origin.x, dy: space.origin.y))
    }
}

/// Puts a `BrowserTouchSpace` under the browser; `origin` is its frame's origin in the global space.
struct BrowserTouchSpaceView: UIViewRepresentable {
    let origin: CGPoint
    func makeUIView(context: Context) -> BrowserTouchSpace {
        let view = BrowserTouchSpace()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }
    func updateUIView(_ view: BrowserTouchSpace, context: Context) { view.origin = origin }
}

/// A finger held on a tab (or on a pane's address), in SwiftUI's global space.
struct TabHold {
    enum Phase { case began, moved, ended, cancelled, menu }
    let item: BrowserTabDrag
    let phase: Phase
    let point: CGPoint
    /// Where the held view is.
    var frame: CGRect
}

/// A quick swipe belongs to the strip's scrolling. A finger that rests lifts the tab with its list of
/// actions, as the system's menus do, and the same touch then carries it until it is let go.
struct TabTouch: UIViewRepresentable {
    let item: BrowserTabDrag
    let select: () -> Void
    /// True when the touch turned out to be a tap after all.
    let hold: (TabHold) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(surface: self) }

    func makeUIView(context: Context) -> UIView {
        let view = TouchArea()
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.left = { [weak coordinator = context.coordinator] in coordinator?.left() }
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 8
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        tap.require(toFail: hold)
        // The right button of a mouse or trackpad.
        let click = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.click(_:)))
        click.buttonMaskRequired = .secondary
        // Only a pointer has buttons: a finger's tap must never count as a right click.
        click.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        for gesture in [hold, tap, click] { view.addGestureRecognizer(gesture) }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.surface = self }

    /// Says when it leaves the window: its gesture ends then without a word, and the tab would hang in the air.
    private final class TouchArea: UIView {
        var left: () -> Void = {}
        override func willMove(toWindow newWindow: UIWindow?) { super.willMove(toWindow: newWindow); if newWindow == nil, window != nil { left() } }
    }

    @MainActor final class Coordinator: NSObject {
        var surface: TabTouch

        private var holding = false

        init(surface: TabTouch) { self.surface = surface }

        func left() {
            guard holding else { return }
            holding = false
            _ = surface.hold(TabHold(item: surface.item, phase: .cancelled, point: .zero, frame: .zero))
        }
        @objc func tap() { surface.select() }
        @objc func click(_ gesture: UITapGestureRecognizer) { _ = report(gesture, .menu) }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            holding = gesture.state == .began || gesture.state == .changed
            switch gesture.state {
            case .began: _ = report(gesture, .began)
            case .changed: _ = report(gesture, .moved)
            case .ended: if report(gesture, .ended) { surface.select() }
            case .cancelled, .failed: _ = report(gesture, .cancelled)
            default: break
            }
        }

        @discardableResult private func report(_ gesture: UIGestureRecognizer, _ phase: TabHold.Phase) -> Bool {
            guard let view = gesture.view else { return false }
            let (point, frame) = BrowserTouchSpace.global(gesture.location(in: view), frame: view.bounds, of: view)
            return surface.hold(TabHold(item: surface.item, phase: phase, point: point, frame: frame))
        }
    }
}

/// Where the strip and its tabs are right now. Not observed: it changes with every scrolled point.
@MainActor final class TabStripRuler {
    var frame = CGRect.zero
    var rightToLeft = false
    var offset = 0.0
    var layout = BrowserTabStripLayout(count: 0, selected: nil, viewport: 0)
    var scroll: (Double) -> Void = { _ in }
    /// The row of pinned tabs, and how far it is scrolled.
    var pins = CGRect.zero, pinsOffset = 0.0
    private var drifting: Task<Void, Never>?
    private var speed = 0.0
    private var driftTick: (() -> Void)?
    var isDrifting: Bool { drifting != nil }

    func slotFrame(_ index: Int, in layout: BrowserTabStripLayout) -> CGRect {
        let place = layout.place(index, offset: max(0, min(layout.furthest, offset)))
        return CGRect(x: frame.minX + BrowserTabAxis.physicalStart(place.x, width: place.width, container: frame.width, rtl: rightToLeft),
                      y: frame.minY, width: place.width, height: BrowserTabStrip.height)
    }
    func pinFrame(_ index: Int) -> CGRect {
        let start = Double(index) * (BrowserTabPins.side + BrowserTabPins.gap) - pinsOffset
        return CGRect(x: pins.minX + BrowserTabAxis.physicalStart(start, width: BrowserTabPins.side, container: pins.width, rtl: rightToLeft),
                      y: pins.minY, width: BrowserTabPins.side, height: BrowserTabPins.side)
    }

    /// Where a tab will lie once it is pinned (the last circle) or no longer pinned (the first tab), with `pinned` circles
    /// and `count` tabs then. The circles and the strip share the room they have now.
    func frame(pinned: Int, count: Int, selected: Int?, toPin: Bool, circlesNow: Bool) -> CGRect {
        let whole = circlesNow ? pins.union(frame) : frame
        let circles = BrowserTabPins.width(pinned, room: whole.width)
        if toPin {
            let start = min(Double(pinned - 1) * (BrowserTabPins.side + BrowserTabPins.gap), circles - BrowserTabPins.side)
            return CGRect(x: whole.minX + BrowserTabAxis.physicalStart(start, width: BrowserTabPins.side, container: whole.width, rtl: rightToLeft),
                          y: whole.minY, width: BrowserTabPins.side, height: BrowserTabPins.side)
        }
        let before = pinned > 0 ? circles + BrowserTabPins.gap : 0
        layout = BrowserTabStripLayout(count: count, selected: selected, viewport: whole.width - before)
        let place = layout.place(0, offset: 0)
        return CGRect(x: whole.minX + BrowserTabAxis.physicalStart(before + place.x, width: place.width, container: whole.width, rtl: rightToLeft),
                      y: whole.minY, width: place.width, height: BrowserTabStrip.height)
    }

    /// Scrolls along while a tab is held near an end.
    func drift(_ speed: Double, tick: @escaping () -> Void) {
        self.speed = speed
        guard speed != 0, nextOffset != offset else { stopDrift(); return }
        driftTick = tick // The latest finger position wins while the same ticker continues.
        guard !isDrifting else { return }
        drifting = Task { [weak self] in
            while !Task.isCancelled, self?.advanceDrift() == true {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    func stopDrift() {
        speed = 0; driftTick = nil
        drifting?.cancel(); drifting = nil
    }

    private var nextOffset: Double { min(layout.furthest, max(0, offset + speed)) }
    private func advanceDrift() -> Bool {
        let next = nextOffset
        guard next != offset else { stopDrift(); return false }
        offset = next; scroll(next); driftTick?()
        guard speed != 0, nextOffset != offset else { stopDrift(); return false }
        return true
    }
}

/// A tab picked up by the finger: where it is, where it would go, and its list of actions while it is
/// only held. Only coarse changes are published here; the way of the finger is `motion`'s.
@MainActor final class TabLift: ObservableObject {
    struct Held: Equatable {
        let id = UUID()
        let item: BrowserTabDrag
        let frame: CGRect
        let start: CGPoint
        /// Among how many circles it is one; nil: a tab of the strip.
        var pins: Int?
        static func == (left: Held, right: Held) -> Bool { left.id == right.id }
    }

    @MainActor final class Motion: ObservableObject {
        @Published var frame = CGRect.zero
        @Published var raised = false
    }

    @Published private(set) var held: Held?
    /// The actions of the held tab are showing.
    @Published private(set) var menu = false
    /// Its place in the strip while it is carried, or the half of the page it would take.
    @Published private(set) var slot: Int?
    @Published private(set) var leading: Bool?
    /// Carried out of the row: its place there shows it faintly.
    @Published private(set) var away = false
    let motion = Motion()
    let ruler = TabStripRuler()
    /// The part of the page that takes a tab (window coordinates), empty when it is too narrow for two.
    var dropArea = CGRect.zero
    private var moved = false
    private var settling = false
    private var carry = BrowserTabCarry()

    /// Returns true for a touch that ends as a tap (an address held and let go where it was).
    @discardableResult
    func handle(_ hold: TabHold, model: BrowserModel) -> Bool {
        switch hold.phase {
        case .began: begin(hold, model: model)
        case .menu:
            guard held == nil, !hold.item.fromAddress else { return false }
            begin(hold, model: model)
            showMenu()
        case .moved:
            guard let held, held.item.tab == hold.item.tab, !settling else { return false }
            let way = CGSize(width: hold.point.x - held.start.x, height: hold.point.y - held.start.y)
            if !moved {
                guard hypot(way.width, way.height) > 10 else { return false }
                moved = true
                if menu { withoutAnimation { menu = false } }
            }
            let point = hold.point
            if held.item.fromAddress {
                motion.frame = held.frame.offsetBy(dx: way.width, dy: way.height)
            } else {
                let wasInRow = carry.inRow
                let row = held.pins == nil ? ruler.frame : ruler.pins
                carry.move(x: point.x, y: point.y, stripX: row.minX...max(row.minX, row.maxX),
                           stripTop: ruler.frame.minY, stripBottom: ruler.frame.maxY,
                           pageTop: dropArea.minY, pageX: dropArea.isEmpty ? nil : dropArea.minX...dropArea.maxX)
                // In the row only sideways moves count; out of it the tab follows the finger.
                let frame = held.frame.offsetBy(dx: way.width, dy: carry.inRow ? 0 : way.height)
                if wasInRow != carry.inRow { Design.Motion.run(Design.Motion.quick) { motion.frame = frame } } else { motion.frame = frame }
            }
            place(point)
            let reach = 44.0
            let speed: Double = held.item.fromAddress || held.pins != nil || !carry.inRow ? 0 : point.x < ruler.frame.minX + reach ? -9 : point.x > ruler.frame.maxX - reach ? 9 : 0
            ruler.drift(ruler.rightToLeft ? -speed : speed) { [weak self] in self?.place(point) }
        case .ended:
            guard let held, held.item.tab == hold.item.tab, !settling else { return false }
            if moved { drop(held, at: hold.point, model: model) }
            else if !menu {
                // The address has no list: let go where it was, it is a tap.
                finish()
                return true
            }
        case .cancelled:
            if let held, !settling, !menu { settle(to: held.frame) }
        }
        return false
    }

    func cancel() {
        ruler.stopDrift(); carry.reset()
        if held != nil || menu || slot != nil || leading != nil { finish() }
    }

    private func overStrip(_ point: CGPoint) -> Bool { ruler.frame.insetBy(dx: -40, dy: -12).contains(point) }

    private func begin(_ hold: TabHold, model: BrowserModel) {
        guard model.ownsDrag(hold.item) else { return }
        // From the address, a tab of ordinary size under the finger.
        let size = CGSize(width: 200, height: BrowserTabStrip.height)
        let frame = hold.item.fromAddress ? CGRect(x: hold.point.x - size.width / 2, y: hold.point.y - size.height / 2, width: size.width, height: size.height) : hold.frame
        settling = false; moved = false; carry.reset()
        withoutAnimation {
            menu = false; slot = nil; leading = nil; away = false
            motion.frame = frame; motion.raised = false
            held = Held(item: hold.item, frame: frame, start: hold.point, pins: model.tab(hold.item.tab)?.isPinned == true && !hold.item.fromAddress ? model.pinnedTabs.count : nil)
        }
        Haptics.lift()
        Design.Motion.run(Design.Motion.lift) { motion.raised = true }
        if hold.phase == .began, !hold.item.fromAddress { showMenu() }
    }

    private func showMenu() {
        guard held != nil, !moved, !menu, !settling else { return }
        Design.Motion.run(Design.Motion.quick) { menu = true }
    }

    func closeMenu() {
        guard menu, let held else { return }
        Design.Motion.run(Design.Motion.quick) { menu = false }
        settle(to: held.frame)
    }

    /// Pins the held tab or puts it back: it goes to its new place itself, taking on the other shape on the way.
    func togglePin(_ model: BrowserModel) {
        guard menu, !settling, let held, let tab = model.tab(held.item.tab) else { return }
        let circles = !model.pinnedTabs.isEmpty
        Design.Motion.run { menu = false; model.setPinned(!tab.isPinned, for: tab.id) }
        let strip = model.stripTabs
        let place = ruler.frame(pinned: model.pinnedTabs.count, count: strip.count, selected: strip.firstIndex { $0.id == model.selectedTab }, toPin: !tab.isPinned, circlesNow: circles)
        // The first place in the strip has to be in view.
        if tab.isPinned { Design.Motion.run { ruler.scroll(0) } }
        settle(to: place, Design.Motion.move)
    }

    private func place(_ point: CGPoint) {
        guard let held, !settling else { return }
        var next: Int?, side: Bool?
        if !held.item.fromAddress {
            switch carry.target {
            case .strip:
                let strip = held.pins == nil ? ruler.frame : ruler.pins
                let x = BrowserTabAxis.start(minX: motion.frame.minX, maxX: motion.frame.maxX, inMin: strip.minX, inMax: strip.maxX, rtl: ruler.rightToLeft)
                next = held.pins.map { BrowserTabPins.slot(at: x, offset: ruler.pinsOffset, count: $0) }
                    ?? ruler.layout.slot(at: x, offset: ruler.offset)
            case .page(let physicalLeft): side = physicalLeft != ruler.rightToLeft
            case .none: break
            }
        }
        let out = !held.item.fromAddress && moved && !carry.inRow
        guard slot != next || leading != side || away != out else { return }
        if leading != side, side != nil { Haptics.select() }
        Design.Motion.run(Design.Motion.quick) { slot = next; leading = side; away = out }
    }

    private func drop(_ held: Held, at point: CGPoint, model: BrowserModel) {
        place(point)
        ruler.stopDrift()
        guard model.ownsDrag(held.item), let source = (held.pins == nil ? model.stripTabs : model.pinnedTabs).firstIndex(where: { $0.id == held.item.tab }) else { finish(); return }
        if held.item.fromAddress {
            if overStrip(point) { Design.Motion.run { _ = model.returnPane(held.item) } }
            vanish()
        } else if let leading {
            Design.Motion.run { self.leading = nil; _ = model.placeTab(held.item.tab, leading: leading) }
            vanish()
        } else if let slot {
            // The others already made room: the new order changes nothing on screen.
            withoutAnimation {
                self.slot = nil
                if source != slot { model.arrange(held.item.tab, to: slot) }
            }
            if held.pins != nil { settle(to: ruler.pinFrame(slot)); return }
            let strip = model.stripTabs
            settle(to: ruler.slotFrame(slot, in: BrowserTabStripLayout(count: strip.count, selected: strip.firstIndex { $0.id == model.selectedTab }, viewport: ruler.layout.viewport)))
        } else { settle(to: held.pins == nil ? ruler.slotFrame(source, in: ruler.layout) : ruler.pinFrame(source)) }
    }

    /// The tab goes to its place and becomes the one in the strip again.
    private func settle(to frame: CGRect, _ animation: Animation = Design.Motion.lift) {
        ruler.stopDrift()
        guard let current = held else { return }
        settling = true
        Design.Motion.run(animation) {
            motion.frame = frame; motion.raised = false
            slot = nil; leading = nil
        } then: { [weak self] in
            if let self, self.held == current { self.finish() }
        }
    }

    private func vanish() {
        withAnimation(Design.Motion.fade) { held = nil; away = false }
        settling = false; moved = false
    }

    private func finish() {
        withoutAnimation { held = nil; menu = false; slot = nil; leading = nil; away = false }
        settling = false; moved = false
    }

    private func withoutAnimation(_ changes: () -> Void) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet, changes)
    }
}

/// The tab under the finger, lifted out of its own place, and its actions below it.
struct TabLiftOverlay: View {
    @Environment(\.layoutDirection) private var direction
    @ObservedObject var model: BrowserModel
    @ObservedObject var lift: TabLift
    /// The browser's place in the window and its size.
    let bounds: CGRect
    var newGroup: (UUID) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            if lift.menu {
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { _ in lift.closeMenu() })
                    .accessibilityHidden(true)
                    .transition(.letsGo)
            }
            if let held = lift.held, let tab = model.tab(held.item.tab) {
                HeldTab(model: model, motion: lift.motion, tab: tab, origin: bounds.origin, over: lift.leading != nil, direction: direction)
                if lift.menu { menu(tab, below: held.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight) // Geometry originates at the window's physical minX.
    }

    private func menu(_ tab: BrowserTab, below frame: CGRect) -> some View {
        let width = min(272, max(1, bounds.width - 16)), x = max(8, min(bounds.width - width - 8, frame.minX)), y = frame.maxY + 8
        return ViewThatFits(in: .vertical) {
            actions(tab)
            ScrollView { actions(tab) }
        }
        .frame(width: width)
        .clipShape(.rounded(Design.Radius.panel))
        .floatingGlass(in: .rounded(Design.Radius.panel))
        .elevation(.lifted)
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal).accessibilityIdentifier("browser.tabMenu")
        .accessibilityAction(.escape) { lift.closeMenu() }
        .frame(maxHeight: max(120, bounds.height - y - 12), alignment: .top)
        .grows(at: CGPoint(x: x, y: y), from: CGPoint(x: frame.midX, y: frame.maxY), in: bounds.size)
    }

    private func actions(_ tab: BrowserTab) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SiteRow(icons: model.icons, address: tab.address, title: tab.title, detail: tab.address == "about:blank" ? "Start Page" : nil)
                .padding(.horizontal, Design.Space.m).padding(.vertical, Design.Space.xs)
            Divider()
            BrowserTabActions(model: model, tab: tab, roomy: bounds.width >= 610, newGroup: { newGroup(tab.id) }, pin: { lift.togglePin(model) }, done: { lift.closeMenu() })
                .buttonStyle(MenuRowStyle())
        }
        .padding(.bottom, 4)
        .environment(\.layoutDirection, direction)
    }
}

private struct HeldTab: View {
    let model: BrowserModel
    @ObservedObject var motion: TabLift.Motion
    let tab: BrowserTab
    let origin: CGPoint
    /// Held over a half of the page that would take it.
    let over: Bool
    let direction: LayoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Both shapes in one place: pinned or unpinned on its way, the one fades into the other.
        ZStack {
            BrowserTabChip(model, tab: tab).opacity(tab.isPinned ? 0 : 1)
            BrowserPinnedChip(model, tab: tab).opacity(tab.isPinned ? 1 : 0)
        }
            .motion(Design.Motion.quick, value: tab.isPinned)
            .environment(\.layoutDirection, direction)
            .frame(width: motion.frame.width, height: motion.frame.height)
            // Lifted out of the strip, every tab keeps the ground it has there.
            .background { StripGround() }
            .scaleEffect(reduceMotion || !motion.raised ? 1 : over ? 0.94 : 1.05)
            .elevation(motion.raised ? .lifted : .flat)
            .offset(x: motion.frame.minX - origin.x, y: motion.frame.minY - origin.y)
            .allowsHitTesting(false).accessibilityHidden(true)
            .motion(Design.Motion.quick, value: over)
            .transition(.opacity)
    }
}

/// What can be done with one tab: the list of a held tab, and the menu of a card in the overview.
struct BrowserTabActions: View {
    @Environment(\.layoutDirection) private var direction
    @ObservedObject var model: BrowserModel
    let tab: BrowserTab
    /// Two pages fit side by side.
    var roomy = false
    var newGroup: () -> Void
    /// Pins the tab, or no longer; nil: at once, where no tab is held.
    var pin: (() -> Void)?
    var done: () -> Void = {}

    var body: some View {
        let index = model.tabs.firstIndex { $0.id == tab.id } ?? 0
        if model.pageURL(tab.id) != nil {
            row("Reload", "arrow.clockwise") { model.reload(tab.id) }
            row("Add to Reading List", "eyeglasses") { model.addToReadingList(tab: tab.id) }
            row("Copy Link", "link") { UIPasteboard.general.url = model.pageURL(tab.id) }
            let translated = model.translator.translating(tab.id)
            row(translated ? "Show Original" : "Translate Page", "translate") { model.toggleTranslation(tab.id) }
        }
        Button(tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin") {
            if let pin { pin() } else { done(); Design.Motion.run { model.setPinned(!tab.isPinned, for: tab.id) } }
        }
            .accessibilityIdentifier("tabMenu.pin")
        row("Duplicate", "plus.square.on.square") { model.duplicateTab(tab.id) }
            .disabled(!model.hasRoom)
        if let open = model.newWindow, model.tab(tab.id)?.address != "about:blank" {
            row("Open in New Window", "macwindow.badge.plus") { open(tab.id) }.accessibilityIdentifier("tabMenu.newWindow")
        }
        if roomy {
            if model.split != nil, model.visibleTabs.contains(tab.id) {
                row("Swap Sides", "rectangle.2.swap") { Design.Motion.run { model.swapSplit() } }
                row("Close Split View", "rectangle") { Design.Motion.run { model.closeSplit(keeping: tab.id) } }
            } else {
                row("Open Side by Side", "rectangle.split.2x1") { Design.Motion.run { model.openSplit(with: tab.id) } }
            }
        }
        if model.mutedTabs.contains(tab.id) || model.audibleTabs.contains(tab.id) {
            let muted = model.mutedTabs.contains(tab.id)
            row(muted ? "Unmute" : "Mute", muted ? "speaker.wave.2" : "speaker.slash") { model.toggleMute(tab.id) }
        }
        if !tab.isPinned { groups }
        Divider()
        row(tab.isPinned ? "Close Tab" : "Close", "xmark", .destructive) { model.closeTab(tab.id) }
        // What closes many leaves pinned tabs alone.
        let ltr = direction == .leftToRight
        if model.tabs.prefix(index).contains(where: { !$0.isPinned }) { row(ltr ? "Close All to the Left" : "Close All to the Right", ltr ? "arrow.left.to.line" : "arrow.right.to.line", .destructive) { model.closeTabs(named: tab.id, scope: .left) } }
        if model.tabs.dropFirst(index + 1).contains(where: { !$0.isPinned }) { row(ltr ? "Close All to the Right" : "Close All to the Left", ltr ? "arrow.right.to.line" : "arrow.left.to.line", .destructive) { model.closeTabs(named: tab.id, scope: .right) } }
        if model.stripTabs.contains(where: { $0.id != tab.id }) { row("Close All Others", "rectangle.on.rectangle.slash", .destructive) { model.closeTabs(named: tab.id, scope: .others) } }
    }
    private var groups: some View {
        Menu {
            ForEach(model.groups) { group in
                Button { done(); model.setGroup(group.id, for: tab.id) } label: {
                    Label { Text(group.name) } icon: { Image(uiImage: group.tint.dot(checked: tab.group == group.id)) }
                }
            }
            if tab.group != nil { Button("Remove from Group", systemImage: "minus.circle") { done(); model.setGroup(nil, for: tab.id) } }
            Divider()
            Button("New Group…", systemImage: "plus") { done(); newGroup() }.disabled(model.groups.count >= BrowserTabGroup.maximum)
        } label: { Label("Add to Group", systemImage: "folder.badge.plus") }
            .menuStyle(.button).accessibilityIdentifier("tabMenu.group")
    }

    private func row(_ title: String, _ symbol: String, _ role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, role: role) { done(); action() }
    }
}

/// A line of a list of actions, like those of the system's menus.
private struct MenuRowStyle: ButtonStyle {
    private struct Line: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 12) {
                configuration.icon.frame(width: 24)
                configuration.title.lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.labelStyle(Line()).font(.body)
            .foregroundStyle(configuration.role == .destructive ? Design.danger : Color.primary)
            .padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color.primary.opacity(configuration.isPressed ? 0.1 : 0))
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
            .hoverEffect(.highlight)
    }
}
