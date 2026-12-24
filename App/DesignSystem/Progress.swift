import SwiftUI

/// What a progress view says besides how far it is.
enum ProgressTone {
    case running, paused, failed, done
    var color: Color {
        switch self { case .running: Design.accent; case .paused: .secondary; case .failed: Design.warning; case .done: Design.success }
    }
}

/// A round progress view: a turning arc while the amount is unknown (`nil`), a filling ring when it is
/// known, a check mark when done. `symbol` shows in the middle.
struct ProgressRing: View {
    var value: Double?
    var tone = ProgressTone.running
    var size: CGFloat = 28
    var symbol: String? = nil
    @State private var turning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let line = max(2.5, size * 0.1)
        ZStack {
            Circle().stroke(Design.fill, lineWidth: line)
            if tone == .done {
                Circle().fill(tone.color).arrives(scale: 0.6)
                Image(systemName: "checkmark").font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(Design.onAccent).arrives(scale: 0.4)
            } else if let value {
                Circle().trim(from: 0, to: max(0.004, min(1, value)))
                    .stroke(tone.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                Circle().trim(from: 0, to: 0.28)
                    .stroke(tone.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(turning ? 270 : -90))
                    .onAppear { if !EndlessMotion.still { withAnimation(.linear(duration: reduceMotion ? 2.4 : 0.9).repeatForever(autoreverses: false)) { turning = true } } }
                    .onDisappear { turning = false }
            }
            if let symbol, tone != .done {
                Image(systemName: symbol).font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(tone.color)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .frame(width: size, height: size)
        .motion(Design.Motion.progress, value: value)
        .motion(Design.Motion.pop, value: tone)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue(value.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? (tone == .done ? "Done" : "In progress"))
    }
}

/// A thin progress line for rows and page tops. `nil` slides while the amount is unknown.
struct ProgressLine: View {
    var value: Double?
    var tone = ProgressTone.running
    var height: CGFloat = 6
    @State private var sliding = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { bounds in
            let width = bounds.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Design.fill)
                if let value {
                    Capsule().fill(LinearGradient(colors: [tone.color.mix(with: .white, by: 0.22), tone.color], startPoint: .leading, endPoint: .trailing))
                        .shimmer(tone == .running && value < 1, radius: height / 2)
                        .frame(width: max(height, min(1, max(0, value)) * width))
                } else {
                    Capsule().fill(tone.color.opacity(reduceMotion ? 0.4 : 1)).frame(width: reduceMotion ? width : width * 0.3)
                        .offset(x: reduceMotion ? 0 : (sliding ? width : -width * 0.3))
                        .onAppear {
                            guard !reduceMotion, !EndlessMotion.still else { return }
                            withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false)) { sliding = true }
                        }
                        .onDisappear { sliding = false }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .motion(Design.Motion.progress, value: value)
        .motion(Design.Motion.fade, value: tone)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue(value.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "In progress")
    }
}

/// "12.4 MB of 80 MB · 5.1 MB/s · 13 s left", with digits that roll. Leave out what is not known.
struct TransferReadout: View {
    var done: Int64
    var total: Int64? = nil
    /// Bytes per second, already smoothed by whoever measures it.
    var speed: Double? = nil
    var remaining: TimeInterval? = nil
    var body: some View {
        RollingText(text, value: Double(done)).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
    }
    private var text: String {
        var parts = [total.map { $0 > 0 ? Format.bytes(done) + " of " + Format.bytes($0) : Format.bytes(done) } ?? Format.bytes(done)]
        if let speed, speed > 0 { parts.append(Format.rate(speed)) }
        if let remaining, remaining.isFinite, remaining > 0 { parts.append(Format.interval(remaining) + " left") }
        return parts.joined(separator: " · ")
    }
}
