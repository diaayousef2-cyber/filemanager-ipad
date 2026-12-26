import SwiftUI
import FileManagerCore

/// A menu in a player's bars. While it is open the controls stay and plain keys rest.
struct PlayerMenu<Content: View>: View {
    let title: String
    let symbol: String
    let id: String
    var tint: Color? = nil
    var compactRate: PlaybackController? = nil
    let live: StageLive
    let owner: String
    @ViewBuilder let content: Content
    var body: some View {
        Menu { Group { content }.keepsControls(live, owner + id) } label: {
            if let compactRate { CompactRateLabel(playback: compactRate) }
            else { IconLabel(symbol: symbol, tint: tint ?? .white) }
        }
            // The signs in the menu lie on glass over the picture, where the accent can hardly be seen.
            .tint(.white)
            .help(title).accessibilityLabel(title).accessibilityIdentifier(id)
    }
}

/// One target in a tiny pane: its live speed is visible and the chevron identifies the menu.
private struct CompactRateLabel: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        VStack(spacing: 0) {
            Text(PlaybackSpeed.label(Double(playback.effectiveRate)))
                .font(Design.Typography.readout.weight(.bold)).lineLimit(1).minimumScaleFactor(0.65)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
        }
        .foregroundStyle(.white)
        .frame(width: Design.Size.touch, height: Design.Size.touch)
        .contentShape(Rectangle()).hoverEffect(.highlight)
        .accessibilityValue(PlaybackSpeed.label(Double(playback.effectiveRate)))
    }
}

extension View {
    /// The content of a menu, popover or sheet opened from a player: the player's controls stay up while it is there.
    func keepsControls(_ live: StageLive, _ name: String) -> some View {
        onAppear { live.panel(name, open: true) }.onDisappear { live.panel(name, open: false) }
    }
}

/// Repeat, Play Next and Shuffle; for an album its own playing order.
struct RepeatMenu: View {
    @EnvironmentObject private var model: AppModel
    let stage: MediaStage
    let item: MediaItem
    @ObservedObject var playback: PlaybackController

    static func symbol(_ stage: MediaStage, _ item: MediaItem, _ playback: PlaybackController) -> (name: String, active: Bool) {
        if let list = stage.playlist(of: item) { return (list.mode.symbol, list.mode != .once) }
        return (playback.shuffle ? "shuffle" : playback.repeatMode.symbol, playback.shuffle || playback.repeatMode != .off)
    }
    var body: some View {
        if let list = stage.playlist(of: item) {
            Picker("Album", selection: Binding(get: { list.mode }, set: { set($0, of: list.id) })) {
                ForEach(PlaylistMode.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            .pickerStyle(.inline)
            if list.mode == .backAndForth, item.kind == .video { backward }
        } else {
            Picker("Repeat", selection: $playback.repeatMode) {
                // Music has no way back.
                ForEach(PlaybackRepeat.allCases.filter { $0 != .backAndForth || item.kind == .video }, id: \.self) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                        .selectionDisabled(mode == .backAndForth && playback.backwardProblem != nil)
                }
            }
            .pickerStyle(.inline)
            backward
            Toggle("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward", isOn: Binding(get: { playback.playNext }, set: { playback.playNext = $0; if !$0 { playback.shuffle = false } }))
            // Shuffle only means something when the queue goes on.
            if playback.playNext { Toggle("Shuffle", systemImage: "shuffle", isOn: $playback.shuffle) }
        }
    }
    /// Why there is no way back, or that it is being made.
    @ViewBuilder private var backward: some View {
        if item.kind == .video, let line = playback.backwardProblem ?? playback.backwardNote { Text(line) }
    }
    private func set(_ mode: PlaylistMode, of id: UUID) {
        var next = model.playlists
        guard let index = next.firstIndex(where: { $0.id == id }), next[index].mode != mode else { return }
        next[index].mode = mode; model.savePlaylists(next)
    }
}

/// Subtitles, or the lyrics of a song.
struct SubtitleMenu: View {
    @ObservedObject var playback: PlaybackController
    /// Opens the style panel (video only).
    var style: (() -> Void)?
    var body: some View {
        Picker(playback.file.entry.kind == .audio ? "Lyrics" : "Subtitles", selection: Binding(get: { playback.subtitleChoice }, set: { playback.selectSubtitle($0) })) {
            ForEach(playback.subtitleChoices) { Text($0.title).tag($0.id) }
        }
        .pickerStyle(.inline)
        if playback.subtitleChoice != "off" {
            Section("Timing") {
                Button("Earlier by 0.5 s", systemImage: "minus") { playback.setSubtitleDelay(playback.subtitleDelay - 0.5) }
                Button("Later by 0.5 s", systemImage: "plus") { playback.setSubtitleDelay(playback.subtitleDelay + 0.5) }
                if playback.subtitleDelay != 0 {
                    Button("Reset (\(playback.subtitleDelay.formatted(.number.precision(.fractionLength(0...1)).sign(strategy: .always()))) s)", systemImage: "arrow.counterclockwise") { playback.setSubtitleDelay(0) }
                }
            }
        }
        if let style { Button("Subtitle Style…", systemImage: "textformat.size", action: style) }
    }
}

struct AudioTrackMenu: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        Picker("Audio Track", selection: Binding(get: { playback.audioChoice }, set: { playback.selectAudio($0) })) {
            ForEach(playback.audioChoices) { Text($0.title).tag($0.id) }
        }
        .pickerStyle(.inline)
    }
}

struct ChapterMenu: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        // Menus are built whole: a disc with hundreds of marks shows those around the place it is at.
        let chapters = playback.chapters, here = min(chapters.count, max(0, playback.chapter ?? 0))
        let first = max(0, min(here - 20, chapters.count - 60))
        ForEach(first..<min(chapters.count, first + 60), id: \.self) { index in
            let chapter = chapters[index]
            Button { playback.go(to: chapter.start) } label: {
                Label(Self.title(chapter, index), systemImage: index == playback.chapter ? "play.fill" : "bookmark")
                Text(PlayerTime.text(chapter.start))
            }
        }
    }
    static func title(_ chapter: MediaChapter, _ index: Int) -> String { chapter.title.isEmpty ? "Chapter \(index + 1)" : chapter.title }
}

/// Profile and extra volume, remembered for the file.
struct SoundMenu: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        Picker("Sound", selection: Binding(get: { playback.sound.profile }, set: { playback.setSound(SoundSettings(profile: $0, boost: playback.sound.boost)) })) {
            ForEach(SoundProfile.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
        .pickerStyle(.inline)
        Picker("Extra Volume", systemImage: "speaker.plus", selection: Binding(get: { playback.sound.boost }, set: { playback.setSound(SoundSettings(profile: playback.sound.profile, boost: $0)) })) {
            ForEach(SoundSettings.boosts, id: \.self) { Text($0 == 0 ? "None" : "+\(Int($0)) dB").tag($0) }
        }
        .pickerStyle(.menu)
    }
}

struct SleepMenu: View {
    @ObservedObject var stage: MediaStage
    let item: MediaItem
    var body: some View {
        if stage.sleep != nil { Button("Turn Off", systemImage: "moon.zzz.fill") { stage.setSleep(nil) } }
        ForEach(SleepTimer.choices, id: \.self) { choice in
            Button { stage.setSleep(choice, from: item) } label: { Label(choice.title, systemImage: stage.sleep == choice ? "checkmark" : "moon.zzz") }
        }
    }
    static func title(_ stage: MediaStage) -> String {
        guard let sleep = stage.sleep else { return "Sleep Timer" }
        if let deadline = stage.sleepDeadline { return "Sleep Timer · " + PlayerTime.text(max(0, deadline.timeIntervalSinceNow)) + " left" }
        return "Sleep Timer · " + sleep.title
    }
}

/// An A–B loop fine-tuned: each edge a tenth of a second (or a frame) either way, or to where
/// playback is now.
struct LoopMenu: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        if let loop = playback.loop {
            // A frame of this video when its rate is known, else a tenth of a second.
            let step = playback.frameRate > 0 ? 1 / playback.fps : 0.1
            let unit = playback.frameRate > 0 ? "1 Frame" : "0.1 s"
            Section("A · " + PlayerTime.precise(loop.start)) {
                Button("A Earlier by " + unit, systemImage: "backward.frame") { playback.placeLoop(start: loop.start - step) }
                Button("A Later by " + unit, systemImage: "forward.frame") { playback.placeLoop(start: loop.start + step) }
                Button("Set A Here", systemImage: "arrow.down.to.line") { playback.placeLoop(start: playback.seconds) }
            }
            if let end = loop.end {
                Section("B · " + PlayerTime.precise(end)) {
                    Button("B Earlier by " + unit, systemImage: "backward.frame") { playback.placeLoop(end: end - step) }
                    Button("B Later by " + unit, systemImage: "forward.frame") { playback.placeLoop(end: end + step) }
                    Button("Set B Here", systemImage: "arrow.down.to.line") { playback.placeLoop(end: playback.seconds) }
                }
                Button("Play from A", systemImage: "backward.end") { playback.go(to: loop.start) }
                Toggle("Always Loop This Part", systemImage: "repeat", isOn: Binding(get: { playback.persistentLoop == loop }, set: { _ in playback.togglePersistentLoop() }))
                    .disabled(!playback.canPersistLoop)
            } else { Button("Set B Here", systemImage: "arrow.down.to.line", action: playback.toggleLoop) }
            Button("Clear Loop", systemImage: "xmark", role: .destructive, action: playback.clearLoop)
        } else {
            Button("Set A Here", systemImage: "arrow.down.to.line", action: playback.toggleLoop)
        }
    }
}

/// What every player's menu offers for playing: the same in a full-screen player and in a pane.
struct PlaybackMenuItems: View {
    @ObservedObject var stage: MediaStage
    let item: MediaItem
    @ObservedObject var playback: PlaybackController
    /// Opens the subtitle style panel, where there is a place for it.
    var style: (() -> Void)?

    var body: some View {
        let order = RepeatMenu.symbol(stage, item, playback)
        Menu { RepeatMenu(stage: stage, item: item, playback: playback) } label: { Label("Repeat", systemImage: order.name) }
        Menu { LoopMenu(playback: playback) } label: { Label(playback.loop?.complete == true ? "A–B Loop · On" : "A–B Loop", systemImage: "point.forward.to.point.capsulepath") }
        if playback.subtitleChoices.count > 1 {
            Menu { SubtitleMenu(playback: playback, style: style) } label: { Label(item.kind == .audio ? "Lyrics" : "Subtitles", systemImage: item.kind == .audio ? "quote.bubble" : "captions.bubble") }
        }
        if !playback.audioChoices.isEmpty { Menu { AudioTrackMenu(playback: playback) } label: { Label("Audio Track", systemImage: "waveform.badge.mic") } }
        if !playback.chapters.isEmpty { Menu { ChapterMenu(playback: playback) } label: { Label("Chapters", systemImage: "bookmark") } }
        if playback.soundShaping { Menu { SoundMenu(playback: playback) } label: { Label(playback.sound.neutral ? "Sound" : "Sound · " + playback.sound.profile.title, systemImage: playback.sound.profile.symbol) } }
        Menu { SleepMenu(stage: stage, item: item) } label: { Label(SleepMenu.title(stage), systemImage: "moon.zzz") }
        if stage.items.count > 1 {
            Button("Only This Sound", systemImage: "speaker.wave.2.circle") { stage.solo(item.id) }
            if stage.playerCount > 1 {
                Toggle("Sync Playback", systemImage: "link", isOn: Binding(get: { stage.synced.contains(item.id) }, set: { stage.setSync(item.id, $0) }))
            }
        }
    }
}
