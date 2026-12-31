import Observation
import SwiftUI
import UIKit
import FileManagerCore

/// Files or the browser carried: by the button out of its corner, or by the grip of a screen that stands beside the other. Everything
/// moves meanwhile as it would be after letting go (`StagePreview`), and letting go makes exactly that. In points of the app's window.
/// The button's own window is too small to draw in, so `CornerCarryLayer` shows what is carried in the main one.
@MainActor @Observable final class CornerCarry {
    /// What is carried; nil while nothing is.
    fileprivate(set) var screen: ScreenSplit.Screen?
    fileprivate(set) var point = CGPoint.zero
    /// Letting go now closes it.
    fileprivate(set) var closes = false
    /// Whether the leading corner has its button in what is shown; nil while it is as it is.
    fileprivate(set) var leads: Bool?
}

/// Follows the finger. A touch that began in the button's small window stays with it wherever it goes.
@MainActor final class CornerCarrier: NSObject, UIGestureRecognizerDelegate {
    private unowned let corners: Corners
    weak var model: AppModel?
    weak var host: UIWindow?
    /// The finger that lets go of a carried button does not tap it as well.
    private(set) var busy = false
    private var run = 0
    private weak var finger: UITouch?
    private var tracking: Task<Void, Never>?
    private var finishing = false

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard !busy else { return false }
        finger = touch
        return true
    }

    // UIKit can reset the recognizer during window layout. Never time out a stationary finger.
    func releaseFallback(in event: UIEvent) -> (() -> Void)? {
        guard busy, !finishing, gripped == nil, let finger, event.allTouches?.contains(finger) == true,
              finger.phase == .ended || finger.phase == .cancelled else { return nil }
        let token = run, ended = finger.phase == .ended, point = finger.location(in: host)
        return { [weak self] in
            guard let self, self.run == token, self.busy, !self.finishing else { return }
            if ended { self.follow(point); self.drop() } else { self.putBack() }
        }
    }

    private func trackRelease() {
        tracking = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.busy, !self.finishing else { return }
                if self.finger?.phase == .ended || self.pan?.state == .ended { self.drop(); return }
                guard let finger = self.finger, finger.phase != .cancelled,
                      let host = self.host, let window = finger.window, !window.isHidden,
                      window.windowScene === host.windowScene else { self.putBack(); return }
                // During layout UIKit may coalesce the last change or reset a recognizer.
                // A real stationary touch must stay held until its terminal phase arrives.
                let point = finger.location(in: host)
                if point != self.carry.point { self.follow(point) }
            }
        }
    }
    private weak var pan: UIPanGestureRecognizer?
    /// Where a grip was taken; nil: it is the button.
    private var gripped: CGPoint?
    /// What letting go does now, and a finger that may only pass there.
    private var plan: AppModel.ScreenPlan?
    /// The stage when it was shown.
    private var shownOn: StageState?
    private var carry: CornerCarry { corners.carry }

    init(_ corners: Corners) { self.corners = corners }

    func attach(to window: UIWindow) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(moved(_:)))
        pan.maximumNumberOfTouches = 1; pan.delegate = self
        // The hosting view receives the complete pan even outside the small button window.
        window.rootViewController?.view.addGestureRecognizer(pan)
        self.pan = pan
    }

    /// Nothing lies over the screens.
    private var free: Bool {
        guard let model, let host else { return false }
        return corners.suspensions.isEmpty && corners.panels.isEmpty && host.rootViewController?.presentedViewController == nil
            && !model.windowClosed && !model.unlockPrompt && !model.obscured && model.opened == nil && !model.stage.state.covering
    }
    /// The screen the button stands for, where it can be carried at all.
    private var offered: ScreenSplit.Screen? {
        guard free, let place = corners.place, corners.standing(.leading), !corners.concealed else { return nil }
        return place == .files ? .files : .browser
    }
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool { offered != nil && !busy }
    /// The button's own recognizers cannot keep it from starting.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private func allowed(_ screen: ScreenSplit.Screen) -> Bool { gripped == nil ? offered == screen : free && model?.bothShown == true }
    /// The library locked, a page opened: what was carried goes back.
    func check() {
        guard let screen = carry.screen, busy, !finishing, !allowed(screen) else { return }
        let button = gripped == nil
        putBack()
        if button { pan?.isEnabled = false; pan?.isEnabled = true }
    }

    @objc private func moved(_ pan: UIPanGestureRecognizer) {
        guard pan === self.pan, !finishing else { return }
        guard let window = pan.view?.window, let host else {
            if gripped == nil { putBack() }
            return
        }
        func inHost(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + window.frame.minX - host.frame.minX, y: point.y + window.frame.minY - host.frame.minY) }
        switch pan.state {
        case .began:
            guard !busy, let screen = offered else { return }
            gripped = nil
            lift(screen, from: inHost(CGPoint(x: window.bounds.midX, y: window.bounds.midY)), to: inHost(pan.location(in: window)))
            trackRelease()
        case .changed: if gripped == nil { follow(inHost(pan.location(in: window))) }
        case .ended:
            if gripped == nil {
                follow(inHost(pan.location(in: window)))
                drop()
            }
        case .cancelled, .failed: if gripped == nil { putBack() }
        default: break
        }
    }

    // MARK: The grip of a screen

    /// - Returns: whether it is carried now.
    func grip(_ screen: ScreenSplit.Screen, from start: CGPoint, to point: CGPoint) -> Bool {
        guard !busy, free, model?.bothShown == true else { return false }
        gripped = start
        lift(screen, from: start, to: point)
        return true
    }
    func moveGrip(to point: CGPoint) { if gripped != nil { follow(point) } }
    func dropGrip() { if gripped != nil { drop() } }
    func cancelGrip() { if gripped != nil { putBack() } }

    // MARK: On the way

    private func lift(_ screen: ScreenSplit.Screen, from home: CGPoint, to point: CGPoint) {
        run += 1; busy = true
        plan = nil; carry.point = home; carry.closes = false; carry.leads = nil
        Design.Motion.run(Design.Motion.lift) { carry.screen = screen }
        Haptics.lift()
        follow(point)
    }
    private func follow(_ point: CGPoint) {
        guard busy, !finishing, let screen = carry.screen, let model else { return }
        carry.point = point
        let next = model.screenPlan(for: screen, at: point, now: plan)
        // The stage may have changed meanwhile: a video that ended or came to rest, another finger.
        guard next != plan || (next != nil && (model.stage.preview.screens == nil || shownOn != model.stage.state)) else { return }
        let new = next != plan
        plan = next
        let closes = next == .away
        if carry.closes != closes { Design.Motion.run(Design.Motion.quick) { carry.closes = closes } }
        guard next != nil else { carry.leads = nil; model.stage.endPreview(); return }
        // The landing zone already has hysteresis. Even a quick drag must show the destination.
        show(new: new)
    }
    private func show(new: Bool) {
        guard busy, let screen = carry.screen, let plan, let shown = model?.show(screen, plan) else { return }
        shownOn = model?.stage.state
        carry.leads = shown.split == nil
        if new { Haptics.select() }
    }
    private func drop() {
        guard busy, !finishing else { return }
        guard let screen = carry.screen, let plan, allowed(screen), let model, model.arranged(screen, plan) != nil else { putBack(); return }
        Haptics.tap()
        Design.Motion.run(Design.Motion.lift) { carry.screen = nil; carry.closes = false }
        // First done, then no longer shown: there is no moment in which anything stands as before.
        if model.stage.preview.screens == nil { Design.Motion.run { model.stand(screen, plan) } } else { model.stand(screen, plan) }
        Design.Motion.run { model.stage.preview.endCarrying() }
        finish()
    }
    private func putBack() {
        guard busy, !finishing else { return }
        Design.Motion.run { model?.stage.preview.endCarrying() }
        let home = gripped ?? pan?.view?.window.flatMap { window in host.map { CGPoint(x: window.frame.midX - $0.frame.minX, y: window.frame.midY - $0.frame.minY) } }
        finish()
        carry.closes = false
        guard carry.screen != nil, let home else { carry.screen = nil; return }
        let token = run
        Design.Motion.run(Design.Motion.move) { carry.point = home } then: { [weak self] in
            // Another finger may have taken it up again on its way.
            guard let self, self.run == token else { return }
            self.carry.screen = nil
        }
    }
    /// After everything the same touch still does, and once the corners know what is on screen now.
    private func finish() {
        tracking?.cancel(); tracking = nil; finger = nil; finishing = true
        plan = nil; gripped = nil; shownOn = nil
        let token = run
        Task { [weak self] in
            guard let self, self.run == token else { return }
            self.finishing = false; self.busy = false; self.carry.leads = nil
        }
    }
}

/// The carried screen's sign, over everything the app draws. Where it goes is shown by the screens themselves and the stage.
struct CornerCarryLayer: View {
    let carry: CornerCarry
    var body: some View {
        GeometryReader { space in
            let origin = space.frame(in: .global).origin
            if let screen = carry.screen {
                IconLabel(symbol: carry.closes ? "xmark" : screen.symbol).contentTransition(.symbolEffect(.replace))
                    .floatingGlass(in: Circle()).scaleEffect(1.25).elevation(.lifted)
                    .overlay(alignment: .top) {
                        if carry.closes {
                            Text("Release to Close " + screen.title).font(.headline).lineLimit(1).fixedSize()
                                .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s).floatingGlass()
                                .offset(y: -64).arrives(y: 12, scale: 0.9)
                        }
                    }
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                    .position(x: carry.point.x - origin.x, y: carry.point.y - origin.y)
            }
        }
        .ignoresSafeArea()
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// At the top of each of two screens beside each other: carries it to the other side, or down to close it.
struct ScreenGrip: View {
    let screen: ScreenSplit.Screen
    static let height: CGFloat = 24
    @EnvironmentObject private var model: AppModel
    @State private var held = false
    @GestureState private var touched = false
    static let width: CGFloat = 100

    var body: some View {
        let corners = model.corners
        Capsule().fill(Color.secondary.opacity(held ? 0 : 0.55)).frame(width: 40, height: 5)
            .frame(width: Self.width, height: Self.height).contentShape(Rectangle())
            .hoverEffect(.highlight)
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global).updating($touched) { _, now, _ in now = true }.onChanged { value in
                // One that was taken away meanwhile stays away until the finger lifts.
                if held { corners.windows.carrier.moveGrip(to: value.location) } else { held = corners.windows.carrier.grip(screen, from: value.startLocation, to: value.location) }
            }.onEnded { value in
                if held { corners.windows.carrier.moveGrip(to: value.location); corners.windows.carrier.dropGrip() }
                held = false
            })
            // The finger was taken away without an end.
            .onChange(of: touched) { _, now in if !now, held { held = false; corners.windows.carrier.cancelGrip() } }
            .onDisappear { if held { held = false; corners.windows.carrier.cancelGrip() } }
            .accessibilityElement().accessibilityLabel("Move " + screen.title).accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Swap Sides") { if let split = model.beside { model.openBeside(screen, leading: split.leading != screen) } }
            .accessibilityAction(named: "Close") { model.endBeside(keeping: screen.other) }
            .accessibilityIdentifier("beside.grip." + screen.rawValue)
    }
}
