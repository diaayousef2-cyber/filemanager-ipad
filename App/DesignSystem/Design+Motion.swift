import SwiftUI

extension Design {
    /// One vocabulary of movement. Everything that moves picks by what happens, not by taste:
    /// nothing in a feature sets its own duration or curve. Under Reduce Motion all become `fade`.
    enum Motion {
        /// A spring's two numbers, so SwiftUI, `UIViewPropertyAnimator` and display-link code run the same motion.
        struct Curve: Sendable, Equatable {
            let duration: Double, bounce: Double
            /// A control answers: pressed, selected, shown or hidden in place.
            static let quick = Curve(duration: 0.26, bounce: 0.1)
            /// Things change place or size: tabs, panes, bars, panels, rows.
            static let move = Curve(duration: 0.38, bounce: 0.12)
            /// Something is picked up or let go by a finger.
            static let lift = Curve(duration: 0.36, bounce: 0.22)
            /// A page grows out of its card or shrinks into it.
            static let zoom = Curve(duration: 0.46, bounce: 0.1)
            /// A drag ends and the rest of the way is covered: no overshoot.
            static let settle = Curve(duration: 0.4, bounce: 0)
            /// A small reward: a check mark lands, a badge appears.
            static let pop = Curve(duration: 0.42, bounce: 0.38)

            var animation: Animation { .spring(duration: duration, bounce: bounce) }
            var spring: Spring { Spring(duration: duration, bounce: bounce) }
            /// Continues a gesture. `velocity` is relative: how many times the remaining distance per second
            /// (`Motion.relative(_:over:)`).
            func animation(velocity: CGFloat) -> Animation {
                .interpolatingSpring(duration: duration, bounce: bounce, initialVelocity: Double(velocity))
            }
        }
        static let quick = Curve.quick.animation
        static let move = Curve.move.animation
        static let lift = Curve.lift.animation
        static let zoom = Curve.zoom.animation
        static let settle = Curve.settle.animation
        static let pop = Curve.pop.animation
        /// Follows a finger closely without jitter.
        static let track = Animation.interactiveSpring(duration: 0.14)
        /// A bar or ring reaches its next value.
        static let progress = Animation.smooth(duration: 0.5)
        /// Something large and slow: a level rises, a chart grows out of nothing.
        static let fill = Animation.spring(duration: 0.9, bounce: 0.08)
        /// A picture that drifts a little and then comes to rest by itself: alive when it arrives, no work afterwards.
        static let drift = Animation.easeOut(duration: 16)
        /// Content gives way to other content without moving.
        static let fade = Animation.easeOut(duration: fadeDuration)
        static let fadeDuration = 0.18
        /// Between two things that come in one after another.
        static let step = 0.035

        @MainActor static func resolved(_ animation: Animation) -> Animation { UIAccessibility.isReduceMotionEnabled ? fade : animation }
        @MainActor static func run(_ animation: Animation = move, _ changes: () -> Void) { withAnimation(resolved(animation), changes) }
        @MainActor static func run(_ animation: Animation = move, _ changes: () -> Void, then finished: @escaping () -> Void) {
            withAnimation(resolved(animation), completionCriteria: .logicallyComplete, changes, completion: finished)
        }
        /// Finishes a drag: runs `changes` with the finger's speed (points per second) over what is left.
        @MainActor static func release(_ curve: Curve = .settle, velocity: CGFloat, distance: CGFloat, _ changes: () -> Void, then finished: @escaping () -> Void = {}) {
            run(curve.animation(velocity: relative(velocity, over: distance)), changes, then: finished)
        }

        // MARK: Gesture arithmetic

        /// A speed in points per second as a multiple of the distance left, limited so a wild flick cannot overshoot.
        static func relative(_ velocity: CGFloat, over distance: CGFloat) -> CGFloat {
            abs(distance) > 1 ? min(30, max(-30, velocity / distance)) : 0
        }
        /// Where a flick would come to rest, for choosing what a release snaps to.
        static func projected(_ position: CGFloat, velocity: CGFloat) -> CGFloat { position + velocity * 0.22 }
        /// How far something follows a finger past its end: less and less, never more than `limit`.
        static func resisted(_ overshoot: CGFloat, limit: CGFloat = 64) -> CGFloat {
            let pulled = limit * (1 - 1 / (abs(overshoot) / 150 + 1))
            return overshoot < 0 ? -pulled : pulled
        }
    }
}

// MARK: SwiftUI

private struct MotionModifier<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View { content.animation(reduceMotion ? Design.Motion.fade : animation, value: value) }
}

/// Slides in from an edge and fades. SwiftUI replaces it with a plain fade under Reduce Motion
/// (`hasMotion`, on by default).
private struct Arrival: Transition {
    var offset = CGSize.zero
    var scale: CGFloat = 1
    var anchor = UnitPoint.center
    func body(content: Content, phase: TransitionPhase) -> some View {
        let away = !phase.isIdentity
        content.scaleEffect(away ? scale : 1, anchor: anchor).offset(away ? offset : .zero).opacity(phase.isIdentity ? 1 : 0)
            .allowsHitTesting(phase != .didDisappear)
    }
}

/// What leaves takes no touches on its way out: a quick finger already means what comes back from under it.
private struct LetsGo: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View { content.allowsHitTesting(phase != .didDisappear) }
}
extension AnyTransition {
    /// For whatever covers others and has a transition of its own: `.transition(.opacity.combined(with: .letsGo))`.
    static var letsGo: AnyTransition { AnyTransition(LetsGo()) }
}

/// Comes in once, `index` steps after the first thing on the screen.
private struct Entrance: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 14)
            .scaleEffect(shown || reduceMotion ? 1 : 0.97)
            .onAppear {
                guard !shown else { return }
                let delay = Double(min(max(0, index), 12)) * Design.Motion.step
                withAnimation((reduceMotion ? Design.Motion.fade : Design.Motion.move).delay(reduceMotion ? 0 : delay)) { shown = true }
            }
    }
}

extension View {
    /// Animates changes of `value` with one of the shared motions.
    func motion<Value: Equatable>(_ animation: Animation = Design.Motion.move, value: Value) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }
    /// How something appears and disappears: a small distance, a small scale, and a fade. Leaving, it takes no touches.
    func arrives(x: CGFloat = 0, y: CGFloat = 0, scale: CGFloat = 1, anchor: UnitPoint = .center) -> some View {
        transition(Arrival(offset: CGSize(width: x, height: y), scale: scale, anchor: anchor))
    }
    /// One screen gives way to another in the same place. Brings its own animation, so nothing else that
    /// changes at that moment is animated with it.
    func screenChange(scale: CGFloat = 0.96, y: CGFloat = 0, anchor: UnitPoint = .center) -> some View {
        transition(AnyTransition(Arrival(offset: CGSize(width: 0, height: y), scale: scale, anchor: anchor)).animation(Design.Motion.zoom))
    }
    /// Places something at a point of a space, growing out of `source` there. (An offset would not do:
    /// it moves what is drawn, not the frame a transition scales around.)
    func grows(at place: CGPoint, from source: CGPoint, in space: CGSize, scale: CGFloat = 0.8) -> some View {
        padding(.leading, max(0, place.x)).padding(.top, max(0, place.y))
            .frame(width: space.width, height: space.height, alignment: .topLeading)
            .arrives(scale: scale, anchor: UnitPoint(x: source.x / max(1, space.width), y: source.y / max(1, space.height)))
    }
    /// The parts of a small, fixed screen come in one after another as it opens. Not for lists that scroll.
    func entrance(_ index: Int = 0) -> some View { modifier(Entrance(index: index)) }

    /// What a pushed screen, sheet or cover grows out of. Pair with `zooms(from:in:)` on the destination.
    func zoomSource(_ id: some Hashable, in space: Namespace.ID, radius: CGFloat = Design.Radius.tile) -> some View {
        matchedTransitionSource(id: id, in: space) { source in source.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous)) }
    }
    /// This destination grows out of its source and can be pinched or dragged back into it.
    func zooms(from id: some Hashable, in space: Namespace.ID) -> some View {
        navigationTransition(.zoom(sourceID: id, in: space))
    }
}
