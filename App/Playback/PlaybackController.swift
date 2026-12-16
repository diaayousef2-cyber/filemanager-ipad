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
    @Published private(set) var preview: UIImage?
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
    private var generator: AVAssetImageGenerator?
    private var thumbnailTask: Task<Void, Never>?
    private var pendingThumbnail: Double?
    private var thumbnailGeneration = UUID()
    private var filterTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    var strip: VLCPreviewStrip?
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
        edits = state.edits; repeatMode = state.repeatMode; shuffle = state.shuffle; usingVLC = state.usingVLC
        let start = state.seconds.isFinite ? max(0, state.seconds) : 0
        clock.seconds = start; restoreSeconds = start
        wantsPlay = state.wasPlaying
    }

    // MARK: Lifecycle

    func start() async {
        guard !started, !stopped, !Task.isCancelled else { return }; started = true
        MediaSession.shared.register(self)
        observeAudioSession()
        if restoreSeconds == 0, let saved = ResumeCenter.shared.position(for: file.entry) { restoreSeconds = saved; clock.seconds = saved; resumedFrom = saved }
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
            if usingVLC { startVLC(); return }
            guard let asset else { throw FMError.invalidData }
            let playable = (try? await asset.load(.isPlayable)) == true
            try Task.checkCancellation(); guard !stopped else { return }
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
        player.actionAtItemEnd = .pause
        player.allowsExternalPlayback = !privateMedia
        player.audiovisualBackgroundPlaybackPolicy = !privateMedia && file.entry.kind == .audio ? .continuesIfPossible : .automatic
        player.isMuted = edits.muted || MediaSession.shared.globalMute
        self.player = player
        observeNative(player, item: item)
        if !streamed { generator = AVAssetImageGenerator(asset: asset); generator?.appliesPreferredTrackTransform = true; generator?.maximumSize = CGSize(width: 480, height: 270) }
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
        if let loop, loop.complete { seek(loop.start); if wantsPlay { player?.playImmediately(atRate: effectiveRate) }; return }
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
        thumbnailTask?.cancel(); thumbnailTask = nil; generator?.cancelAllCGImageGeneration(); generator = nil
        teardownTracks()
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
    }

    /// Plays the same file with VLC (codecs Apple's decoder lacks).
    func switchDecoder() {
        guard !usingVLC, !stopped else { return }
        restoreSeconds = seconds; usingVLC = true; startVLC()
    }

    func stop() {
        guard !stopped else { return }
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        ResumeCenter.shared.flush()
        stopped = true
        stopPictureInPicture()
        MediaSession.shared.unregister(self)
        thumbnailTask?.cancel(); filterTask?.cancel(); refreshTask?.cancel(); subtitleTask?.cancel()
        strip?.cancel(); strip = nil
        teardownNative()
        audioObservers.forEach { NotificationCenter.default.removeObserver($0) }; audioObservers.removeAll()
        if let vlc { vlc.delegate = nil; vlc.stop(); vlc.drawable = nil }
        vlc = nil; vlcRelay = nil
        stream?.close(); stream = nil; loader = nil; pendingSeek = nil; ended = nil; navigate = nil; intent = nil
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
        wantsPlay = false; player?.pause(); vlc?.pause(); playing = false
        scrubbing = true; scrubRate = 1; observedEnd = false
        if usingVLC, file.entry.kind == .video, strip == nil { makeStrip() }
    }

    func scrub(to target: Double, rate: Double) { scrubRate = rate; seek(target); showThumbnail(target) }

    func endScrub() {
        scrubbing = false; scrubRate = 1; thumbnailGeneration = UUID(); thumbnailTask?.cancel(); thumbnailTask = nil; pendingThumbnail = nil
        generator?.cancelAllCGImageGeneration(); preview = nil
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
        let tolerance = scrubbing ? CMTime(seconds: slack, preferredTimescale: 600) : .zero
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
        guard let player, let loop, let end = loop.end else { return }
        loopObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: end, preferredTimescale: 600))], queue: .main) { [weak self] in
            MainActor.assumeIsolated { guard let self, let loop = self.loop, !self.scrubbing else { return }; self.seek(loop.start) }
        }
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

    // MARK: Scrub previews

    private func showThumbnail(_ target: Double) {
        if usingVLC { if let strip, let image = strip.image(near: target, duration: duration) { preview = image }; return }
        guard let generator else { return }
        pendingThumbnail = target
        guard thumbnailTask == nil else { return }
        let generation = thumbnailGeneration
        thumbnailTask = Task {
            defer { if thumbnailGeneration == generation { thumbnailTask = nil } }
            do {
                while let target = pendingThumbnail {
                    pendingThumbnail = nil; try Task.checkCancellation()
                    let time = CMTime(seconds: min(target, max(0, duration - 0.04)), preferredTimescale: 600)
                    let image = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
                        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, error in
                            if result == .succeeded, let image { continuation.resume(returning: image) }
                            else if result == .cancelled { continuation.resume(throwing: CancellationError()) }
                            else { continuation.resume(throwing: error ?? FMError.invalidData) }
                        }
                    }
                    try Task.checkCancellation(); guard scrubbing, !stopped, thumbnailGeneration == generation else { return }
                    preview = UIImage(cgImage: image)
                    try await Task.sleep(for: .milliseconds(90))
                }
            } catch {}
        }
    }

    private func makeStrip() {
        let media: () -> VLCMedia?
        if let streamURL { media = { VLCMedia(url: streamURL) } }
        else if let reader = file.reader { media = { VLCMedia(stream: EncryptedInputStream(reader: reader)) } }
        else if let url = file.url { media = { VLCMedia(url: url) } }
        else { return }
        let strip = VLCPreviewStrip(make: media)
        self.strip = strip
        strip.start(duration: duration)
    }

    // MARK: Edits

    func applyEdits() {
        guard !stopped else { return }
        if usingVLC { applyVLCColors(); return }
        player?.isMuted = edits.muted || MediaSession.shared.globalMute
        MediaSession.shared.changed(self)
        filterTask?.cancel()
        guard file.entry.kind == .video, let asset, duration > 0, !streamed else { return }
        let captured = edits
        if captured.visualIdentity { player?.currentItem?.videoComposition = nil; generator?.videoComposition = nil; return }
        filterTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150)); try captured.validate(duration: duration)
                let composition = try await VideoRendering.composition(asset: asset, edits: captured)
                try Task.checkCancellation(); guard !stopped, !usingVLC else { return }
                player?.currentItem?.videoComposition = composition; generator?.videoComposition = composition
                if !playing { await player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    func setGlobalMute(_ value: Bool) {
        player?.isMuted = edits.muted || value; vlc?.audio?.isMuted = edits.muted || value
        MediaSession.shared.changed(self)
    }

    var audible: Bool { !(edits.muted || MediaSession.shared.globalMute) }

    private func applyVLCColors() {
        guard let vlc else { return }
        vlc.adjustFilter.isEnabled = edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1
        vlc.adjustFilter.contrast.value = NSNumber(value: edits.contrast)
        vlc.adjustFilter.brightness.value = NSNumber(value: 1 + edits.brightness); vlc.adjustFilter.saturation.value = NSNumber(value: edits.saturation)
        vlc.audio?.isMuted = edits.muted || MediaSession.shared.globalMute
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
        state.repeatMode = repeatMode; state.shuffle = shuffle; state.usingVLC = usingVLC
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

/// A strip of 24 frames for scrubbing media only VLC can decode, made in memory with
/// VLC's thumbnailer one frame at a time.
@MainActor final class VLCPreviewStrip: NSObject {
    static let count = 24
    private let make: () -> VLCMedia?
    private var images: [Int: UIImage] = [:]
    private var current: VLCMediaThumbnailer?
    private var relay: ThumbnailRelay?
    private var index = 0
    private var duration = 0.0
    private var cancelled = false
    init(make: @escaping () -> VLCMedia?) { self.make = make }
    func start(duration: Double) { self.duration = duration; next() }
    func cancel() { cancelled = true; current?.delegate = nil; current = nil; relay = nil; images = [:] }
    func image(near time: Double, duration: Double) -> UIImage? {
        guard duration > 0, !images.isEmpty else { return nil }
        let slot = Int((time / duration * Double(Self.count)).rounded(.down))
        let candidates = images.keys.sorted { abs($0 - slot) < abs($1 - slot) }
        return candidates.first.flatMap { images[$0] }
    }
    private func next() {
        guard !cancelled, index < Self.count, duration > 0, let media = make() else { return }
        let relay = ThumbnailRelay { [weak self] image in
            guard let self, !self.cancelled else { return }
            if let image { self.images[self.index] = UIImage(cgImage: image) }
            self.index += 1; self.current = nil; self.next()
        }
        let thumbnailer = VLCMediaThumbnailer(media: media, delegate: relay, andVLCLibrary: nil)
        thumbnailer.thumbnailWidth = 240; thumbnailer.thumbnailHeight = 0
        thumbnailer.snapshotPosition = Float((Double(index) + 0.5) / Double(Self.count))
        self.relay = relay; current = thumbnailer
        thumbnailer.fetchThumbnail()
    }
}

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
