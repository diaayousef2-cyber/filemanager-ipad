import SwiftUI

/// The picture of a state: the subject on its plate, sheets around it and rings behind. It says "nothing here" or
/// "this failed" without a word. It unfolds as it appears and then stands still: nothing is going on.
struct StatePicture: View {
    let symbol: String
    var tint = Design.accent
    @ScaledMetric(relativeTo: .title) private var scaled: CGFloat = 84
    private var side: CGFloat { min(scaled, 96) }
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var spread: Bool { reduceMotion || landed }
    var body: some View {
        ZStack {
            Ripples(active: false, tint: tint).scaleEffect(spread ? 1 : 0.6).opacity(landed ? 1 : 0)
                .animation(Design.Motion.resolved(Design.Motion.settle), value: landed)
            sheet(x: -0.86, y: -0.42, turn: -14, size: 0.42)
            sheet(x: 0.88, y: -0.30, turn: 12, size: 0.36, after: 0.06)
            sheet(x: 0.66, y: 0.56, turn: -8, size: 0.28, after: 0.12)
            plate
        }
        .frame(width: side * 2.6, height: side * 2.1)
        .accessibilityHidden(true)
        .onAppear { withAnimation(Design.Motion.resolved(Design.Motion.pop)) { landed = true } }
    }
    private var plate: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.42, weight: .semibold)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .symbolEffect(.bounce, value: reduceMotion ? false : landed)
            .frame(width: side, height: side)
            .background { StatePlate(tint: tint, radius: side * 0.3) }
            .elevation(.floating)
            .scaleEffect(spread ? 1 : 0.8)
    }
    private func sheet(x: CGFloat, y: CGFloat, turn: Double, size: CGFloat, after delay: Double = 0) -> some View {
        let amount: CGFloat = spread ? 1 : 0.3
        let shape = RoundedRectangle(cornerRadius: side * size * 0.24, style: .continuous)
        return shape.fill(tint.opacity(0.13))
            .overlay { shape.strokeBorder(tint.opacity(0.28), lineWidth: 1) }
            .frame(width: side * size, height: side * size * 1.2)
            .rotationEffect(.degrees(spread ? turn : 0))
            .offset(x: side * x * amount, y: side * y * amount)
            .animation(reduceMotion ? Design.Motion.fade : Design.Motion.pop.delay(delay), value: landed)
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
    let actions: Actions
    /// Some empty states sit above a keyboard rather than in a scrolling list.
    /// Their action still needs a visible home when even the text-only column won't fit.
    var keepsActionsVisible = false
    var body: some View {
        Group {
            if keepsActionsVisible {
                ViewThatFits(in: .vertical) {
                    column(picture: true).fixedSize(horizontal: false, vertical: true)
                    column(picture: false).fixedSize(horizontal: false, vertical: true)
                    shortColumn
                }
            } else {
                ViewThatFits(in: .vertical) {
                    column(picture: true)
                    column(picture: false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var shortColumn: some View {
        VStack(spacing: Design.Space.xs) {
            ScrollView { words.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity) }
                .scrollBounceBehavior(.basedOnSize)
            // Over a keyboard the button must fit whole: one line, and no larger than leaves the words some room.
            actionRow.lineLimit(1).minimumScaleFactor(0.6).dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.xs)
    }
    private func column(picture: Bool) -> some View {
        VStack(spacing: Design.Space.m) {
            if picture { StatePicture(symbol: symbol, tint: tint) }
            words
            actionRow
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420).padding(Design.Space.l)
    }
    private var words: some View {
        VStack(spacing: Design.Space.xs) {
            Text(title).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader).entrance(1)
            if let message { Text(message).font(.subheadline).foregroundStyle(.secondary).entrance(2) }
        }
    }
    private var actionRow: some View {
        actions.fixedSize(horizontal: false, vertical: true).padding(.top, Design.Space.xs).entrance(3)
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
    var body: some View { StateLayout(title: title, symbol: symbol, message: message, tint: tint ?? Design.accent, actions: actions) }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: String, symbol: String, message: String? = nil, tint: Color? = nil) { self.init(title, symbol: symbol, message: message, tint: tint) { EmptyView() } }
}

/// A search that found nothing.
struct NoResults<Actions: View>: View {
    let query: String
    private let actions: Actions
    private let keepsActionsVisible: Bool
    init(query: String, @ViewBuilder actions: () -> Actions) {
        self.query = query; self.actions = actions(); keepsActionsVisible = true
    }
    init(query: String) where Actions == EmptyView {
        self.query = query; actions = EmptyView(); keepsActionsVisible = false
    }
    var body: some View {
        // The full query remains in its field. Don't lay out a whole pasted document as a heading.
        let start = query.prefix(120), excerpt = String(start) + (start.endIndex == query.endIndex ? "" : "…")
        StateLayout(title: query.isEmpty ? "No Results" : "No Results for “" + excerpt + "”", symbol: "magnifyingglass", message: "Check the spelling or try another word.",
                    tint: Design.Topic.calm.color, actions: actions, keepsActionsVisible: keepsActionsVisible)
    }
}

/// Something could not be loaded: what happened, and Try Again when that can help.
struct FailureState: View {
    private let title: String
    private let message: String
    private let symbol: String
    private let retry: (() -> Void)?
    private let file: OpenFile?, player: UUID?
    /// - Parameter file: offered to be opened as something else.
    init(_ title: String, message: String, symbol: String = "exclamationmark.triangle", file: OpenFile? = nil, player: UUID? = nil, retry: (() -> Void)? = nil) {
        self.title = title; self.message = message; self.symbol = symbol; self.file = file; self.player = player; self.retry = retry
    }
    var body: some View { StateLayout(title: title, symbol: symbol, message: message, tint: Design.warning, actions: again) }
    @ViewBuilder private var again: some View {
        HStack(spacing: Design.Space.m) {
            if let retry { Button("Try Again", systemImage: "arrow.clockwise", action: retry).secondaryAction() }
            if let file { OpenWithMenu(file: file, player: player).secondaryAction() }
        }
    }
}

/// A wait. Shows after a moment, so quick loads never flash a spinner.
struct LoadingState: View {
    private let text: String?
    @State private var shown = false
    init(_ text: String? = nil) { self.text = text }
    var body: some View {
        VStack(spacing: Design.Space.m) {
            // Do not mount spinning views during the delay. One moving indicator per real wait.
            ZStack { if shown { Ripples(active: false); ProgressRing(size: 34) } }.frame(width: 92, height: 92)
            if let text { Text(text).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(shown ? 1 : 0)
        .task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            withAnimation(Design.Motion.fade) { shown = true }
        }
        .onDisappear { shown = false }
        .accessibilityElement(children: .ignore).accessibilityLabel(text ?? "Loading").accessibilityHidden(!shown)
    }
}

/// A wait inside a list or form: a small ring and what is being done.
struct LoadingRow: View {
    private let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(spacing: Design.Space.m) {
            ProgressRing(size: 20)
            Text(text).font(Design.Typography.detail).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: Design.Size.touch, alignment: .leading)
        .accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}

/// Stand-in content while the real rows load: grey shapes with a slow sweep of light.
private struct Skeleton: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.redacted(reason: .placeholder).disabled(true)
                .shimmer()
                .accessibilityElement(children: .ignore).accessibilityLabel("Loading")
                .transition(.opacity)
        } else { content.transition(.opacity) }
    }
}

extension View {
    /// Shows this view as a placeholder of itself while `active`. Give it sample content of the usual length.
    func skeleton(_ active: Bool = true) -> some View { modifier(Skeleton(active: active)) }
}
