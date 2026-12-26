import SwiftUI

/// What a progress view says besides how far it is.
enum ProgressTone {
    case running, paused, failed, done
    var color: Color {
        switch self { case .running: Design.accent; case .paused: .secondary; case .failed: Design.warning; case .done: Design.success }
    }
    func fraction(_ value: Double?) -> Double? {
        if self == .done { return 1 }
        guard let value, value.isFinite else { return nil }
        return min(1, max(0, value))
    }
    func spoken(_ value: Double?) -> String {
        let percent = fraction(value)?.formatted(.percent.precision(.fractionLength(0)))
        switch self {
        case .done: return "Done"
        case .running: return percent ?? "In progress"
        case .paused: return percent.map { "Paused, " + $0 } ?? "Paused"
        case .failed: return percent.map { "Failed, " + $0 } ?? "Failed"
        }
    }
}

/// A round progress view: a turning arc while the amount is unknown (`nil`), a filling ring when it is
/// known, a check mark when done. `symbol` shows in the middle.
struct ProgressRing: View {
    var value: Double?
    var tone = ProgressTone.running
    var size: CGFloat = 28
    var symbol: String? = nil
    private var activity = MotionActivity()

    var body: some View {
        let line = max(2.5, size * 0.1)
        ZStack {
            Circle().stroke(Design.fill, lineWidth: line)
            if tone == .done {
                Circle().fill(tone.color).arrives(scale: 0.6)
                Image(systemName: "checkmark").font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(Design.onAccent).arrives(scale: 0.4)
            } else if let fraction = tone.fraction(value) {
                Circle().trim(from: 0, to: fraction)
                    .stroke(tone.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                let arc = Circle().trim(from: 0, to: 0.28).stroke(tone.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                if tone == .running && activity.allowsAnimation {
                    arc.phaseAnimator([false, true], content: { view, turn in view.rotationEffect(.degrees(turn ? 270 : -90)) },
                                      animation: { turn in turn ? .linear(duration: 0.9) : nil })
                } else { arc.rotationEffect(.degrees(-90)) }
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
        .accessibilityValue(tone.spoken(value))
    }
}

/// A thin progress line for rows and page tops. `nil` slides while the amount is unknown.
struct ProgressLine: View {
    var value: Double?
    var tone = ProgressTone.running
    var height: CGFloat = 6
    private var activity = MotionActivity()

    var body: some View {
        GeometryReader { bounds in
            let width = bounds.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Design.fill)
                if let fraction = tone.fraction(value) {
                    Capsule().fill(LinearGradient(colors: [tone.color.mix(with: .white, by: 0.22), tone.color], startPoint: .leading, endPoint: .trailing))
                        // As soon as there is anything, a dot of it shows.
                        .frame(width: fraction > 0 ? max(height, width * fraction) : 0)
                } else {
                    let segment = Capsule().fill(tone.color).frame(width: width * 0.3)
                    if tone == .running && activity.allowsAnimation {
                        segment.phaseAnimator([false, true], content: { view, across in view.offset(x: across ? width : -width * 0.3) },
                                              animation: { across in across ? .easeInOut(duration: 1.3) : nil })
                    } else {
                        // Remains visible with Reduce Motion, a paused transfer or an unknown length.
                        segment.frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .motion(Design.Motion.progress, value: value)
        .motion(Design.Motion.fade, value: tone)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue(tone.spoken(value))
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
        if let remaining, remaining.isFinite, remaining > 0 { parts.append(Format.interval(remaining) + "\u{00A0}left") }
        return parts.joined(separator: " · ")
    }
}
