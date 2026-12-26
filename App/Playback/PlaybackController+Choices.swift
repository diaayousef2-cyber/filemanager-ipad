import Foundation
import FileManagerCore

/// What a person chose for one file (speed, subtitles and their timing, audio track, sound) and
/// finds again when it is opened next time. Kept with the playback positions: in memory while it
/// plays, sealed in the library for a private file.
extension PlaybackController {
    /// Settings → Playback → Remember Choices for Each File (on unless turned off).
    static let rememberChoicesKey = "rememberMediaChoices"
    private var remembers: Bool { UserDefaults.standard.object(forKey: Self.rememberChoicesKey) as? Bool ?? true }

    /// Before opening: what applies at once. Tracks wait until they are known (`applyRememberedTracks`).
    /// A speed carried over from the item before this one goes on.
    func restoreChoices() {
        guard remembers, let saved = ResumeCenter.shared.choices(for: file.entry) else { return }
        remembered = saved
        if let value = saved.rate, speed == PlaybackSpeed.usual { rate = Float(PlaybackSpeed.bounded(value)) }
        if let delay = saved.subtitleDelay { subtitleDelay = delay }
        sound = SoundSettings(profile: saved.soundProfile.flatMap(SoundProfile.init) ?? .standard, boost: saved.soundBoost ?? 0)
    }

    /// The tracks are known: the ones chosen last time, where they still exist.
    func applyRememberedTracks() {
        guard let saved = remembered else { return }
        remembered = nil
        if let audio = saved.audio, audio != audioChoice, audioChoices.contains(where: { $0.id == audio }) { selectAudio(audio, user: false) }
        if let subtitle = saved.subtitle, subtitle != subtitleChoice, subtitleChoices.contains(where: { $0.id == subtitle }) { selectSubtitle(subtitle, user: false) }
    }

    /// Called for a person's own choice, never for what a linked window or a restore sets.
    func rememberChoices(subtitle: String? = nil, audio: String? = nil) {
        guard remembers, !stopped, !preview else { return }
        var value = ResumeCenter.shared.choices(for: file.entry) ?? MediaChoices()
        value.rate = speed == PlaybackSpeed.usual ? nil : speed
        value.subtitleDelay = subtitleDelay == 0 ? nil : subtitleDelay
        value.soundProfile = sound.profile == .standard ? nil : sound.profile.rawValue
        value.soundBoost = sound.boost == 0 ? nil : sound.boost
        if let subtitle { value.subtitle = subtitle }
        if let audio { value.audio = audio }
        ResumeCenter.shared.choose(value, for: file.entry)
    }
}
