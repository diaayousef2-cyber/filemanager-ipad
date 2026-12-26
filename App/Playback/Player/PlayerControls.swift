import SwiftUI
import FileManagerCore

// The controls every player is made of, full screen, in a pane, for video and for music: they look, sit and
// act the same everywhere.

/// The large button: play, or pause.
struct PlayButton: View {
    let playing: Bool
    let id: String
    var name = ""
    var size: CGFloat = Design.Size.primary
    var tint = Color.white
    let action: () -> Void
    var body: some View {
        IconButton((playing ? "Pause" : "Play") + (name.isEmpty ? "" : " " + name), symbol: playing ? "pause.fill" : "play.fill", tint: tint, size: size, action: action)
            .accessibilityIdentifier(id)
    }
}

/// The speed, one tap away in every player: presets, a slider and fine steps.
struct SpeedButton: View {
    @ObservedObject var playback: PlaybackController
    let live: StageLive
    let owner: String
    let id: String
    @State private var open = false
    var body: some View {
        let speed = Double(playback.effectiveRate)
        Button { Haptics.select(); open = true } label: {
            Text(PlaybackSpeed.label(speed))
                .font(Design.Typography.readout.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                .contentTransition(.numericText(value: speed))
                .foregroundStyle(speed == 1 ? Color.white : Design.accent)
                .frame(width: CGFloat(PaneControls.speed), height: Design.Size.touch)
                .contentShape(Rectangle()).contentShape(.hoverEffect, Capsule()).hoverEffect(.highlight)
        }
        .buttonStyle(.press)
        .motion(Design.Motion.quick, value: speed)
        .help("Playback Speed")
        .accessibilityLabel("Playback speed").accessibilityValue(PlaybackSpeed.label(playback.speed))
        .accessibilityAdjustableAction { playback.stepSpeed($0 == .increment ? 1 : -1) }
        .accessibilityIdentifier(id)
        .popover(isPresented: $open) { SpeedPanel(playback: playback).keepsControls(live, owner + "speed") }
    }
}

struct SpeedPanel: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        PanelSheet("Speed", size: .popover, close: .none) {
            ScrollView {
            VStack(spacing: Design.Space.l) {
                SpeedDial(speed: playback.speed, range: playback.speedRange)
                HStack {
                    IconButton("Slower", symbol: "minus") { Haptics.select(); playback.stepSpeed(-1) }.disabled(playback.speed <= playback.speedRange.lowerBound)
                    Spacer()
                    RollingText(PlaybackSpeed.label(playback.speed), value: playback.speed).font(Design.Typography.hero)
                    Spacer()
                    IconButton("Faster", symbol: "plus") { Haptics.select(); playback.stepSpeed(1) }.disabled(playback.speed >= playback.speedRange.upperBound)
                }
                FilterPills(options: PlaybackSpeed.presets.filter(playback.speedRange.contains).map { .init(value: $0, title: PlaybackSpeed.label($0)) },
                            selection: Binding(get: { playback.speed }, set: { playback.setSpeed($0) }))
                ValueSlider("Fine", value: Binding(get: { PlaybackSpeed.fraction(of: playback.speed) }, set: { playback.setSpeed(PlaybackSpeed.speed(at: $0), live: true) }),
                            in: PlaybackSpeed.fraction(of: playback.speedRange.lowerBound)...PlaybackSpeed.fraction(of: playback.speedRange.upperBound),
                            usual: PlaybackSpeed.fraction(of: 1), typing: TypedValue(range: playback.speedRange, get: { playback.speed }, set: { playback.setSpeed($0) }), low: "tortoise", high: "hare", id: "player.speed.fine",
                            format: { _ in PlaybackSpeed.label(playback.speed) }, editing: { if !$0 { playback.setSpeed(playback.speed) } })
                    .ownsTouches()
                Text(playback.file.entry.kind == .video ? "Voices keep their pitch. Hold a finger on the video for 2×." : "Voices keep their pitch.")
                    .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(Design.Space.l)
            }
            .scrollBounceBehavior(.basedOnSize)
            .pageBackground()
        }
        .frame(idealHeight: 520)
    }
}

/// Sound on and off; held, its profiles and extra volume.
struct SoundButton: View {
    @ObservedObject var playback: PlaybackController
    let live: StageLive
    let owner: String
    let id: String
    var name = ""
    var body: some View {
        let symbol = playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        let title = "Sound" + (name.isEmpty ? "" : " " + name)
        Group {
            if playback.soundShaping {
                Menu { SoundMenu(playback: playback).keepsControls(live, owner + "sound") } label: {
                    IconLabel(symbol: symbol, tint: playback.sound.neutral ? .white : Design.accent)
                } primaryAction: { toggle() }
                .help("Sound. Hold for profiles.")
            } else { IconButton(title, symbol: symbol, tint: .white, action: toggle) }
        }
        .accessibilityLabel(title).accessibilityValue(playback.muted ? "Off" : "On").accessibilityIdentifier(id)
    }
    private func toggle() { Haptics.select(); playback.toggleSound() }
}

/// Sets A, then B, then clears; held, the loop can be moved by frames and kept for good. It beats
/// softly each time the loop comes round.
struct LoopButton: View {
    @ObservedObject var playback: PlaybackController
    let live: StageLive
    let owner: String
    let id: String
    @State private var turns = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let loop = playback.loop, kept = loop != nil && playback.persistentLoop == loop
        Menu { LoopMenu(playback: playback).keepsControls(live, owner + "loop") } label: {
            Text(loop == nil ? "A–B" : kept ? "A–B ∞" : loop?.complete == true ? "A–B" : "A…")
                .font(.subheadline.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                .contentTransition(.numericText())
                .foregroundStyle(loop == nil ? Color.white : Design.onAccent)
                .padding(.horizontal, Design.Space.s).frame(minHeight: 30)
                .background(loop == nil ? Color.clear : Design.accent, in: Capsule())
                .phaseAnimator([CGFloat(1), 1.12], trigger: turns) { $0.scaleEffect($1) } animation: { _ in Design.Motion.quick }
                .frame(minWidth: CGFloat(PaneControls.speed), minHeight: Design.Size.touch).contentShape(Rectangle())
                .contentShape(.hoverEffect, Capsule()).hoverEffect(.highlight)
        } primaryAction: { Haptics.select(); playback.toggleLoop() }
        .motion(Design.Motion.quick, value: loop)
        .help(help).accessibilityLabel(help).accessibilityIdentifier(id)
        // A loop shorter than this would only flicker.
        .onReceive(playback.clock.$turns.removeDuplicates()) { count in
            if count > 0, !reduceMotion, let loop = playback.loop, let end = loop.end, end - loop.start > 1.5 { turns = count }
        }
    }
    private var help: String { playback.loop == nil ? "Set loop start" : playback.loop?.complete == true ? "Clear loop" : "Set loop end" }
}

/// The timeline of any player. The only part redrawn as time passes.
struct PlayerTimeline: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    var compact = false
    var began: () -> Void = {}
    var ended: () -> Void = {}
    var body: some View {
        PrecisionTimeline(seconds: clock.seconds, duration: playback.duration,
                          marks: TimelineMarks(buffered: playback.usingVLC ? 0 : clock.buffered, chapters: compact ? [] : playback.chapterMarks, loopStart: playback.loop?.start, loopEnd: playback.loop?.end),
                          compact: compact, overPicture: playback.file.entry.kind == .video, rate: playback.timelineRate, sample: playback.timelinePosition,
                          began: { playback.beginScrub(); began() }, changed: { playback.scrub(to: $0, rate: $1) }, ended: { playback.endScrub(); ended() })
    }
}
