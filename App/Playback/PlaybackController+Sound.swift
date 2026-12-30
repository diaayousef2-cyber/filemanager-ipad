import AVFoundation
import VLCKit
import FileManagerCore

/// Sound on and off, profiles and extra volume.
extension PlaybackController {
    // MARK: On and off

    /// Silent: muted by hand, or by Mute All Media unless this item overrides it.
    var muted: Bool { edits.muted || (globallyMuted && !soundOverride) }
    var audible: Bool { !muted }

    /// Mute All Media changed in Settings.
    func setGlobalMute(_ value: Bool) {
        // Turned on again, it silences what had been turned up as well.
        if value != globallyMuted { soundOverride = false }
        globallyMuted = value
        updateSound()
    }
    /// The sound button: on (overriding Mute All Media for this item) or off.
    func toggleSound() { if muted { unmute() } else { mute() } }
    func mute() {
        guard !edits.muted else { return }
        edits.muted = true
        updateSound()
    }
    func unmute() {
        edits.muted = false
        if globallyMuted { soundOverride = true }
        updateSound()
    }
    private func updateSound() {
        player?.isMuted = muted; vlc?.audio?.isMuted = scrubbing || muted
        if isShortVideoRepeat { syncLoop() }
        announce()
    }

    // MARK: Profile and volume boost

    /// Whether sound can be shaped now: a saved stream on Apple's decoder plays as it is.
    var soundShaping: Bool { usingVLC || !streamed }

    /// Applied at once and remembered for this file.
    func setSound(_ value: SoundSettings) {
        guard !stopped, value != sound else { return }
        sound = value
        applySound(); rememberChoices()
    }

    /// The copies of the file playing and queued take the settings; new ones are made with them.
    func applySound() {
        if usingVLC { for player in vlcPlayers { applyVLCSound(player) }; return }
        soundTask?.cancel()
        guard currentItem != nil, !streamed else { return }
        soundTask = Task { [weak self] in
            for item in [self?.currentItem, self?.pending?.item, self?.nativeStandby?.player.currentItem].compactMap({ $0 }) {
                guard let self, !Task.isCancelled, !self.stopped else { return }
                let mix = await self.soundMix(for: item.asset)
                guard !Task.isCancelled else { return }
                item.audioMix = mix
            }
        }
    }

    /// Nil when nothing is to be done to the sound: the item then plays without a tap.
    func soundMix(for asset: AVAsset) async -> AVAudioMix? {
        guard !streamed, !sound.neutral else { return nil }
        return await SoundTap.mix(for: asset, settings: sound)
    }

    /// VLC has an equalizer but no compressor: Night there is less bass and clearer speech, without
    /// holding loud moments back.
    func applyVLCSound(_ player: VLCMediaPlayer) {
        guard !sound.neutral else {
            if player.equalizer != nil { player.equalizer = nil }
            return
        }
        let equalizer = VLCAudioEqualizer()
        equalizer.preAmplification = Float(sound.boost)
        for band in equalizer.bands { band.amplification = Float(min(20, max(-20, sound.gain(at: Double(band.frequency))))) }
        player.equalizer = equalizer
    }
}
