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
    @AppStorage(PlaybackController.seamlessVLCKey) private var seamlessVLC = true
    @AppStorage(PlaybackController.seamlessEditedKey) private var seamlessEdited = false
    @AppStorage("showRemainingTime") private var remaining = false
    @AppStorage(ResumeCenter.autoResumeKey) private var autoResume = true
    @AppStorage(PreviewWorkspace.defaultRepeatKey) private var defaultRepeat = PlaybackRepeat.off
    @AppStorage(PreviewWorkspace.defaultPlayNextKey) private var defaultPlayNext = true
    @AppStorage(PreviewWorkspace.defaultShuffleKey) private var defaultShuffle = false

    var body: some View {
        @Bindable var model = model
        SettingsForm("Playback") {
            Section {
                Toggle("Mute All Media", isOn: $model.muteAllMedia).setting("playback.mute")
                Toggle("Resume Where I Left Off", isOn: $autoResume).setting("playback.resume")
                Toggle("Show Time Remaining", isOn: $remaining).setting("playback.remaining")
                Stepper(value: $doubleTapSeconds, in: TapSeekAccumulator.validSeconds) {
                    LabeledContent("Double-Tap Skip") { RollingText("\(doubleTapSeconds) s", value: Double(doubleTapSeconds)) }
                }
                .accessibilityIdentifier("settings.doubleTapSkip").setting("playback.skip")
            }
            Section {
                Picker("Repeat", selection: $defaultRepeat) { ForEach(PlaybackRepeat.allCases, id: \.self) { Text($0.title).tag($0) } }.setting("playback.repeat")
                Toggle("Play Next", isOn: $defaultPlayNext.animation(Design.Motion.resolved(Design.Motion.move)))
                if defaultPlayNext { Toggle("Shuffle", isOn: $defaultShuffle) }
            } header: { Text("New Videos and Music") } footer: { Text("What a file starts with. The player’s own buttons change it for that file.") }
            SubtitleSettings()
            Section {
                Toggle("Always Use VLC", isOn: $preferVLC).setting("playback.vlc")
                Toggle("Seamless Loops in VLC", isOn: $seamlessVLC).setting("playback.seamless")
                    .onChange(of: seamlessVLC) { _, _ in MediaSession.shared.refreshLoops(vlc: true) }
                Toggle("Seamless Loops for Edited Videos", isOn: $seamlessEdited)
                    .onChange(of: seamlessEdited) { _, _ in MediaSession.shared.refreshLoops(vlc: false) }
            } header: { Text("Player") } footer: { Text("Files Apple’s player cannot open use VLC by themselves.") }
            // Exists only inside the private library: the public area never hints at one.
            if model.inVault {
                Section {
                    Toggle("Show on the Lock Screen", isOn: $privateDetails).setting("playback.private")
                    Toggle("System Picture in Picture", isOn: $privatePictureInPicture)
                    Toggle("AirPlay", isOn: $privateAirPlay)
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
            ZStack(alignment: .bottom) {
                LinearGradient(colors: [Color(white: 0.32), Color(white: 0.12)], startPoint: .top, endPoint: .bottom)
                Text("Like this, over a film.")
                    .font(.system(size: 15 * size, weight: .semibold))
                    .foregroundStyle(yellow ? Color.yellow : Color.white)
                    .shadow(color: .black.opacity(background ? 0 : 0.9), radius: 2, y: 1)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.black.opacity(background ? 0.62 : 0), in: .rounded(Design.Radius.small))
                    .padding(.bottom, Design.Space.m)
            }
            .frame(height: 116)
            .listRowInsets(EdgeInsets())
            .motion(Design.Motion.quick, value: size).motion(Design.Motion.quick, value: background).motion(Design.Motion.quick, value: yellow)
            .accessibilityHidden(true)
            ValueSlider("Size", value: $size, in: 0.6...2.2, step: 0.1, usual: 1, low: "textformat.size.smaller", high: "textformat.size.larger", format: Format.percent)
                .setting("playback.subtitles")
            Toggle("Background Box", isOn: $background)
            Toggle("Yellow Text", isOn: $yellow)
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
                question = Confirmation("Forget where " + Format.count(count, "file") + " stopped?", action: "Forget Positions") { resume.forgetAll(privateLibrary: model.inVault) }
            } label: { RowLabel("Forget Playback Positions", value: count.formatted(), destructive: count > 0) }
                .disabled(count == 0)
                .setting("playback.positions")
        }
        .confirmation($question)
    }
}
