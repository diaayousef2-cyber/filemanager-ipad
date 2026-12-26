import SwiftUI
import FileManagerCore

/// What a gesture is showing over the player right now. Kept small and at the edges, so the
/// picture stays in sight.
enum PlayerHUD: Equatable {
    case skip(Double, SurfaceActions.Side)
    /// The system volume changed (buttons or keys): its level, at the trailing edge.
    case volume(Float)
    case boost(Double)
    case playPause(Bool)
    /// Frames stepped by double taps in frame-by-frame mode.
    case frames(Int, SurfaceActions.Side)
}

struct PlayerHUDView: View {
    let hud: PlayerHUD
    let size: CGSize
    let insets: EdgeInsets
    var body: some View {
        switch hud {
        case let .skip(total, side):
            edge(side, (total > 0 ? "+" : "−") + Int(abs(total)).formatted() + " s", value: total, symbol: side == .leading ? "gobackward" : "goforward")
        case let .frames(count, side):
            edge(side, (count > 0 ? "+" : "−") + Format.count(abs(count), "frame"), value: Double(count), symbol: side == .leading ? "backward.frame.fill" : "forward.frame.fill")
        case let .volume(value): level(Double(value))
        case let .boost(speed):
            Label(PlaybackSpeed.label(speed), systemImage: "forward.fill").font(.headline.monospacedDigit())
                .foregroundStyle(.white).padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s).floatingGlass(.clear)
                .frame(maxHeight: .infinity, alignment: .top).padding(.top, insets.top + 64)
        case let .playPause(playing):
            Image(systemName: playing ? "play.fill" : "pause.fill").font(Design.Typography.hero).foregroundStyle(.white)
                .frame(width: 76, height: 76).floatingGlass(.clear, in: Circle())
        }
    }
    private func edge(_ side: SurfaceActions.Side, _ text: String, value: Double, symbol: String) -> some View {
        Label { RollingText(text, value: value) } icon: { Image(systemName: symbol) }
            .font(.headline).foregroundStyle(.white).padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.m).floatingGlass(.clear)
            .frame(maxWidth: .infinity, alignment: side == .leading ? .leading : .trailing).padding(.horizontal, size.width * 0.06)
            // Taps are on the physical sides of the screen, in every language.
            .environment(\.layoutDirection, .leftToRight)
    }
    /// A slim level at the trailing edge, never over the middle of the picture.
    private func level(_ value: Double) -> some View {
        let shown = min(1, max(0, value))
        return VStack(spacing: Design.Space.s) {
            Image(systemName: shown == 0 ? "speaker.slash.fill" : "speaker.wave.3.fill", variableValue: shown).font(.subheadline.weight(.semibold)).contentTransition(.symbolEffect(.replace))
            GeometryReader { geometry in
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white).frame(height: geometry.size.height * shown)
                }
            }
            .frame(width: 6, height: min(180, size.height * 0.35))
        }
        .motion(Design.Motion.quick, value: shown)
        .foregroundStyle(.white).padding(.vertical, Design.Space.l).padding(.horizontal, Design.Space.m).floatingGlass(.clear)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.trailing, insets.trailing + 28)
    }
}
