import SwiftUI
import FileManagerCore

/// Player options. Private media stays inside the app's window by default: on the Lock Screen
/// it shows only as "File Manager" and Picture in Picture is off.
struct PlaybackSettings: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(MediaSession.privateDetailsKey) private var privateDetails = false
    @AppStorage(PlaybackController.privatePictureInPictureKey) private var privatePictureInPicture = false
    @AppStorage(PlaybackController.privateAirPlayKey) private var privateAirPlay = false
    @AppStorage(TapSeekAccumulator.preferenceKey) private var doubleTapSeconds = TapSeekAccumulator.defaultSeconds
    @AppStorage(PlaybackController.preferVLCKey) private var preferVLC = false
    @AppStorage(PlaybackSpeed.defaultKey) private var defaultSpeed = 1.0
    @AppStorage(PlaybackController.rememberChoicesKey) private var rememberChoices = true
    @AppStorage("showRemainingTime") private var remaining = false
    @AppStorage(ResumeCenter.autoResumeKey) private var autoResume = true
    @AppStorage(PreviewWorkspace.defaultRepeatKey) private var defaultRepeat = PlaybackRepeat.off
    @AppStorage(PreviewWorkspace.defaultPlayNextKey) private var defaultPlayNext = true
    @AppStorage(PreviewWorkspace.defaultShuffleKey) private var defaultShuffle = false

    var body: some View {
        @Bindable var model = model
        SettingsForm("Playback") {
            Section {
                SettingToggle("Mute All Media", symbol: "speaker.slash.fill", isOn: $model.muteAllMedia).setting("playback.mute")
                SettingToggle("Resume Where I Left Off", symbol: "clock.arrow.circlepath", isOn: $autoResume).setting("playback.resume")
                SettingToggle("Remember Choices for Each File", symbol: "bookmark.fill", isOn: $rememberChoices).setting("playback.choices")
                SettingToggle("Show Time Remaining", symbol: "timer", isOn: $remaining).setting("playback.remaining")
                Stepper(value: $doubleTapSeconds, in: TapSeekAccumulator.validSeconds) {
                    HStack { RowLabel("Double-Tap Skip", symbol: "goforward"); Spacer(); RollingText("\(doubleTapSeconds) s", value: Double(doubleTapSeconds)).foregroundStyle(.secondary) }
                }
                .accessibilityIdentifier("settings.doubleTapSkip").setting("playback.skip")
            } footer: { Text("Choices are the speed, sound, audio track and subtitles you pick for a video.") }
            Section {
                Picker(selection: $defaultRepeat) { ForEach(PlaybackRepeat.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Repeat", symbol: "repeat") }.setting("playback.repeat")
                Picker(selection: $defaultSpeed) { ForEach(PlaybackSpeed.presets, id: \.self) { Text(PlaybackSpeed.label($0)).tag($0) } } label: { RowLabel("Speed", symbol: "gauge.with.dots.needle.67percent") }.setting("playback.speed")
                SettingToggle("Play Next", symbol: "forward.end.fill", isOn: $defaultPlayNext.animation(Design.Motion.resolved(Design.Motion.move)))
                if defaultPlayNext { SettingToggle("Shuffle", symbol: "shuffle", isOn: $defaultShuffle) }
            } header: { Text("New Videos and Music") } footer: { Text("What a file starts with. The player’s own buttons change it for that file.") }
            SubtitleSettings()
            Section {
                SettingToggle("Always Use VLC", symbol: "cone.fill", isOn: $preferVLC).setting("playback.vlc")
            } header: { Text("Player") } footer: { Text("Files Apple’s player cannot open use VLC by themselves.") }
            // Exists only inside the private library: the public area never hints at one.
            if model.inVault {
                Section {
                    SettingToggle("Show on the Lock Screen", symbol: "lock.iphone", isOn: $privateDetails).setting("playback.private")
                    SettingToggle("System Picture in Picture", symbol: "pip", isOn: $privatePictureInPicture)
                    SettingToggle("AirPlay", symbol: "airplay.video", isOn: $privateAirPlay)
                } header: { Text("Private Media") } footer: { Text("Off, private media stays inside this app’s window.") }
            }
            PositionsSection()
        }
    }
}

private struct SubtitleSettings: View {
    @AppStorage("subtitleSize") private var size = 1.0
    @AppStorage("subtitleBackground") private var background = true
    @AppStorage("subtitleYellow") private var yellow = false
    var body: some View {
        Section("Subtitles") {
            SubtitleSample(size: size, background: background, yellow: yellow).listRowInsets(EdgeInsets())
            ValueSlider("Size", value: $size, in: 0.6...2.2, step: 0.1, usual: 1, typed: 0.6...2.2, unit: 100, low: "textformat.size.smaller", high: "textformat.size.larger", format: Format.percent)
                .setting("playback.subtitles")
            SettingToggle("Background Box", symbol: "rectangle.fill", isOn: $background)
            SettingToggle("Yellow Text", symbol: "textformat", isOn: $yellow)
        }
    }
}

private struct PositionsSection: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var resume = ResumeCenter.shared
    @State private var question: Confirmation?
    var body: some View {
        let count = resume.recent(privateLibrary: model.inVault, limit: ResumeBook.capacity).count
        Section {
            Button {
                let origin = model.fileInteractionSession
                question = Confirmation("Forget where " + Format.count(count, "file") + " stopped?", action: "Forget Positions") {
                    guard origin == model.fileInteractionSession else { return }
                    resume.forgetAll(privateLibrary: origin.privateMode)
                }
            } label: { RowLabel("Forget Playback Positions", value: count.formatted(), destructive: count > 0) }
                .disabled(count == 0)
                .setting("playback.positions")
        }
        .confirmation($question)
    }
}
