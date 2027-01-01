import SwiftUI
import FileManagerCore

/// Hardware keyboard: Space/K play, J/L ±10 s, arrows ±5 s and volume, Shift-arrows chapters, Escape close,
/// M mute, comma/period frames, [ ] = speed, A loop, R repeat one, Shift-R back and forth, F fill, C subtitles, N/P next and
/// previous, I picture.
struct PlayerShortcuts: View {
    let stage: MediaStage
    let live: StageLive
    let item: MediaItem
    let expanded: Bool
    let close: () -> Void
    var body: some View {
        Group {
            if let playback = item.playback {
                Group {
                    key("Play or Pause", .space) { playback.toggle() }
                    key("Play or Pause", "k") { playback.toggle() }
                    key("Back 10 Seconds", "j") { playback.jump(-10) }
                    key("Forward 10 Seconds", "l") { playback.jump(10) }
                    key("Back 5 Seconds", .leftArrow) { playback.jump(-5) }
                    key("Forward 5 Seconds", .rightArrow) { playback.jump(5) }
                    key("Previous Chapter", .leftArrow, .shift) { playback.skipChapter(-1) }
                    key("Next Chapter", .rightArrow, .shift) { playback.skipChapter(1) }
                    key("Previous Frame", ",") { playback.step(-1) }
                    key("Next Frame", ".") { playback.step(1) }
                }
                Group {
                    key("Slower", "[") { playback.stepSpeed(-1); tellSpeed(playback) }
                    key("Faster", "]") { playback.stepSpeed(1); tellSpeed(playback) }
                    key("Normal Speed", "=") { playback.setSpeed(1); tellSpeed(playback) }
                    key("A–B Loop", "a") { playback.toggleLoop() }
                    key("Repeat One", "r") { toggle(.one, playback) }
                    key("Back and Forth", "r", .shift) { toggle(.backAndForth, playback) }
                    key("Subtitles", "c") { cycleSubtitles(playback) }
                    key("Mute", "m") { playback.toggleSound() }
                }
            } else {
                key("Play or Pause", .space) { if item.pausable { item.imagePaused.toggle() } }
                key("Previous", .leftArrow) { stage.advance(item, direction: -1, automatic: false) }
                key("Next", .rightArrow) { stage.advance(item, direction: 1, automatic: false) }
            }
            key("Louder", .upArrow) { SystemVolume.step(0.0625) }
            key("Quieter", .downArrow) { SystemVolume.step(-0.0625) }
            key("Close", .escape) { close() }
            key("Fill the Screen", "f") { if item.kind != .audio { Design.Motion.run(Design.Motion.zoom) { item.fill.toggle() } } }
            key("Next", "n") { stage.advance(item, direction: 1, automatic: false) }
            key("Previous", "p") { stage.advance(item, direction: -1, automatic: false) }
            key("Picture", "i") { if expanded { stage.collapse() } else { stage.toPicture(item.id) } }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
    private func key(_ title: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = [], _ action: @escaping () -> Void) -> some View {
        Button(title, action: { action(); live.showControls() }).keyboardShortcut(key, modifiers: modifiers)
    }
    private func tellSpeed(_ playback: PlaybackController) { live.flash("Speed " + PlaybackSpeed.label(playback.speed)) }
    /// An album has its own playing order, chosen in its menu.
    private func toggle(_ mode: PlaybackRepeat, _ playback: PlaybackController) {
        guard stage.playlist(of: item) == nil else { return }
        if mode == .backAndForth, playback.repeatMode != mode, let problem = playback.backwardProblem { live.flash(problem); return }
        playback.repeatMode = playback.repeatMode == mode ? .off : mode
        live.flash(playback.repeatMode.title)
    }
    private func cycleSubtitles(_ playback: PlaybackController) {
        let choices = playback.subtitleChoices
        guard choices.count > 1, let index = choices.firstIndex(where: { $0.id == playback.subtitleChoice }) else { return }
        let next = choices[(index + 1) % choices.count]
        playback.selectSubtitle(next.id); live.flash((item.kind == .audio ? "Lyrics: " : "Subtitles: ") + next.title)
    }
}
