import SwiftUI
import AVFoundation
import AVKit
import VLCKit
import FileManagerCore

/// Fast-changing playback time, kept apart so only the timeline, clocks and subtitles
/// re-render four times a second — not every control observing the controller.
@MainActor final class PlaybackClock: ObservableObject {
    @Published var seconds = 0.0
    /// Seconds loaded from the start (AVPlayer) — drawn as the buffered part of the timeline.
    @Published var buffered = 0.0
}

struct TrackChoice: Identifiable, Hashable { let id: String; let title: String }
struct MediaChapter: Hashable { let start: Double; let title: String }
struct MediaInfoRow: Hashable { let label: String; let value: String }

/// What a person asked one player to do, mirrored to the other panes when they are linked.
enum PlaybackIntent { case play, pause, seek(Double), rate(Float), step(Int) }

/// Runs `body` on the main actor now when already there, otherwise in order on the main queue.
func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(body) } else { DispatchQueue.main.async { MainActor.assumeIsolated(body) } }
}

@MainActor final class PlaybackController: ObservableObject {
    static let rates: [Float] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    let file: OpenFile
    let clock = PlaybackClock()
    var seconds: Double { clock.seconds }
    @Published private(set) var player: AVPlayer?
    @Published private(set) var vlc: VLCMediaPlayer?
    @Published private(set) var usingVLC = false
    @Published private(set) var duration = 0.0
    /// The person's intent: the play/pause button and the lock-screen state follow it.
    @Published private(set) var playing = false
    /// Playback wants to run but waits for data or a seek.
    @Published private(set) var waiting = false
    @Published private(set) var scrubbing = false
    @Published private(set) var scrubRate = 1.0
    /// Where the current scrub started, for the "+0:30" under the time bubble.
    private(set) var scrubOrigin = 0.0
    @Published private(set) var rate: Float = 1
    /// Temporary 2× while a finger holds the video.
    @Published private(set) var boosted = false
    @Published var edits = VideoEdits()
    @Published var repeatMode = PlaybackRepeat.off
    @Published var shuffle = false
    @Published var error: String?
    /// False for VLC media without an index: seeking may not move.
    @Published private(set) var seekable = true
    @Published private(set) var loop: ABLoop?
    /// Set when playback continued from a remembered position (the banner offers Start Over).
    @Published var resumedFrom: Double?
    /// A saved adaptive stream served over loopback.
    @Published private(set) var streamed = false
    @Published var videoSize = CGSize.zero
    static let preferVLCKey = "preferVLC"
    /// Apple's decoder can play this file (so a VLC player may switch back).
    @Published private(set) var applePlayable = false
    /// Frames per second of the video track, once known (0 until then).
    @Published var frameRate = 0.0
    /// Frame-by-frame mode: every seek lands exactly, also while dragging.
    var exactSeeking = false
    // Tracks (PlaybackController+Tracks).
    @Published var subtitleText: String?
    @Published var subtitleChoices: [TrackChoice] = []
    @Published var subtitleChoice = "off"
    @Published var subtitleDelay = 0.0
    @Published var audioChoices: [TrackChoice] = []
    @Published var audioChoice = ""
    @Published var chapters: [MediaChapter] = []
    @Published var info: [MediaInfoRow] = []
    // Picture in Picture (PlaybackController+System).
    @Published var pictureInPicturePossible = false
    @Published var pictureInPictureActive = false

    var ended: (() -> Void)?
    /// Asked near the end: whether the item plays again from its start (the stage decides).
    var loopsItself: () -> Bool = { false }
    /// Off, the item does not go on to the next one at its end.
    @Published var playNext = true
    /// Previous (-1) or next (1) item, for remote commands and keyboard shortcuts.
    var navigate: ((Int) -> Void)?
    /// Called for direct user actions so a linked workspace can mirror them.
    var intent: ((PlaybackIntent) -> Void)?

    private(set) var asset: AVURLAsset?
    let vault: VaultStore
    var privateMedia: Bool { file.entry.vaultID != nil }
    private var loader: EncryptedAssetLoader?
    private var stream: EncryptedInputStream?
    private var server: LocalStreamServer?
    private var streamURL: URL?
    private var vlcRelay: VLCRelay?
    private var timeObserver: Any?
    private var loopObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private var audioObservers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false
    private var filterTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var pendingSeek: Double?
    private var seeking = false
    /// How long seeks take on this file: pictures far from a key frame need many frames decoded.
    private var seekCost = 0.0
    private var resumeAfterSeek = false
    private var resumeAfterCover = false
    private var suspended = false
    private(set) var stopped = false
    private var started = false
    private var observedEnd = false
    private var restoreSeconds = 0.0
    private var vlcRestored = false
    private var vlcHasPlayed = false
    private var wantsPlay = true
    /// False until a remembered position has been restored: earlier times must not overwrite it.
    private var positionTrusted = false
    private var restoredAt: Date?
    /// Preloaded next item: VLC must not start decoding (and make sound) before it is shown.
    var preparedOnly = false
    var legible: AVPlayerItemLegibleOutput?
    var legibleRelay: LegibleRelay?
    var externalSubtitles: SubtitleTrack?
    var subtitleTask: Task<Void, Never>?
    var pictureInPicture: AVPictureInPictureController?
    var pictureInPictureRelay: PictureInPictureRelay?
    weak var pictureInPictureLayer: AVPlayerLayer?

    init(file: OpenFile, state: PreviewWorkspace, vault: VaultStore) {
        self.file = file; self.vault = vault
        rate = state.rate.isFinite ? min(3, max(0.25, state.rate)) : 1
        edits = state.edits; repeatMode = state.repeatMode; shuffle = state.shuffle; playNext = state.playNext; usingVLC = state.usingVLC
        let start = state.seconds.isFinite ? max(0, state.seconds) : 0
        clock.seconds = start; restoreSeconds = start
        wantsPlay = state.wasPlaying
    }

    // MARK: Lifecycle

    func start() async {
        guard !started, !stopped, !Task.isCancelled else { return }; started = true
        MediaSession.shared.register(self)
        observeAudioSession()
        if restoreSeconds == 0, let saved = ResumeCenter.shared.startPosition(for: file.entry) { restoreSeconds = saved; clock.seconds = saved; resumedFrom = saved }
        do {
            if let (files, path) = try await SavedStream.source(for: file, vault: vault) {
                try Task.checkCancellation(); guard !stopped else { await files.close(); return }
                let server = LocalStreamServer(files: files); self.server = server
                let url = try await server.start(path: path)
                try Task.checkCancellation(); guard !stopped else { return }
                streamURL = url; streamed = true
                // AVFoundation plays HLS, not DASH; saved DASH folders keep VLC (through the same server).
                if ["mpd"].contains((file.entry.name as NSString).pathExtension.lowercased()) { usingVLC = true } else { asset = AVURLAsset(url: url) }
            } else if let url = file.url { asset = AVURLAsset(url: url) }
            else if let reader = file.reader { let loader = EncryptedAssetLoader(reader: reader, name: file.entry.name); self.loader = loader; asset = loader.asset }
            guard asset != nil || usingVLC else { throw FMError.invalidData }
            // A host that refuses the playback session still plays (with the default session).
            try? await PlaybackAudioSession.shared.activate(mixing: MediaSession.shared.mixing(starting: self))
            try Task.checkCancellation(); guard !stopped else { return }
            // Settings → Media → Always Use VLC: Apple's decoder stays one tap away when it can play the file.
            if !usingVLC, UserDefaults.standard.bool(forKey: Self.preferVLCKey) { usingVLC = true }
            if usingVLC {
                startVLC()
                if let asset { applePlayable = (try? await asset.load(.isPlayable)) == true && !stopped }
                return
            }
            guard let asset else { throw FMError.invalidData }
            let playable = (try? await asset.load(.isPlayable)) == true
            try Task.checkCancellation(); guard !stopped else { return }
            applePlayable = playable
            if !playable { usingVLC = true; startVLC(); return }
            try await startNative(asset)
        } catch is CancellationError {} catch { if !stopped { self.error = error.localizedDescription } }
    }

    private func startNative(_ asset: AVURLAsset) async throws {
        let value = try await asset.load(.duration).seconds; try Task.checkCancellation(); guard !stopped else { return }
        duration = value.isFinite && value > 0 ? value : 0
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        if !streamed { item.preferredForwardBufferDuration = 6 }
        let player = AVPlayer(playerItem: item)
        // Playing on at the end: a loop jumps back without the player ever pausing.
        player.actionAtItemEnd = .none
        player.allowsExternalPlayback = airPlayAllowed
        player.audiovisualBackgroundPlaybackPolicy = !privateMedia && file.entry.kind == .audio ? .continuesIfPossible : .automatic
        player.isMuted = muted
        self.player = player
        observeNative(player, item: item)
        installLoop()
        if restoreSeconds > 0, duration > 0 {
            await player.seek(to: CMTime(seconds: min(restoreSeconds, duration), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation(); guard !stopped else { return }
        }
        positionTrusted = true
        applyEdits()
        loadTracks()
        if wantsPlay && !suspended { play(user: false) } else { MediaSession.shared.changed(self) }
    }

    private func observeNative(_ player: AVPlayer, item: AVPlayerItem) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.timeChanged(time.seconds) }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            let owner = self; onMain { owner?.statusChanged(status) }
        })
        observations.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed, message = item.error?.localizedDescription
            let owner = self; onMain { guard let owner, failed, !owner.stopped else { return }; owner.error = message ?? "Apple's decoder could not play this file. Try VLC."; owner.pause(user: false) }
        })
        observations.append(item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            let end = item.loadedTimeRanges.map { $0.timeRangeValue.end.seconds }.filter(\.isFinite).max() ?? 0
            let owner = self; onMain { guard let owner, abs(owner.clock.buffered - end) >= 0.5 else { return }; owner.clock.buffered = end }
        })
        observations.append(item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            let size = item.presentationSize
            let owner = self; onMain { owner?.videoSize = size }
        })
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reachedEnd() }
        })
        notificationTokens.append(center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] notification in
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated { guard let self, !self.stopped else { return }; self.error = message ?? "Playback stopped unexpectedly."; self.pause(user: false) }
        })
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        guard !stopped, !usingVLC else { return }
        let nowWaiting = status == .waitingToPlayAtSpecifiedRate
        if nowWaiting != waiting { waiting = nowWaiting }
        // Paused by the system (the app left without Picture in Picture, a route change):
        // the controls and the Lock Screen follow instead of claiming to play.
        let now = player?.currentTime().seconds ?? 0
        let atEnd = duration > 0 && now.isFinite && now >= duration - 0.3
        if status == .paused, playing, !seeking, pendingSeek == nil, !scrubbing, !observedEnd, !atEnd, player?.rate == 0 {
            playing = false; wantsPlay = false; boosted = false
            if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
            MediaSession.shared.changed(self)
        }
    }

    private func reachedEnd() {
        guard !stopped, !observedEnd else { return }
        // Missed the jump just before the end (a stall): loop back from the end itself.
        if let loop, loop.complete { jumpBack(to: loop.start); return }
        if loopsItself() { ResumeCenter.shared.finished(file.entry); jumpBack(to: 0); return }
        observedEnd = true
        ResumeCenter.shared.finished(file.entry)
        pause(user: false); ended?()
    }

    private func startVLC() {
        teardownNative()
        let vlc = VLCMediaPlayer()
        vlc.timeChangeUpdateInterval = 0.25
        let relay = VLCRelay(owner: self); vlcRelay = relay; vlc.delegate = relay
        if let streamURL { vlc.media = VLCMedia(url: streamURL) }
        else if let reader = file.reader { let stream = EncryptedInputStream(reader: reader); self.stream = stream; vlc.media = VLCMedia(stream: stream) }
        else if let url = file.url { vlc.media = VLCMedia(url: url) }
        self.vlc = vlc
        vlcRestored = false; vlcHasPlayed = false
        applyVLCColors()
        vlc.rate = effectiveRate
        if !preparedOnly || wantsPlay {
            vlc.play()
            if suspended || !wantsPlay { vlc.pause() }
        }
        playing = wantsPlay && !suspended
        error = nil
        MediaSession.shared.changed(self)
    }

    private func teardownNative() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }; timeObserver = nil
        removeLoopObserver()
        observations.forEach { $0.invalidate() }; observations.removeAll()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }; notificationTokens.removeAll()
        teardownTracks()
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
    }

    /// Plays the same file with VLC (codecs Apple's decoder lacks).
    func switchDecoder() {
        guard !usingVLC, !stopped else { return }
        restoreSeconds = seconds; usingVLC = true; startVLC()
    }

    /// Back from VLC to Apple's decoder (system Picture in Picture, AirPlay, saving frames), where it can play the file.
    func switchToApple() {
        guard usingVLC, applePlayable, let asset, !stopped else { return }
        restoreSeconds = seconds; positionTrusted = false
        teardownVLC()
        usingVLC = false; seekable = true; waiting = false; error = nil
        Task { [weak self] in
            guard let self else { return }
            do { try await self.startNative(asset) } catch is CancellationError {} catch { if !self.stopped { self.error = error.localizedDescription } }
        }
    }

    private func teardownVLC() {
        if let vlc { vlc.delegate = nil; vlc.stop(); vlc.drawable = nil }
        vlc = nil; vlcRelay = nil
        stream?.close(); stream = nil
        loadVLCTracksReset()
    }

    func stop() {
        guard !stopped else { return }
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        ResumeCenter.shared.flush()
        stopped = true
        stopPictureInPicture()
        MediaSession.shared.unregister(self)
        filterTask?.cancel(); refreshTask?.cancel(); subtitleTask?.cancel()
        teardownNative()
        audioObservers.forEach { NotificationCenter.default.removeObserver($0) }; audioObservers.removeAll()
        teardownVLC()
        loader = nil; pendingSeek = nil; ended = nil; navigate = nil; intent = nil
        server?.stop(); server = nil
    }

    // MARK: Transport

    private var effectiveRate: Float { boosted ? max(2, rate) : rate }

    func play(user: Bool = true) {
        guard !stopped, !suspended else { return }
        wantsPlay = true; preparedOnly = false
        if duration > 0, seconds >= duration - 0.05, loop == nil { seek(0) }
        observedEnd = false; playing = true
        if user { resumedFrom = nil }
        Task { try? await PlaybackAudioSession.shared.activate(mixing: MediaSession.shared.mixing(starting: self)) }
        if let vlc { vlc.rate = effectiveRate; vlc.play() } else { player?.playImmediately(atRate: effectiveRate) }
        MediaSession.shared.changed(self)
        if user { intent?(.play) }
    }

    func pause(user: Bool = true, preservingInterruption: Bool = false) {
        if !preservingInterruption { resumeAfterInterruption = false }
        let was = playing
        wantsPlay = false; player?.pause(); vlc?.pause(); playing = false; boosted = false
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        if was { ResumeCenter.shared.flush() }
        MediaSession.shared.changed(self)
        if user { intent?(.pause) }
    }

    func toggle() { if playing { resumeAfterSeek = false; pause() } else { play() } }

    func replay() {
        guard duration > 0, !stopped else { return }
        observedEnd = false; resumeAfterSeek = true; seek(0); if !scrubbing { finishSeek() }
    }

    func setRate(_ value: Float, user: Bool = true) {
        guard !stopped, value.isFinite else { return }
        rate = min(3, max(0.25, value))
        if playing { if let vlc { vlc.rate = effectiveRate } else { player?.rate = effectiveRate } }
        MediaSession.shared.changed(self)
        if user { intent?(.rate(rate)) }
    }

    /// Holding a finger on the video plays at 2× until it lifts.
    func setBoost(_ value: Bool) {
        guard !stopped, boosted != value else { return }
        boosted = value
        if playing { if let vlc { vlc.rate = effectiveRate } else { player?.rate = effectiveRate } }
    }

    func beginScrub() {
        resumeAfterSeek = playing || resumeAfterSeek
        if !scrubbing { scrubOrigin = seconds }
        wantsPlay = false; player?.pause(); vlc?.pause(); playing = false
        scrubbing = true; scrubRate = 1; observedEnd = false
    }

    /// Dragging the timeline or the picture: the picture itself follows (key frames while moving).
    func scrub(to target: Double, rate: Double) {
        // In 1 % steps and only on change: everything observing the controller redraws on a publish.
        let step = rate.isFinite ? min(1, max(0.01, (rate * 100).rounded() / 100)) : 1
        if step != scrubRate { scrubRate = step }
        seek(target)
    }

    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false; scrubRate = 1
        seek(seconds)
        if !seeking && pendingSeek == nil { finishSeek() }
        intent?(.seek(seconds))
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
    }

    /// Seeks by `delta` seconds as one user action (buttons, keys, double-tap).
    func jump(_ delta: Double) {
        guard duration > 0 else { return }
        let resume = playing
        seek(seconds + delta)
        if resume { resumeAfterSeek = true; if !seeking && pendingSeek == nil { finishSeek() } }
        intent?(.seek(seconds))
    }

    /// Seeks to an absolute time as one user action.
    func go(to target: Double, user: Bool = true) {
        guard duration > 0 else { return }
        let resume = playing
        seek(target)
        if resume { resumeAfterSeek = true; if !seeking && pendingSeek == nil { finishSeek() } }
        if user { intent?(.seek(seconds)) }
    }

    var fps: Double { FrameMath.fps(frameRate) }
    var currentFrame: Int { FrameMath.frame(at: seconds, fps: fps) }
    var frameCount: Int { FrameMath.count(duration: duration, fps: fps) }

    /// Shows frame `frame` (paused), exactly.
    func go(toFrame frame: Int) {
        guard duration > 0, !stopped else { return }
        pause(user: false); resumeAfterSeek = false
        seek(FrameMath.time(ofFrame: frame, fps: fps, duration: duration))
        intent?(.seek(seconds))
    }

    /// Moves `count` frames by exact seeks (the clock moves at once, so quick steps add up); VLC,
    /// whose seeks land near key frames, steps forward with its own decoder.
    func stepFrames(_ count: Int) {
        guard count != 0 else { return }
        if usingVLC, count == 1 { step(1) } else { go(toFrame: currentFrame + count) }
    }

    func step(_ direction: Int, user: Bool = true) {
        pause(user: false); resumeAfterSeek = false
        if let vlc { if direction > 0 { vlc.gotoNextFrame() } else { vlc.gotoPreviousFrame() } }
        else if let item = player?.currentItem, direction > 0 ? item.canStepForward : item.canStepBackward { item.step(byCount: direction) }
        if user { intent?(.step(direction)) }
    }

    func seek(_ target: Double) {
        guard !stopped, target.isFinite, duration > 0 else { return }
        clock.seconds = min(duration, max(0, target)); pendingSeek = clock.seconds
        updateSubtitle()
        if let vlc {
            pendingSeek = nil
            if vlc.isSeekable {
                // Fast keyframe seeks while dragging; an exact seek when the finger lifts.
                if scrubbing { vlc.position = clock.seconds / duration } else { vlc.time = VLCTime(number: NSNumber(value: Int64(clock.seconds * 1000))) }
                if !scrubbing && !wantsPlay && !resumeAfterSeek { refreshPausedVLCFrame() }
            }
            if !scrubbing { finishSeek() }
            return
        }
        drainSeek()
    }

    /// A paused VLC picture does not redraw after a seek: step one frame so the new
    /// position is visible instead of a stale or black picture.
    private func refreshPausedVLCFrame() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, !Task.isCancelled, !self.stopped, !self.playing, let vlc = self.vlc, vlc.state == .paused else { return }
            vlc.gotoNextFrame()
        }
    }

    private func drainSeek() {
        guard !seeking, let target = pendingSeek, let player, !stopped else { return }
        pendingSeek = nil; seeking = true
        // Exact when the finger lifts. While it drags, the picture has to keep up with it: files with
        // sparse key frames (common in saved streams) show the nearest key frame instead.
        let slack = streamed ? 0.5 : seekCost > 0.12 ? max(2, min(12, duration / 60)) : 0.08
        let tolerance = scrubbing && !exactSeeking ? CMTime(seconds: slack, preferredTimescale: 600) : .zero
        let begun = CACurrentMediaTime(), dragging = scrubbing
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            let owner = self
            onMain {
                guard let owner, !owner.stopped else { return }; owner.seeking = false
                let cost = CACurrentMediaTime() - begun
                // Falls slowly, so fast key-frame seeks do not switch exactness back on at once.
                if dragging { owner.seekCost = max(cost, owner.seekCost * 0.97) }
                if owner.pendingSeek != nil { owner.drainSeek() }
                else {
                    if !owner.scrubbing { owner.finishSeek() }
                    owner.updateSubtitle()
                    MediaSession.shared.changed(owner)
                }
            }
        }
    }

    private func finishSeek() { if resumeAfterSeek { resumeAfterSeek = false; play(user: false) } }

    // MARK: A–B loop

    func toggleLoop() {
        guard duration > 0, !stopped else { return }
        loop = ABLoop.next(loop, at: seconds, duration: duration)
        installLoop()
    }
    func clearLoop() { loop = nil; installLoop() }

    private func installLoop() {
        removeLoopObserver()
        if let vlc {
            if let loop, let end = loop.end {
                _ = vlc.setABLoopFrom(VLCTime(number: NSNumber(value: Int64(loop.start * 1000))), to: VLCTime(number: NSNumber(value: Int64(end * 1000))))
            } else { _ = vlc.resetABLoop() }
            return
        }
        guard let player, duration > 0 else { return }
        // The A–B end, or the end of the file (looping only when the stage says it repeats). The
        // jump goes a frame and a half early so the start's picture is ready in time: no pause.
        let range = loop.flatMap { loop in loop.end.map { (start: loop.start, end: $0) } }
        let end = range?.end ?? duration, start = range?.start ?? 0
        let lead = 1.5 / FrameMath.fps(frameRate)
        let at = max(start + 0.05, end - lead)
        loopObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: at, preferredTimescale: 600))], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, !self.scrubbing, self.playing else { return }
                if let loop = self.loop, loop.complete { self.jumpBack(to: loop.start) }
                else if self.loop == nil, self.loopsItself() { ResumeCenter.shared.finished(self.file.entry); self.jumpBack(to: 0) }
            }
        }
    }

    /// Back to the start of a loop while playing on: the player never pauses, so nothing shows a gap.
    private func jumpBack(to start: Double) {
        guard let player, !stopped else { return }
        observedEnd = false
        clock.seconds = start; updateSubtitle()
        player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if wantsPlay, player.rate == 0 { player.playImmediately(atRate: effectiveRate) }
    }
    private func removeLoopObserver() { if let loopObserver, let player { player.removeTimeObserver(loopObserver) }; loopObserver = nil }

    // MARK: Time

    private func timeChanged(_ value: Double) {
        guard !stopped, positionTrusted, !scrubbing, !seeking, pendingSeek == nil, value.isFinite else { return }
        clock.seconds = max(0, value)
        updateSubtitle()
        if playing, let target = loop?.jump(at: value + 0.05) { seek(target); return }
        if playing { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration) }
    }

    // MARK: VLC events

    fileprivate func vlcState(_ state: VLCMediaPlayerState) {
        guard !stopped, let vlc else { return }
        switch state {
        case .playing:
            let first = !vlcHasPlayed
            vlcHasPlayed = true; waiting = false
            if suspended || !wantsPlay { vlc.pause() } else { playing = true }
            // Tracks often appear only once decoding starts.
            if first { loadVLCTracks() }
        case .opening: waiting = true
        case .paused: waiting = false
        case .stopped:
            waiting = false
            if vlcHasPlayed && !observedEnd {
                observedEnd = true; playing = false; wantsPlay = false
                ResumeCenter.shared.finished(file.entry); ended?()
            }
        case .error: error = "VLC could not decode this file."; playing = false; waiting = false
        default: break
        }
        let nowSeekable = vlc.isSeekable
        if nowSeekable != seekable, vlcHasPlayed || state == .playing { seekable = nowSeekable }
        if state == .playing, restoreSeconds == 0 { positionTrusted = true }
        MediaSession.shared.changed(self)
    }

    fileprivate func vlcLength(_ milliseconds: Int64) {
        guard !stopped else { return }
        let length = Double(milliseconds) / 1000
        if length.isFinite, length > 0 { duration = length }
        restoreVLCIfReady()
        loadVLCTracks()
    }

    fileprivate func vlcTime() {
        guard !stopped, let vlc else { return }
        restoreVLCIfReady()
        if duration <= 0, let length = vlc.media?.length.value?.doubleValue, length > 0 { duration = length / 1000 }
        if vlc.videoSize != videoSize { videoSize = vlc.videoSize }
        if vlc.isSeekable != seekable { seekable = vlc.isSeekable }
        let reported = max(0, (vlc.time.value?.doubleValue ?? 0) / 1000)
        if let restoredAt, Date().timeIntervalSince(restoredAt) < 2, reported < restoreSeconds - 2 { return }
        restoredAt = nil
        if !scrubbing, positionTrusted || restoreSeconds == 0 { clock.seconds = reported; updateSubtitle() }
        if (suspended || scrubbing || !wantsPlay) && vlc.isPlaying { vlc.pause() }
        if playing, positionTrusted { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration) }
    }

    private func restoreVLCIfReady() {
        guard !vlcRestored, let vlc, vlc.isSeekable, duration > 0 else { return }
        vlcRestored = true
        if restoreSeconds > 0 { vlc.time = VLCTime(number: NSNumber(value: Int64(min(restoreSeconds, duration) * 1000))); restoredAt = Date() }
        positionTrusted = true
        vlc.rate = effectiveRate
        installLoop()
    }

    // MARK: Edits

    func applyEdits() {
        guard !stopped else { return }
        if usingVLC { applyVLCColors(); return }
        player?.isMuted = muted
        MediaSession.shared.changed(self)
        filterTask?.cancel()
        guard file.entry.kind == .video, let asset, duration > 0, !streamed else { return }
        let captured = edits
        if captured.visualIdentity { player?.currentItem?.videoComposition = nil; return }
        filterTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150)); try captured.validate(duration: duration)
                let composition = try await VideoRendering.composition(asset: asset, edits: captured)
                try Task.checkCancellation(); guard !stopped, !usingVLC else { return }
                player?.currentItem?.videoComposition = composition
                if !playing { await player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    /// Mute All Media changed in Settings.
    func setGlobalMute(_ value: Bool) {
        player?.isMuted = muted; vlc?.audio?.isMuted = muted
        MediaSession.shared.changed(self)
    }

    /// Sound turned on for this item while Mute All Media is on: an exception for this item only.
    /// The next media to play starts muted again.
    @Published private(set) var soundOverride = false
    /// Silent: muted by hand, or by Mute All Media unless this item overrides it.
    var muted: Bool { edits.muted || (MediaSession.shared.globalMute && !soundOverride) }
    var audible: Bool { !muted }

    /// The sound button: on (overriding Mute All Media for this item) or off.
    func toggleSound() { if muted { unmute() } else { edits.muted = true; applyEdits() } }
    func unmute() {
        edits.muted = false
        if MediaSession.shared.globalMute { soundOverride = true }
        applyEdits()
    }

    private func applyVLCColors() {
        guard let vlc else { return }
        vlc.adjustFilter.isEnabled = edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1
        vlc.adjustFilter.contrast.value = NSNumber(value: edits.contrast)
        vlc.adjustFilter.brightness.value = NSNumber(value: 1 + edits.brightness); vlc.adjustFilter.saturation.value = NSNumber(value: edits.saturation)
        vlc.audio?.isMuted = muted
        MediaSession.shared.changed(self)
    }

    // MARK: Covering, interruptions, background

    func setCovered(_ covered: Bool) {
        if covered { if !suspended { resumeAfterCover = wantsPlay; suspended = true; pause(user: false, preservingInterruption: true) } }
        else if suspended { suspended = false; if resumeAfterCover { resumeAfterCover = false; play(user: false) } }
    }

    /// The app went to the background: public audio keeps playing (and video in Picture in
    /// Picture); VLC video cannot render off screen and pauses.
    func enteredBackground() {
        ResumeCenter.shared.flush()
        guard playing, !pictureInPictureActive else { return }
        if usingVLC && file.entry.kind == .video { pause(user: false) }
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        audioObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue { self.resumeAfterInterruption = self.suspended ? self.resumeAfterCover : self.wantsPlay; self.pause(user: false, preservingInterruption: true) }
                else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    guard self.resumeAfterInterruption, AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) else { self.resumeAfterInterruption = false; return }
                    self.resumeAfterInterruption = false
                    if self.suspended { self.resumeAfterCover = true } else { self.play(user: false) }
                }
            }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated { guard let self, !self.stopped else { return }; self.resumeAfterCover = false; self.resumeAfterInterruption = false; self.pause(user: false) }
        })
    }

    func stateSnapshot() -> PreviewWorkspace {
        var state = PreviewWorkspace(); state.seconds = seconds; state.rate = rate; state.edits = edits
        state.repeatMode = repeatMode; state.shuffle = shuffle; state.playNext = playNext; state.usingVLC = usingVLC
        state.wasPlaying = suspended ? resumeAfterCover : (scrubbing ? resumeAfterSeek : wantsPlay)
        return state
    }
}

/// VLC calls its delegate on its own threads, and sometimes synchronously from inside our own
/// calls while it holds its player lock (a seek reports the new time at once). Reading the
/// player then would lock it again and abort (B-198). Events are therefore always handled on a
/// later turn of the main queue — in order, never inside a VLC call.
final class VLCRelay: NSObject, VLCMediaPlayerDelegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    init(owner: PlaybackController) { self.owner = owner }
    private func later(_ body: @escaping @MainActor @Sendable (PlaybackController) -> Void) {
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { if let owner = self?.owner { body(owner) } } }
    }
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) { later { $0.vlcState(newState) } }
    func mediaPlayerLengthChanged(_ length: Int64) { later { $0.vlcLength(length) } }
    func mediaPlayerTimeChanged(_ aNotification: Notification) { later { $0.vlcTime() } }
}

/// One VLC thumbnail (the editor's preview of media only VLC decodes).
final class ThumbnailRelay: NSObject, VLCMediaThumbnailerDelegate, @unchecked Sendable {
    private let done: @MainActor @Sendable (CGImage?) -> Void
    private let once = OnceFlag()
    init(done: @escaping @MainActor @Sendable (CGImage?) -> Void) { self.done = done }
    /// A cancelled thumbnailer never calls back: finish with no image so no waiter hangs.
    deinit { if once.claim() { let done = self.done; DispatchQueue.main.async { MainActor.assumeIsolated { done(nil) } } } }
    func mediaThumbnailerDidTimeOut(_ mediaThumbnailer: VLCMediaThumbnailer) {
        guard once.claim() else { return }; let done = self.done; DispatchQueue.main.async { MainActor.assumeIsolated { done(nil) } }
    }
    func mediaThumbnailer(_ mediaThumbnailer: VLCMediaThumbnailer, didFinishThumbnail thumbnail: CGImage) {
        guard once.claim() else { return }; let done = self.done; DispatchQueue.main.async { MainActor.assumeIsolated { done(thumbnail) } }
    }
}
