import SwiftUI
import FileManagerCore

/// The timeline and its clocks. While seeking, a small bubble with the time (and the chapter) rides above
/// the thumb instead of covering the picture; it shows a stand-in picture while the decoder is behind.
struct TimelineRow: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    @StateObject private var film = ScrubFilm()
    @AppStorage("showRemainingTime") private var remaining = false
    /// The decoder fell behind during this drag: the stand-in stays until the finger lifts, without flicker.
    @State private var standIn = false
    var body: some View {
        HStack(spacing: Design.Space.m) {
            Text(PlayerTime.text(clock.seconds)).frame(minWidth: 52, alignment: .leading).accessibilityHidden(true)
            GeometryReader { geometry in
                PlayerTimeline(playback: playback, clock: clock, began: { film.prepare(playback) })
                    .accessibilityIdentifier("player.timeline")
                    .overlay(alignment: .topLeading) {
                        if playback.scrubbing, playback.duration > 0 { bubble(width: geometry.size.width).arrives(y: 10, scale: 0.9, anchor: .bottom) }
                    }
                    .motion(Design.Motion.quick, value: playback.scrubbing)
            }
            .frame(height: 36)
            Button { Haptics.select(); remaining.toggle() } label: {
                Text(remaining ? "−" + PlayerTime.text(max(0, playback.duration - clock.seconds)) : PlayerTime.text(playback.duration))
                    .frame(minWidth: 52, minHeight: 36, alignment: .trailing).contentShape(Rectangle())
            }
            .buttonStyle(.press).accessibilityLabel(remaining ? "Time remaining" : "Duration")
        }
        .font(Design.Typography.readout.weight(.medium)).foregroundStyle(.white.opacity(0.9))
        .onChange(of: playback.pictureBehind) { _, behind in if behind { standIn = true } }
        .onChange(of: playback.scrubbing) { _, scrubbing in if !scrubbing { standIn = false } }
    }

    private func bubble(width: Double) -> some View {
        let fraction = min(1, max(0, clock.seconds / playback.duration))
        let x = 8 + fraction * max(0, width - 16)
        let fine = playback.scrubRate < 1
        return VStack(spacing: Design.Space.xxs) {
            if standIn, let image = film.frame(at: clock.seconds) {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 190, maxHeight: 120).clipShape(.rounded(Design.Radius.small))
            }
            Text(PlayerTime.text(clock.seconds)).font(.callout.monospacedDigit().weight(.bold))
            Text(fine ? "Fine \(Int((playback.scrubRate * 100).rounded()))%" : PlayerTime.delta(clock.seconds - playback.scrubOrigin)).font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
            if let index = playback.chapter, playback.chapters.indices.contains(index) {
                Text(ChapterMenu.title(playback.chapters[index], index)).font(.caption2).foregroundStyle(.white.opacity(0.75)).lineLimit(1).frame(maxWidth: 190)
            }
        }
        .foregroundStyle(.white).padding(.horizontal, Design.Space.m).padding(.vertical, Design.Space.s - 2)
        .floatingGlass(.regular, in: .rounded(Design.Radius.control))
        .fixedSize()
        .alignmentGuide(.leading) { $0.width / 2 - min(max($0.width / 2, x), width - $0.width / 2) }
        .alignmentGuide(.top) { $0.height + 16 }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The chapter playing, with the ones beside it one tap away. Only files that have chapters show it.
struct ChapterRow: View {
    @ObservedObject var playback: PlaybackController
    let live: StageLive
    let owner: String
    var body: some View {
        let index = playback.chapter ?? 0
        HStack(spacing: 0) {
            IconButton("Previous Chapter", symbol: "chevron.backward.to.line", tint: .white) { playback.skipChapter(-1); live.showControls() }
            Menu { ChapterMenu(playback: playback).keepsControls(live, owner + "chapters") } label: {
                Text(playback.chapters.indices.contains(index) ? ChapterMenu.title(playback.chapters[index], index) : "Chapters")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                    .contentTransition(.opacity).motion(Design.Motion.quick, value: index)
                    .frame(maxWidth: 360, minHeight: Design.Size.touch).contentShape(Rectangle())
            }
            .accessibilityLabel("Chapter").accessibilityValue(playback.chapters.indices.contains(index) ? ChapterMenu.title(playback.chapters[index], index) : "")
            .accessibilityIdentifier("player.chapters")
            IconButton("Next Chapter", symbol: "chevron.forward.to.line", tint: .white) { playback.skipChapter(1); live.showControls() }.disabled(index >= playback.chapters.count - 1)
        }
    }
}
