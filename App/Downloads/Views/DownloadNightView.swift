import SwiftUI
import UIKit
import FileManagerCore

/// A dark screen that shows how far the downloads are while the iPad lies beside the bed: brightness low, few
/// pixels lit, and moving a little so nothing burns in. A tap ends it. Shows no names.
struct DownloadNightView: View {
    let center: DownloadCenter
    @Environment(\.privateRealm) private var privately
    @State private var place = 0
    @State private var hint = true
    @State private var before: CGFloat?
    @State private var screen: UIScreen?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let summary = center.summary(privately: privately)
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: Design.Space.l) {
                if summary.count == 0 {
                    Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(.white.opacity(0.5))
                    Text(summary.problems > 0 ? Format.count(summary.problems, "download") + " stopped" : "All done").font(.title3)
                } else {
                    ProgressRing(value: summary.fraction, tone: .paused, size: 150)
                        .overlay { RollingText(summary.fraction.map(Format.percent) ?? "", value: summary.fraction ?? 0).font(.title.weight(.semibold)).foregroundStyle(.white.opacity(0.75)) }
                    RollingText(line(summary), value: summary.speed).font(.headline)
                    TimelineView(.everyMinute) { moment in Text(moment.date, style: .time).font(.title3) }
                }
                if hint { Text("Tap to return").font(.footnote).foregroundStyle(.white.opacity(0.35)).transition(.opacity) }
            }
            .foregroundStyle(.white.opacity(0.55))
            .offset(offset)
            .motion(Design.Motion.fade, value: place)
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .statusBarHidden().persistentSystemOverlays(.hidden)
        .hidesCorners()
        .background(ScreenReader { if screen == nil { screen = $0; dim() } })
        .task {
            var minutes = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(minutes == 0 ? 8 : 60)) } catch { return }
                Design.Motion.run(Design.Motion.fade) { hint = false }
                minutes += 1; place += 1
            }
        }
        .onChange(of: phase) { _, now in if now == .active { dim() } else { restore() } }
        .onDisappear(perform: restore)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton).accessibilityHint("Returns to the downloads")
        .accessibilityAction { dismiss() }
    }

    private var offset: CGSize {
        let steps: [(CGFloat, CGFloat)] = [(0, 0), (60, -40), (-50, 50), (30, 70), (-70, -60), (80, 20), (-20, -80)]
        let step = steps[place % steps.count]
        return CGSize(width: step.0, height: step.1)
    }
    private func line(_ summary: DownloadSummary) -> String {
        var parts = [Format.count(summary.count, "download")]
        if summary.speed > 0 { parts.append(Format.rate(summary.speed)) }
        if let left = summary.remaining { parts.append(Format.interval(left) + "\u{00A0}left") }
        return parts.joined(separator: " · ")
    }
    private func dim() {
        guard let screen, before == nil else { return }
        before = screen.brightness; screen.brightness = min(screen.brightness, 0.04)
    }
    private func restore() {
        guard let screen, let value = before else { return }
        screen.brightness = value; before = nil
    }
}

/// The screen a view is on.
private struct ScreenReader: UIViewRepresentable {
    let found: (UIScreen) -> Void
    final class Probe: UIView {
        var found: ((UIScreen) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let screen = window?.windowScene?.screen else { return }
            DispatchQueue.main.async { [found] in found?(screen) }
        }
    }
    func makeUIView(context: Context) -> Probe { let view = Probe(); view.found = found; view.isUserInteractionEnabled = false; return view }
    func updateUIView(_ view: Probe, context: Context) {}
}
