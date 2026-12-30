import SwiftUI

/// Tours wait until nothing moves before every tap: for them endless movement stands almost still.
enum EndlessMotion {
    #if DEBUG
    static let still = ProcessInfo.processInfo.arguments.contains("--still-ui")
    #else
    static let still = false
    #endif
}

/// One environmental gate shared by every repeating ornament. When disabled, use a stable, visible frame;
/// never leave an animation running more slowly (including in the simulator's still mode).
struct MotionActivity: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var scene
    @Environment(\.thumbnailPlaybackVisible) private var uncovered
    var allowsAnimation: Bool { !reduced && scene == .active && uncovered && !EndlessMotion.still }
}

/// For real activity, not decoration that can settle. The still branch does not create a TimelineView.
struct Ambient<Content: View>: View {
    private let active: Bool
    private let fps: Double
    private let content: (Double) -> Content
    private var activity = MotionActivity()
    @State private var shown = false
    init(active: Bool = true, fps: Double = 30, @ViewBuilder content: @escaping (Double) -> Content) {
        self.active = active; self.fps = fps.isFinite ? min(60, max(1, fps)) : 30; self.content = content
    }
    var body: some View {
        Group {
            if active && shown && activity.allowsAnimation {
                TimelineView(.animation(minimumInterval: 1 / fps)) { context in
                    content(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
                }
            } else { content(0) }
        }
        .onAppear { shown = true }.onDisappear { shown = false }
    }
}

/// The surface of a liquid that fills a shape up to `level`.
struct WaveShape: Shape {
    var level: Double
    var phase: Double
    var amplitude: CGFloat = 3
    var waves: Double = 1.5
    var animatableData: Double { get { level } set { level = newValue } }
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard level > 0.001 else { return path }
        let full = min(1, max(0, level)), surface = rect.maxY - rect.height * full
        let height: CGFloat = full > 0.98 ? 0 : min(amplitude, rect.height * 0.1)
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        for step in 0...28 {
            let part = Double(step) / 28
            path.addLine(to: CGPoint(x: rect.minX + rect.width * part, y: surface + height * CGFloat(sin(phase + part * .pi * 2 * waves))))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// A round glass that fills with liquid: how full something is, or how far. The surface moves while `moving`.
struct LiquidGauge<Middle: View>: View {
    private let level: Double
    private let tint: Color
    private let moving: Bool
    private let middle: Middle
    @State private var risen = false
    init(level: Double, tint: Color, moving: Bool = true, @ViewBuilder middle: () -> Middle) {
        self.level = level.isFinite ? min(1, max(0, level)) : 0; self.tint = tint; self.moving = moving; self.middle = middle()
    }
    var body: some View {
        let shown = risen ? level : 0
        ZStack {
            Circle().fill(tint.opacity(0.12))
            Ambient(active: moving && level > 0.01 && level < 0.99, fps: 24) { time in
                ZStack {
                    WaveShape(level: shown, phase: time * 1.7 + 2, amplitude: 4, waves: 1.1).fill(tint.opacity(0.35))
                    WaveShape(level: shown, phase: time * 2.4, amplitude: 3.5)
                        .fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.18), tint], startPoint: .top, endPoint: .bottom))
                }
            }
            .clipShape(Circle()).padding(4)
            Circle().strokeBorder(tint.opacity(0.45), lineWidth: 1.5)
            middle
        }
        .motion(Design.Motion.fill, value: shown)
        .onAppear { risen = true }
    }
}

/// Dots on their way from one side to the other: something is being moved, read or sent.
struct FlowDots: View {
    var active = true
    var tint = Design.accent
    var count = 5
    var body: some View {
        Ambient(active: active) { time in
            Canvas { context, size in
                let radius = min(size.height / 2, 3)
                for index in 0..<count {
                    let part = (time * 0.55 + Double(index) / Double(count)).truncatingRemainder(dividingBy: 1)
                    let fade = active ? sin(part * .pi) : 0.35
                    let place = CGRect(x: (size.width - radius * 2) * part, y: size.height / 2 - radius, width: radius * 2, height: radius * 2)
                    context.fill(Path(ellipseIn: place), with: .color(tint.opacity(fade)))
                }
            }
        }
        .frame(height: 8)
        .flipsForRightToLeftLayoutDirection(true)
        .accessibilityHidden(true)
    }
}

/// Rings that travel outward from the middle while something is looked for or waited for.
struct Ripples: View {
    var active = true
    var tint = Design.accent
    var rings = 3
    var body: some View {
        Ambient(active: active, fps: 24) { time in
            Canvas { context, size in
                let largest = min(size.width, size.height) / 2, centre = CGPoint(x: size.width / 2, y: size.height / 2)
                for ring in 0..<rings {
                    let still = (Double(ring) + 0.6) / Double(rings + 1)
                    let part = active ? (time * 0.32 + Double(ring) / Double(rings)).truncatingRemainder(dividingBy: 1) : still
                    let radius = largest * CGFloat(0.42 + 0.58 * part)
                    let circle = Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
                    context.stroke(circle, with: .color(tint.opacity(0.42 * (1 - part))), lineWidth: 1.5)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: Light, refusal

private struct Shimmer: ViewModifier {
    let on: Bool
    let radius: CGFloat
    private var activity = MotionActivity()
    func body(content: Content) -> some View {
        content.overlay {
            if on, activity.allowsAnimation { LightBand().clipShape(.rounded(radius)).transition(.opacity) }
        }
        .motion(Design.Motion.fade, value: on)
    }
}
private struct LightBand: View {
    var body: some View {
        GeometryReader { space in
            let width = space.size.width
            LinearGradient(colors: [.white.opacity(0), .white.opacity(0.22), .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(width: width * 0.5)
                .phaseAnimator([false, true]) { band, across in
                    band.offset(x: across ? width * 1.1 : -width * 0.6)
                } animation: { across in across ? .easeInOut(duration: 1.7).delay(0.35) : .linear(duration: 0.01) }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
private struct Shake: ViewModifier {
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let reach: CGFloat = reduceMotion ? 0 : 1
        content.keyframeAnimator(initialValue: CGFloat(0), trigger: trigger) { view, x in view.offset(x: x * reach) } keyframes: { _ in
            KeyframeTrack {
                LinearKeyframe(CGFloat(9), duration: 0.06)
                LinearKeyframe(CGFloat(-8), duration: 0.09)
                LinearKeyframe(CGFloat(6), duration: 0.08)
                LinearKeyframe(CGFloat(-3), duration: 0.07)
                SpringKeyframe(CGFloat(0), duration: 0.2)
            }
        }
    }
}
extension View {
    /// Light passes over the view while something works on it.
    func shimmer(_ on: Bool = true, radius: CGFloat = Design.Radius.card) -> some View { modifier(Shimmer(on: on, radius: radius)) }
    /// A short "no" each time `trigger` changes.
    func shake(_ trigger: Int) -> some View { modifier(Shake(trigger: trigger)) }
}
