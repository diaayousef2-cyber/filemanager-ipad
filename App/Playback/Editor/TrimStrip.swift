import SwiftUI
import FileManagerCore

/// A recording as a strip of its frames (or its waveform) with the cut on it. Its ends are dragged to trim;
/// anywhere else the playhead follows the finger. The video follows either. Higher above the strip a finger
/// moves more finely, as on the player's timeline.
struct TrimStrip: View {
    let span: TrimSpan
    var frames: [UIImage?] = []
    var peaks: [Float] = []
    @ObservedObject var clock: PlaybackClock
    var showsPlayhead = true
    var height: CGFloat = 56
    /// The cut as the finger moves an end, and once it lifted.
    let trim: (TrimSpan, _ ended: Bool) -> Void
    /// The time under the finger, whichever part it holds.
    let show: (Double, _ ended: Bool) -> Void

    enum Part { case start, end, playhead }
    private struct Hold { var part: Part; var time: Double; var x: CGFloat; var rate = 1.0 }
    @State private var hold: Hold?
    /// Falls back also when the system takes the finger away, which `onEnded` would not tell.
    @GestureState private var touched = false
    private static let handle: CGFloat = 14

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 2 * Self.handle)
            let from = x(span.start, width), to = x(span.end, width)
            ZStack(alignment: .topLeading) {
                strip.frame(width: width, height: height).clipShape(.rounded(Design.Radius.small)).offset(x: Self.handle)
                // What is cut away steps back.
                Color.black.opacity(0.55).frame(width: max(0, from), height: height).offset(x: Self.handle)
                Color.black.opacity(0.55).frame(width: max(0, width - to), height: height).offset(x: Self.handle + to)
                frame(from: from, to: to)
                if showsPlayhead {
                    Capsule().fill(.white).frame(width: 3, height: height + 8).elevation(.raised)
                        .offset(x: Self.handle + x(clock.seconds, width) - 1.5, y: -4)
                }
                if let hold { label(hold).position(x: min(max(40, Self.handle + x(hold.time, width)), geometry.size.width - 40), y: -20) }
            }
            .contentShape(Rectangle().inset(by: -8))
            .gesture(DragGesture(minimumDistance: 0).updating($touched) { _, state, _ in state = true }.onChanged { dragged($0, width) })
            .onChange(of: touched) { _, now in if !now { lifted() } }
        }
        .frame(height: height)
        .ownsTouches()
        // Taken away under the finger: the hold ends all the same.
        .onDisappear { lifted() }
        // Its numbers have buttons of their own below (`TrimControls`).
        .accessibilityHidden(true)
    }

    @ViewBuilder private var strip: some View {
        if !peaks.isEmpty {
            Canvas { context, size in
                let count = max(1, Int(size.width / 4)), step = Double(peaks.count) / Double(count)
                for bar in 0..<count {
                    let peak = peaks[min(peaks.count - 1, Int(Double(bar) * step))], tall = max(2, CGFloat(peak) * size.height * 0.86)
                    context.fill(Path(roundedRect: CGRect(x: CGFloat(bar) * 4 + 0.5, y: (size.height - tall) / 2, width: 3, height: tall), cornerRadius: 1.5), with: .color(Design.color(.audio)))
                }
            }
            .background(Design.fill)
        } else {
            FilmRow(frames: frames)
        }
    }

    /// The kept part in a frame whose thick ends are the handles.
    private func frame(from: CGFloat, to: CGFloat) -> some View {
        let color = span.isWhole ? Color.white.opacity(0.9) : Design.accent
        return ZStack {
            RoundedRectangle.rounded(Design.Radius.small + 2).strokeBorder(color, lineWidth: 3).padding(.horizontal, Self.handle - 3)
            HStack(spacing: 0) {
                end("chevron.compact.left", color, held: hold?.part == .start)
                Spacer(minLength: 0)
                end("chevron.compact.right", color, held: hold?.part == .end)
            }
        }
        .frame(width: max(0, to - from) + 2 * Self.handle, height: height).offset(x: from)
        .motion(Design.Motion.quick, value: span.isWhole)
    }
    private func end(_ symbol: String, _ color: Color, held: Bool) -> some View {
        Image(systemName: symbol).font(.footnote.weight(.heavy)).foregroundStyle(span.isWhole ? .black : Design.onAccent)
            .frame(width: Self.handle, height: height).background(color, in: .rounded(Design.Radius.small))
            .scaleEffect(held ? 1.12 : 1).motion(Design.Motion.lift, value: held)
    }
    private func label(_ hold: Hold) -> some View {
        Text(PlayerTime.precise(hold.time) + (hold.rate < 1 ? " · fine" : "")).font(.caption.monospacedDigit().weight(.semibold))
            .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xs).floatingGlass().fixedSize().transition(.opacity)
    }

    private func x(_ time: Double, _ width: CGFloat) -> CGFloat { span.duration > 0 ? width * CGFloat(min(1, max(0, time / span.duration))) : 0 }

    private func dragged(_ value: DragGesture.Value, _ width: CGFloat) {
        guard span.duration > 0 else { return }
        if hold == nil {
            let at = value.startLocation.x - Self.handle, start = x(span.start, width), end = x(span.end, width)
            // An end is taken from a finger's width around it; between two close ones the nearer.
            let near = abs(at - start) <= abs(at - end) ? (Part.start, abs(at + Self.handle / 2 - start)) : (.end, abs(at - Self.handle / 2 - end))
            let part: Part = near.1 < 22 ? near.0 : .playhead
            let time = part == .start ? span.start : part == .end ? span.end : Double(at / width) * span.duration
            hold = Hold(part: part, time: min(span.duration, max(0, time)), x: value.startLocation.x)
            Haptics.lift()
        }
        guard var held = hold else { return }
        let rate = PrecisionScrub.rate(verticalDistance: max(0, Double(-value.location.y)))
        if rate != held.rate { Haptics.select() }
        held.rate = rate
        held.time = PrecisionScrub.advance(position: held.time, delta: Double(value.location.x - held.x), width: Double(width), duration: span.duration, rate: rate)
        held.x = value.location.x
        switch held.part {
        case .start: let next = span.startingAt(held.time); trim(next, false); show(next.start, false)
        case .end: let next = span.endingAt(held.time); trim(next, false); show(next.end, false)
        case .playhead: show(held.time, false)
        }
        hold = held
    }
    private func lifted() {
        guard let held = hold else { return }
        hold = nil
        if held.part != .playhead { trim(span, true) }
        show(held.part == .start ? span.start : held.part == .end ? span.end : held.time, true)
    }
}

/// Frames beside each other; the ones still being read stay empty.
struct FilmRow: View {
    let frames: [UIImage?]
    var body: some View {
        HStack(spacing: 0) {
            ForEach(frames.indices, id: \.self) { index in
                Color.clear.overlay { if let image = frames[index] { Image(uiImage: image).resizable().scaledToFill().transition(.opacity) } }.clipped()
            }
        }
        .motion(Design.Motion.fade, value: frames.count { $0 != nil })
        .background(Design.fill)
    }
}

/// The cut in numbers: each end a frame (or a tenth of a second) either way, or to the playhead.
struct TrimControls: View {
    let span: TrimSpan
    /// One step in seconds.
    let step: Double
    let playhead: () -> Double
    let change: (TrimSpan, _ shown: Double) -> Void
    var body: some View {
        VStack(spacing: Design.Space.xs) {
            row("Start", span.start) { span.startingAt($0) } shown: { $0.start }
            row("End", span.end) { span.endingAt($0) } shown: { $0.end }
        }
    }
    private func row(_ title: String, _ time: Double, _ move: @escaping (Double) -> TrimSpan, shown: @escaping (TrimSpan) -> Double) -> some View {
        func set(_ value: Double) { let next = move(value); Haptics.select(); change(next, shown(next)) }
        return HStack(spacing: 0) {
            Text(title)
            Spacer(minLength: Design.Space.s)
            IconButton(title + " Earlier", symbol: "minus") { set(time - step) }
            RollingText(PlayerTime.precise(time), value: time).frame(minWidth: 72)
            IconButton(title + " Later", symbol: "plus") { set(time + step) }
            Button("Here") { set(playhead()) }.rowAction().accessibilityLabel(title + " at the playhead")
        }
    }
}
