import SwiftUI

/// Nothing here yet, with what to do about it. Offer at most one `primaryAction()`.
struct EmptyState<Actions: View>: View {
    private let title: String
    private let symbol: String
    private let message: String?
    private let actions: Actions

    init(_ title: String, symbol: String, message: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title; self.symbol = symbol; self.message = message; self.actions = actions()
    }
    var body: some View {
        ContentUnavailableView {
            Label { Text(title) } icon: { Image(systemName: symbol).symbolRenderingMode(.hierarchical).foregroundStyle(Design.accent) }
        } description: {
            if let message { Text(message) }
        } actions: { actions }
        .entrance()
    }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: String, symbol: String, message: String? = nil) { self.init(title, symbol: symbol, message: message) { EmptyView() } }
}

/// A search that found nothing.
struct NoResults: View {
    let query: String
    var body: some View { ContentUnavailableView.search(text: query).entrance() }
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
    var body: some View {
        ContentUnavailableView {
            Label { Text(title) } icon: { Image(systemName: symbol).symbolRenderingMode(.hierarchical).foregroundStyle(Design.warning) }
        } description: { Text(message) } actions: {
            if let retry { Button("Try Again", systemImage: "arrow.clockwise", action: retry).secondaryAction() }
        }
        .entrance()
    }
}

/// A wait. Shows after a moment, so quick loads never flash a spinner.
struct LoadingState: View {
    private let text: String?
    @State private var shown = false
    init(_ text: String? = nil) { self.text = text }
    var body: some View {
        VStack(spacing: Design.Space.m) {
            ProgressRing(size: 34)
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
                    guard !reduceMotion else { return }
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
