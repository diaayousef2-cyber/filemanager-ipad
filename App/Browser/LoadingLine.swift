import SwiftUI
import FileManagerCore

/// How far a page has loaded: a thin line that begins at once, only ever grows, runs to its end when the page is there and
/// fades. The one sign of loading, and the only view that follows the progress.
struct LoadingLine: View {
    let page: BrowserPageState
    @State private var line = LoadingProgress()
    @State private var ending: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Rectangle().fill(Design.accent)
            .scaleEffect(x: line.value, anchor: .leading)
            .frame(height: 2)
            .opacity(line.shown ? 1 : 0)
            .flipsForRightToLeftLayoutDirection(true)
            .allowsHitTesting(false).accessibilityHidden(true)
            .onChange(of: page.loading, initial: true) { _, now in if now { begin() } else { finish() } }
            // The next page of a tab that was still loading: a new line from the start.
            .onChange(of: page.generation) { _, _ in if page.loading, line.value > 0.5, page.progress < 0.5 { begin() } }
            .onChange(of: page.progress) { _, now in
                var next = line
                guard next.advance(to: now) else { return }
                grow(0.25) { line = next }
            }
            .onDisappear { ending?.cancel() }
    }
    private func begin() {
        ending?.cancel()
        var plain = Transaction(); plain.disablesAnimations = true
        withTransaction(plain) { line.begin() }
        var next = line
        if next.advance(to: max(0.1, page.progress)) { grow(0.35) { line = next } }
    }
    private func finish() {
        guard line.shown else { return }
        ending?.cancel()
        grow(0.18) { line.finish() }
        ending = Task {
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            Design.Motion.run(Design.Motion.fade) { line.hide() }
        }
    }
    /// Evenly, so that steps that follow each other closely run into one movement. Without easing under Reduce Motion.
    private func grow(_ seconds: Double, _ change: () -> Void) { withAnimation(reduceMotion ? .linear(duration: 0.1) : .smooth(duration: seconds), change) }
}
