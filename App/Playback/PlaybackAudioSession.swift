import AVFoundation

/// Audio-session changes may block on the media server. Keep them serialized off the UI
/// actor while several panes start, resume or recover from an interruption.
actor PlaybackAudioSession {
    static let shared = PlaybackAudioSession()
    private var active = false
    /// `mixing` while nothing audible plays (muted panes leave other apps' audio alone);
    /// otherwise the app owns playback, which also enables Now Playing and remote controls.
    func activate(mixing: Bool) throws {
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = mixing ? [.mixWithOthers] : []
        if session.category != .playback || session.mode != .moviePlayback || session.categoryOptions != options {
            try session.setCategory(.playback, mode: .moviePlayback, options: options)
        }
        if !active { try session.setActive(true); active = true }
    }
    /// After the last player closes, other apps may resume their audio.
    func deactivate() {
        guard active else { return }
        active = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
