import AVFoundation

/// Audio-session changes may block on the media server. Keep them serialized off the UI
/// actor while several panes start, resume or recover from an interruption.
actor PlaybackAudioSession {
    static let shared = PlaybackAudioSession()
    private var active = false
    private var suspended = false
    private var epoch: UInt64 = 0
    private var sequence: UInt64 = 0

    enum Request: Sendable { case active(mixing: Bool), unavailable, available, idle }

    /// Actor hops from rapidly pausing/starting panes may arrive out of order.
    /// A new epoch forces setActive after iPadOS has deactivated the session,
    /// even when the final .active hop arrives before its .unavailable marker.
    func apply(_ request: Request, epoch: UInt64, sequence: UInt64) throws {
        guard sequence > self.sequence else { return }
        self.sequence = sequence
        if self.epoch != epoch { self.epoch = epoch; active = false }
        switch request {
        case .active(let mixing): suspended = false; try activate(mixing: mixing)
        case .unavailable: suspended = true; active = false
        case .available: suspended = false
        case .idle: deactivate()
        }
    }
    /// `mixing` while nothing audible plays (muted panes leave other apps' audio alone);
    /// otherwise the app owns playback, which also enables Now Playing and remote controls.
    func activate(mixing: Bool) throws {
        try Task.checkCancellation()
        guard !suspended else { return }
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = mixing ? [.mixWithOthers] : []
        if session.category != .playback || session.mode != .moviePlayback || session.categoryOptions != options {
            try session.setCategory(.playback, mode: .moviePlayback, options: options)
        }
        if !active { try session.setActive(true); active = true }
    }
    /// After the last player closes, other apps may resume their audio.
    private func deactivate() {
        guard active else { return }
        active = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
