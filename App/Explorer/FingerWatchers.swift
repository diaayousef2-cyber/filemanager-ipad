import UIKit
import FileManagerCore

/// Only a lateral start in the selected List belongs to painting. No gesture is recognized
/// before intent is clear; a tap, a vertical start, or two fingers go to UIKit as before.
final class ListPaintGesture: UIGestureRecognizer {
    private weak var coordinator: ExplorerCoordinator?
    private var finger: UITouch?
    private var start: CGPoint = .zero
    private var row: IndexPath?
    private var revision: Int?

    init(coordinator: ExplorerCoordinator) {
        self.coordinator = coordinator
        super.init(target: nil, action: nil)
        delaysTouchesBegan = false; delaysTouchesEnded = false
        cancelsTouchesInView = true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard finger == nil, touches.count == 1, let touch = touches.first, touch.type == .direct,
              let coordinator, coordinator.canPaintList, event.modifierFlags.isDisjoint(with: [.command, .shift]),
              let view = view else { end(); return }
        let point = touch.location(in: view)
        guard let path = coordinator.collectionView.indexPathForItem(at: point), coordinator.entry(at: path) != nil else { state = .failed; return }
        finger = touch; start = point; row = path; revision = coordinator.shown.listing.revision
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let finger, touches.contains(finger), let view, let coordinator, coordinator.canPaintList,
              revision == coordinator.shown.listing.revision else { end(); return }
        let point = finger.location(in: view)
        if state == .possible {
            let dx = abs(point.x - start.x), dy = abs(point.y - start.y)
            guard hypot(dx, dy) >= 12 else { return }
            guard dx >= dy * 1.5, let row, coordinator.beginListPaint(row) else { state = .failed; return }
            state = .began
        } else if state == .began || state == .changed { state = .changed }
        if let path = coordinator.collectionView.indexPathForItem(at: point) { coordinator.moveListPaint(path) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if (state == .began || state == .changed), let finger, let view,
           let path = coordinator?.collectionView.indexPathForItem(at: finger.location(in: view)) { coordinator?.moveListPaint(path) }
        if state == .began || state == .changed { coordinator?.finishListPaint(); state = .ended }
        else { state = .failed }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { super.touchesCancelled(touches, with: event); end() }
    private func end() {
        if state == .began || state == .changed { coordinator?.finishListPaint(); state = .cancelled }
        else { state = .failed }
    }
    override func reset() { super.reset(); coordinator?.finishListPaint(); finger = nil; row = nil; revision = nil }
}

/// Lets a gesture run together with every other one while `allowed` says so (two fingers on one
/// media file: the spread must not wait for the list's scrolling or selecting).
final class SimultaneousGestures: NSObject, UIGestureRecognizerDelegate {
    var allowed: @MainActor () -> Bool = { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        MainActor.assumeIsolated { allowed() }
    }
}

/// Lets a gesture see only touches at places `receives` accepts, and never hold another one back.
final class PlaceGestures: NSObject, UIGestureRecognizerDelegate {
    var receives: @MainActor (CGPoint) -> Bool = { _ in false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            let point = touch.location(in: gestureRecognizer.view)
            guard receives(point) else { last = nil; return false }
            close = last.map { hypot($0.x - point.x, $0.y - point.y) <= 40 } ?? false
            last = point
            return true
        }
    }
    /// The last touch landed near the one before it.
    @MainActor private(set) var close = false
    @MainActor private var last: CGPoint?
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}

/// Taps on a navigation bar where it holds nothing: not a button, a field or a title of its own.
final class BlankBarTaps: NSObject, UIGestureRecognizerDelegate {
    var blank: @MainActor () -> Bool = { false }
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            guard blank(), let bar = recognizer.view else { return false }
            var view = touch.view
            while let current = view, current !== bar {
                let name = String(describing: type(of: current))
                if current is UIControl || ["Button", "Hosting", "Adaptor", "Search", "Item"].contains(where: name.contains) { return false }
                view = current.superview
            }
            return view === bar
        }
    }
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Sees two fingers land on the explorer and tells the coordinator where, without ever recognizing:
/// every other gesture runs as before.
final class FingerWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var coordinator: ExplorerCoordinator?
    private var touches: [UITouch] = []
    /// Where the first two fingers went down.
    private var starts: [CGPoint] = []
    init(coordinator: ExplorerCoordinator) {
        self.coordinator = coordinator
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        self.touches.append(contentsOf: touches)
        coordinator?.choosing = HardwareKeyboard.attached && !event.modifierFlags.isDisjoint(with: [.command, .shift])
        coordinator?.extending = HardwareKeyboard.attached && event.modifierFlags.contains(.shift)
        coordinator?.fingersLanded(touches.count)
        guard let view, self.touches.count == 2 else { return }
        starts = self.touches.map { $0.location(in: view) }
        coordinator?.noteFingers(starts)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { super.touchesEnded(touches, with: event); lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { super.touchesCancelled(touches, with: event); lift(touches) }
    private func lift(_ ended: Set<UITouch>) {
        touches.removeAll { ended.contains($0) }
        coordinator?.fingersUp(ended.count)
        if touches.isEmpty { state = .failed; coordinator?.fingersLifted() }
    }
    override func reset() {
        super.reset()
        // Fingers iPadOS takes away without a word (a system gesture, another window in front) are up as well: the list would
        // go on believing that two fingers hold it, and neither bounce, refresh, select nor swipe back.
        if !touches.isEmpty { coordinator?.fingersUp(touches.count); coordinator?.fingersLifted() }
        touches = []; starts = []
    }

    /// The first two fingers since they went down: how much farther apart they are, and how far
    /// their midpoint moved.
    func motion() -> (spread: CGFloat, travel: CGFloat)? {
        guard let view, touches.count >= 2, starts.count == 2 else { return nil }
        let a = touches[0].location(in: view), b = touches[1].location(in: view)
        let spread = hypot(a.x - b.x, a.y - b.y) - hypot(starts[0].x - starts[1].x, starts[0].y - starts[1].y)
        let travel = hypot((a.x + b.x - starts[0].x - starts[1].x) / 2, (a.y + b.y - starts[0].y - starts[1].y) / 2)
        return (spread, travel)
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}

/// One finger held still on empty space at the public top level turns taps of other fingers into picks
/// (`AppModel.pickHeld`): the folders tapped are selected in order instead of opened. Never recognizes,
/// so every other gesture runs as before; lifting the held finger returns to ordinary taps.
final class HoldWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var coordinator: ExplorerCoordinator?
    private var held: UITouch?
    private var heldStart = CGPoint.zero
    private var heldTime: TimeInterval = 0
    /// Every finger down on the list.
    private var down = Set<ObjectIdentifier>()
    private var holding = false
    private var pending: Task<Void, Never>?
    /// Taps of other fingers in progress: where and when each went down. Also those that begin before the hold does.
    private var taps: [ObjectIdentifier: (start: CGPoint, time: TimeInterval, now: CGPoint)] = [:]
    /// Taps that ended before the hold began, in their order.
    private var early: [CGPoint] = []
    /// The time to hold has come, but another finger that landed almost with it is still down.
    private var due = false
    private static let delay: TimeInterval = 0.3
    /// How far the held finger may move before it holds; afterwards it may move freely.
    private static let slop: CGFloat = 20
    /// How far and how long another finger may move and stay for a tap: this need not be exact.
    private static let tapSlop: CGFloat = 40, tapTime: TimeInterval = 0.8

    init(coordinator: ExplorerCoordinator) {
        self.coordinator = coordinator
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let view else { return }
        for touch in touches {
            down.insert(ObjectIdentifier(touch))
            let point = touch.location(in: view)
            if held == nil, !holding {
                guard coordinator?.mayHold(at: point) == true else { continue }
                held = touch; heldStart = point; heldTime = touch.timestamp; early = []; due = false
                coordinator?.holdPending = true
                pending = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(Self.delay))
                    guard let self, !Task.isCancelled, self.held != nil else { return }
                    self.start()
                }
            } else if held != nil {
                taps[ObjectIdentifier(touch)] = (point, touch.timestamp, point)
                if holding { self.coordinator?.holdTouch(at: point) }
            }
        }
    }

    /// Whether it holds now, waits for the other finger, or is one of two that change the size.
    private func start() {
        guard let held, let view else { return }
        let point = held.location(in: view), first = taps.values.min { $0.time < $1.time }
        let spread = first.map { hypot($0.now.x - point.x, $0.now.y - point.y) - hypot($0.start.x - heldStart.x, $0.start.y - heldStart.y) } ?? 0
        switch HoldStart.decide(others: taps.values.map { $0.time - heldTime }, spread: Double(spread)) {
        case .hold: due = false; begin()
        case .wait: due = true
        case .size: pinching()
        }
    }
    /// Two fingers change the size of the tiles: neither holds, and nothing they touched opens.
    func pinching() {
        guard !holding, held != nil else { return }
        early = []; giveUp()
    }
    private func begin() {
        guard coordinator?.beginHold() == true else { giveUp(); return }
        holding = true
        // What was tapped a moment too soon counts, and what is being touched shows it.
        let waiting = early; early = []
        for point in waiting { coordinator?.holdTouch(at: point); coordinator?.holdTap(at: point) }
        for tap in taps.values { coordinator?.holdTouch(at: tap.start) }
    }
    /// It was no hold: a tap made meanwhile is an ordinary one.
    private func giveUp() {
        pending?.cancel(); pending = nil; held = nil; taps = [:]; due = false
        coordinator?.holdPending = false
        let waiting = early; early = []
        if let point = waiting.first { coordinator?.openRow(at: point) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let view else { return }
        for touch in touches {
            let point = touch.location(in: view)
            if touch === held, !holding, hypot(point.x - heldStart.x, point.y - heldStart.y) > Self.slop {
                // It moved before it was held: a scroll, not a hold.
                giveUp()
            } else if let tap = taps[ObjectIdentifier(touch)], hypot(point.x - tap.start.x, point.y - tap.start.y) > Self.tapSlop {
                taps[ObjectIdentifier(touch)] = nil
                if holding { coordinator?.holdLetGo(at: tap.start) }
            } else { taps[ObjectIdentifier(touch)]?.now = point }
        }
        if due { start() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        for touch in touches where touch !== held {
            guard let tap = taps.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            // The folder the finger came down on counts, also when it lifts beside it.
            if touch.timestamp - tap.time >= Self.tapTime { if holding { coordinator?.holdLetGo(at: tap.start) } }
            else if holding { coordinator?.holdTap(at: tap.start) } else { early.append(tap.start) }
        }
        // The tap made too soon is over, and the first finger still rests.
        if due, held.map({ !touches.contains($0) }) == true { start() }
        lift(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        for touch in touches { taps[ObjectIdentifier(touch)] = nil }
        lift(touches)
    }

    private func lift(_ ended: Set<UITouch>) {
        for touch in ended { down.remove(ObjectIdentifier(touch)) }
        if let held, ended.contains(held) { release() }
        if down.isEmpty { state = .failed }
    }

    private func release() {
        guard holding else { if held != nil { giveUp() }; return }
        pending?.cancel(); pending = nil
        held = nil; taps = [:]; early = []; due = false
        holding = false; coordinator?.holdPending = false; coordinator?.endHold()
    }

    override func reset() {
        super.reset()
        down = []
        release()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}
