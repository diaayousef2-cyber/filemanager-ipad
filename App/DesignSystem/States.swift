import SwiftUI

/// The picture of a state: the subject on its plate, sheets drifting around it and rings going out. It says
/// "nothing here" or "this failed" without a word, and moves only while it is on screen.
struct StatePicture: View {
    enum Mood { case empty, searching, failed, done }
    let symbol: String
    var tint = Design.accent
    var mood = Mood.empty
    @ScaledMetric(relativeTo: .title) private var side: CGFloat = 84
    @State private var landed = false
    var body: some View {
        ZStack {
            Ripples(active: mood != .done, tint: tint)
            Ambient(active: mood != .done) { time in
                ZStack {
                    sheet(0, time, x: -0.86, y: -0.42, turn: -14, size: 0.42)
                    sheet(1, time, x: 0.88, y: -0.30, turn: 12, size: 0.36)
                    sheet(2, time, x: 0.66, y: 0.56, turn: -8, size: 0.28)
                    plate.offset(y: sin(time * 1.3) * 3)
                }
            }
        }
        .frame(width: side * 2.6, height: side * 2.1)
        .accessibilityHidden(true)
        .onAppear { withAnimation(Design.Motion.resolved(Design.Motion.pop)) { landed = true } }
    }
    private var plate: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.42, weight: .semibold)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .symbolEffect(.bounce, value: landed)
            .frame(width: side, height: side)
            .background { StatePlate(tint: tint, radius: side * 0.3) }
            .elevation(.floating)
            .scaleEffect(landed ? 1 : 0.8)
    }
    private func sheet(_ index: Int, _ time: Double, x: CGFloat, y: CGFloat, turn: Double, size: CGFloat) -> some View {
        let own = Double(index) * 2.1, spread: CGFloat = landed ? 1 : 0.4
        let shape = RoundedRectangle(cornerRadius: side * size * 0.24, style: .continuous)
        let drift = CGFloat(sin(time * 1.05 + own)) * 5
        return shape.fill(tint.opacity(0.13))
            .overlay { shape.strokeBorder(tint.opacity(0.28), lineWidth: 1) }
            .frame(width: side * size, height: side * size * 1.2)
            .rotationEffect(.degrees(turn + sin(time * 0.8 + own) * 5))
            .offset(x: side * x * spread, y: side * y * spread + drift)
    }
}
private struct StatePlate: View {
    let tint: Color
    let radius: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape.fill(Design.panel)
            shape.fill(LinearGradient(colors: [tint.opacity(0.32), tint.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.strokeBorder(tint.opacity(0.3), lineWidth: 1)
        }
    }
}

/// The layout every state shares: picture, title, message, what can be done. Without the picture where it does not fit.
private struct StateLayout<Actions: View>: View {
    let title: String
    let symbol: String
    var message: String?
    let tint: Color
    let mood: StatePicture.Mood
    let actions: Actions
    var body: some View {
        ViewThatFits(in: .vertical) {
            column(picture: true)
            column(picture: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func column(picture: Bool) -> some View {
        VStack(spacing: Design.Space.m) {
            if picture { StatePicture(symbol: symbol, tint: tint, mood: mood) }
            VStack(spacing: Design.Space.xs) {
                Text(title).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader).entrance(1)
                if let message { Text(message).font(.subheadline).foregroundStyle(.secondary).entrance(2) }
            }
            // Its own height, whatever the list or panel around it offers.
            actions.fixedSize(horizontal: false, vertical: true).padding(.top, Design.Space.xs).entrance(3)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420).padding(Design.Space.l)
    }
}

/// Nothing here yet, with what to do about it. Offer at most one `primaryAction()`.
struct EmptyState<Actions: View>: View {
    private let title: String
    private let symbol: String
    private let message: String?
    private let tint: Color?
    private let actions: Actions

    init(_ title: String, symbol: String, message: String? = nil, tint: Color? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title; self.symbol = symbol; self.message = message; self.tint = tint; self.actions = actions()
    }
    var body: some View { StateLayout(title: title, symbol: symbol, message: message, tint: tint ?? Design.accent, mood: .empty, actions: actions) }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: String, symbol: String, message: String? = nil, tint: Color? = nil) { self.init(title, symbol: symbol, message: message, tint: tint) { EmptyView() } }
}

/// A search that found nothing.
struct NoResults: View {
    let query: String
    var body: some View {
        StateLayout(title: query.isEmpty ? "No Results" : "No Results for “" + query + "”", symbol: "magnifyingglass", message: "Check the spelling or try another word.",
                    tint: Design.Topic.calm.color, mood: .searching, actions: EmptyView())
    }
}

/// Something could not be loaded: what happened, and Try Again when that can help.
struct FailureState: View {
    private let title: String
    private let message: String
    private let symbol: String
    private let retry: (() -> Void)?
    init(_ title: String, message: String, symbol: String = "exclamationmark.triangle", retry: (() -> Void)? = nil) {
        self.title = title; self.message = message; self.symbol = symbol; self.retry = retry
    }
    var body: some View { StateLayout(title: title, symbol: symbol, message: message, tint: Design.warning, mood: .failed, actions: again) }
    @ViewBuilder private var again: some View {
        if let retry { Button("Try Again", systemImage: "arrow.clockwise", action: retry).secondaryAction() }
    }
}

/// A wait. Shows after a moment, so quick loads never flash a spinner.
struct LoadingState: View {
    private let text: String?
    @State private var shown = false
    init(_ text: String? = nil) { self.text = text }
    var body: some View {
        VStack(spacing: Design.Space.m) {
            ZStack { Ripples().frame(width: 92, height: 92); ProgressRing(size: 34) }
            if let text { Text(text).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(shown ? 1 : 0)
        .task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            withAnimation(Design.Motion.fade) { shown = true }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(text ?? "Loading")
    }
}

/// Stand-in content while the real rows load: grey shapes with a slow sweep of light.
private struct Skeleton: ViewModifier {
    let active: Bool
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if active {
            content.redacted(reason: .placeholder).disabled(true)
                .mask {
                    LinearGradient(colors: [.black.opacity(0.45), .black, .black.opacity(0.45)],
                                   startPoint: UnitPoint(x: sweep ? 1 : -1, y: 0.5), endPoint: UnitPoint(x: sweep ? 2 : 0, y: 0.5))
                }
                .onAppear {
                    guard !reduceMotion, !EndlessMotion.still else { return }
                    withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) { sweep = true }
                }
                .accessibilityElement(children: .ignore).accessibilityLabel("Loading")
                .transition(.opacity)
        } else {
            content.transition(.opacity)
        }
    }
}

extension View {
    /// Shows this view as a placeholder of itself while `active`. Give it sample content of the usual length.
    func skeleton(_ active: Bool = true) -> some View { modifier(Skeleton(active: active)) }
}
