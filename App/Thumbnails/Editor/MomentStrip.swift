import SwiftUI
import UIKit
import FileManagerCore

/// A video as a strip of its frames with one moment marked on it. Wherever the finger goes the moment follows,
/// more finely the higher the finger is above the strip, as on the player's timeline.
struct MomentStrip: View {
    let title: String
    let duration: Double
    let moment: Double
    /// Seconds after the moment that belong to it (a live thumbnail's stretch).
    var length = 0.0
    let frames: [UIImage?]
    @ObservedObject var clock: PlaybackClock
    var height: CGFloat = 52
    /// The time under the finger, and once more when it lifts.
    let show: (Double, _ ended: Bool) -> Void

    private struct Hold { var time: Double; var x: CGFloat; var rate = 1.0 }
    @State private var hold: Hold?
    /// Falls back also when the system takes the finger away.
    @GestureState private var touched = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width), at = x(hold?.time ?? moment, width)
            ZStack(alignment: .topLeading) {
                FilmRow(frames: frames).frame(width: width, height: height).clipShape(.rounded(Design.Radius.small))
                if length > 0 { Rectangle().fill(Design.accent.opacity(0.35)).frame(width: max(2, x(length, width)), height: height).offset(x: at) }
                Capsule().fill(.white.opacity(0.85)).frame(width: 2, height: height).offset(x: x(clock.seconds, width) - 1).opacity(hold == nil ? 1 : 0)
                RoundedRectangle.rounded(Design.Radius.small).fill(Design.accent).frame(width: 12, height: height + 8)
                    .overlay { Capsule().fill(Design.onAccent).frame(width: 2, height: height * 0.4) }.elevation(.raised)
                    .scaleEffect(hold == nil ? 1 : 1.1).offset(x: min(width - 12, max(0, at - 6)), y: -4)
                if let hold { label(hold).position(x: min(max(48, at), max(48, width - 48)), y: -22) }
            }
            .contentShape(Rectangle().inset(by: -10))
            .gesture(DragGesture(minimumDistance: 0).updating($touched) { _, state, _ in state = true }.onChanged { dragged($0, width) })
            .onChange(of: touched) { _, now in if !now { lifted() } }
        }
        .frame(height: height)
        .motion(Design.Motion.lift, value: hold == nil)
        .ownsTouches()
        .onDisappear { lifted() }
        .accessibilityElement().accessibilityLabel(title).accessibilityValue(PlayerTime.spoken(moment))
        .accessibilityAdjustableAction { direction in show(min(duration, max(0, moment + (direction == .increment ? 1 : -1) * max(0.1, duration / 100))), true) }
        .accessibilityIdentifier("thumbnail.moment")
    }
    private func label(_ hold: Hold) -> some View {
        Text(PlayerTime.precise(hold.time) + (hold.rate < 1 ? " · fine" : "")).font(.caption.monospacedDigit().weight(.semibold))
            .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xs).floatingGlass().fixedSize().transition(.opacity)
    }
    private func x(_ time: Double, _ width: CGFloat) -> CGFloat { duration > 0 ? width * CGFloat(min(1, max(0, time / duration))) : 0 }

    private func dragged(_ value: DragGesture.Value, _ width: CGFloat) {
        guard duration > 0 else { return }
        if hold == nil {
            // Taken by its handle it stays under the finger; elsewhere it comes to it.
            let grabbed = abs(value.startLocation.x - x(moment, width)) < 22
            hold = Hold(time: grabbed ? moment : min(duration, max(0, Double(value.startLocation.x / width) * duration)), x: value.startLocation.x)
            Haptics.lift()
        }
        guard var held = hold else { return }
        let rate = PrecisionScrub.rate(verticalDistance: max(0, Double(-value.location.y)))
        if rate != held.rate { Haptics.select() }
        held.rate = rate
        held.time = PrecisionScrub.advance(position: held.time, delta: Double(value.location.x - held.x), width: Double(width), duration: duration, rate: rate)
        held.x = value.location.x
        hold = held
        show(held.time, false)
    }
    private func lifted() {
        guard let held = hold else { return }
        hold = nil
        show(held.time, true)
    }
}
