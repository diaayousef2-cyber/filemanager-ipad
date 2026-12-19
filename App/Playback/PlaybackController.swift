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
    /// The VLC player shown and heard.
    @Published private(set) var vlc: VLCMediaPlayer?
    /// VLC's two picture slots: the player shown, and while a loop runs seamlessly a second player
    /// of the same file waiting paused at the loop's start, its first picture already decoded.
    /// Each keeps its own view, so nothing moves on screen when they trade places.
    @Published private(set) var vlcSlots: [VLCMediaPlayer?] = [nil, nil]
    @Published private(set) var vlcFront = 0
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
    /// Repeat and Play Next decide whether the item loops itself: the loop follows at once.
    @Published var repeatMode = PlaybackRepeat.off { didSet { if repeatMode != oldValue { syncLoop() } } }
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
    @Published var playNext = true { didSet { if playNext != oldValue { syncLoop() } } }
    /// Previous (-1) or next (1) item, for remote commands and keyboard shortcuts.
    var navigate: ((Int) -> Void)?
    /// Called for direct user actions so a linked workspace can mirror them.
    var intent: ((PlaybackIntent) -> Void)?

    private(set) var asset: AVURLAsset?
    let vault: VaultStore
    var privateMedia: Bool { file.entry.vaultID != nil }
    private var loader: EncryptedAssetLoader?
    private var server: LocalStreamServer?
    private var streamURL: URL?
    private var vlcRelay: VLCRelay?
    private var timeObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    /// The item playing now (a loop plays copies of the file one after another) and what watches it.
    private(set) var currentItem: AVPlayerItem?
    private var itemObservations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    /// Repeat one and A–B loops: the queue player always holds the next pass, ready at its start,
    /// so it goes on without a pause (no seek at the loop point).
    private var looper: AVPlayerLooper?
    /// The loop in place now (VLC: its own A–B loop), compared with what is wanted.
    private var loopApplied: LoopRange?
    private var lastLoopCheck = 0.0
    /// When a loop last changed: the queue player may stop for a moment then, which is no pause.
    private var loopChangedAt = -Double.infinity
    /// The waiting VLC player of a seamless loop, and whether its first picture is ready.
    private var vlcSpare: VLCMediaPlayer?
    private var spareRelay: VLCSpareRelay?
    private var spareReady = false
    private var seamlessVLC = false
    /// A spare that could not open: this item loops with VLC's own A–B loop instead.
    private var seamlessFailed = false
    private var vlcStreams: [ObjectIdentifier: EncryptedInputStream] = [:]
    private var slotViews: [Int: WeakView] = [:]
    struct WeakView { weak var view: UIView? }
    /// Settings → Media → Seamless VLC Loops (a second decoder per looping VLC item).
    static let seamlessVLCKey = "seamlessVLCLoops"
    /// Spares alive in the whole app: past four, loops use VLC's own A–B loop (decoders are limited).
    private static var spares = 0
    /// The edits' video composition, given to every copy a loop plays.
    private var composition: AVVideoComposition?
    /// Audio and subtitle tracks chosen by hand, chosen again on every copy a loop plays.
    var selections: [AVMediaCharacteristic: (group: AVMediaSelectionGroup, option: AVMediaSelectionOption?)] = [:]
    /// Seeks that take longer than this are given up on, so the timeline never stops following.
    private var seekToken = 0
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
        loop = state.loop.flatMap { $0.start.isFinite && $0.start >= 0 && ($0.end.map { $0.isFinite && $0 > 0 } ?? true) ? $0 : nil }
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
        let item = makeItem(asset)
        // A queue player: a loop lines up the next pass behind the current one.
        let player = AVQueuePlayer(items: [item])
        player.actionAtItemEnd = .none
        player.allowsExternalPlayback = airPlayAllowed
        player.audiovisualBackgroundPlaybackPolicy = !privateMedia && file.entry.kind == .audio ? .continuesIfPossible : .automatic
        player.isMuted = muted
        self.player = player
        observeNative(player)
        adopt(item)
        if restoreSeconds > 0, duration > 0 {
            await player.seek(to: CMTime(seconds: min(restoreSeconds, duration), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation(); guard !stopped else { return }
        }
        positionTrusted = true
        applyEdits()
        loadTracks()
        syncLoop()
        if wantsPlay && !suspended { play(user: false) } else { MediaSession.shared.changed(self) }
    }

    /// A playable item of the file with the playback settings and the edits' look.
    private func makeItem(_ asset: AVURLAsset) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        if !streamed { item.preferredForwardBufferDuration = 6 }
        item.videoComposition = composition
        return item
    }

    private func observeNative(_ player: AVQueuePlayer) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.timeChanged(time.seconds) }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            let owner = self; onMain { owner?.statusChanged(status) }
        })
        // A loop moves on to its next pass: that copy is the one to watch now.
        observations.append(player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            let item = player.currentItem
            let owner = self; onMain { owner?.adopt(item) }
        })
        // Item notifications are matched to the item playing now (loop passes come and go).
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated { guard let self, let item, item === self.currentItem else { return }; self.itemEnded() }
        })
        notificationTokens.append(center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, let item, item === self.currentItem, !self.stopped else { return }
                self.error = message ?? "Playback stopped unexpectedly."; self.pause(user: false)
            }
        })
    }

    /// Watches the item playing now: its failure, what has loaded, its picture size; gives it the
    /// subtitle output and the tracks chosen by hand.
    private func adopt(_ item: AVPlayerItem?) {
        guard item !== currentItem, !stopped else { return }
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        if let legible, let old = currentItem, old.outputs.contains(legible) { old.remove(legible) }
        currentItem = item
        guard let item else { return }
        observedEnd = false
        itemObservations.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed, message = item.error?.localizedDescription
            let owner = self; onMain { guard let owner, failed, !owner.stopped, item === owner.currentItem else { return }; owner.error = message ?? "Apple's decoder could not play this file. Try VLC."; owner.pause(user: false) }
        })
        itemObservations.append(item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            let end = item.loadedTimeRanges.map { $0.timeRangeValue.end.seconds }.filter(\.isFinite).max() ?? 0
            let owner = self; onMain { guard let owner, abs(owner.clock.buffered - end) >= 0.5 else { return }; owner.clock.buffered = end }
        })
        itemObservations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            // A pass not yet decoding reports zero: the picture keeps its known shape meanwhile.
            guard size.width > 0, size.height > 0 else { return }
            let owner = self; onMain { if owner?.videoSize != size { owner?.videoSize = size } }
        })
        if let legible, !item.outputs.contains(legible) { item.add(legible) }
        for choice in selections.values { item.select(choice.option, in: choice.group) }
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        guard !stopped, !usingVLC else { return }
        let nowWaiting = status == .waitingToPlayAtSpecifiedRate
        if nowWaiting != waiting { waiting = nowWaiting }
        // Paused by the system (the app left without Picture in Picture, a route change):
        // the controls and the Lock Screen follow instead of claiming to play.
        let now = player?.currentTime().seconds ?? 0
        let atEnd = duration > 0 && now.isFinite && now >= duration - 0.3
        // A loop being put in place or taken away can stop the queue player for a moment: it plays on.
        if status == .paused, playing, wantsPlay, !suspended, CACurrentMediaTime() - loopChangedAt < 1 {
            player?.playImmediately(atRate: effectiveRate); return
        }
        if status == .paused, playing, !seeking, pendingSeek == nil, !scrubbing, !observedEnd, !atEnd, player?.rate == 0 {
            playing = false; wantsPlay = false; boosted = false
            if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
            MediaSession.shared.changed(self)
        }
    }

    /// The item playing now reached its end (or a loop pass reached the loop's end).
    private func itemEnded() {
        guard !stopped, !observedEnd else { return }
        // A loop pass: the next one is already playing from the loop's start.
        if looper != nil { if loopApplied?.full == true { ResumeCenter.shared.finished(file.entry) }; return }
        // The loop was asked for at the very last moment: start it from here.
        if let wanted = wantedLoop() {
            if wanted.full { ResumeCenter.shared.finished(file.entry) }
            jumpBack(to: wanted.start); syncLoop(); return
        }
        observedEnd = true
        ResumeCenter.shared.finished(file.entry)
        pause(user: false); ended?()
    }

    private func startVLC() {
        teardownNative()
        let vlc = VLCMediaPlayer()
        vlc.timeChangeUpdateInterval = 0.25
        let relay = VLCRelay(owner: self); vlcRelay = relay; vlc.delegate = relay
        vlc.media = makeVLCMedia(for: vlc, start: nil, paused: false)
        self.vlc = vlc
        vlcSlots = [vlc, nil]; vlcFront = 0
        if let view = slotViews[0]?.view { vlc.drawable = view }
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

    /// The file as VLC media for `player`: a private file through its own decrypting stream.
    /// `start` and `paused` prepare a seamless loop's spare: it opens at `start`, decodes the
    /// first picture and waits.
    private func makeVLCMedia(for player: VLCMediaPlayer, start: Double?, paused: Bool) -> VLCMedia? {
        let media: VLCMedia?
        if let streamURL { media = VLCMedia(url: streamURL) }
        else if let reader = file.reader {
            let stream = EncryptedInputStream(reader: reader)
            vlcStreams[ObjectIdentifier(player)] = stream
            media = VLCMedia(stream: stream)
        } else if let url = file.url { media = VLCMedia(url: url) }
        else { media = nil }
        if let start, start > 0.001 { media?.addOption(":start-time=" + String(format: "%.3f", start)) }
        if paused { media?.addOption(":start-paused") }
        return media
    }

    /// A slot's view (`VLCSlotView`), where its player draws.
    func attach(view: UIView, slot: Int) {
        slotViews[slot] = WeakView(view: view)
        if let player = vlcSlots[slot], player.drawable as? UIView !== view { player.drawable = view }
    }

    private func release(_ player: VLCMediaPlayer) {
        player.delegate = nil; player.stop(); player.drawable = nil
        vlcStreams.removeValue(forKey: ObjectIdentifier(player))?.close()
        if let slot = vlcSlots.firstIndex(where: { $0 === player }) { vlcSlots[slot] = nil }
    }

    private func teardownNative() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }; timeObserver = nil
        looper?.disableLooping(); looper = nil; loopApplied = nil
        observations.forEach { $0.invalidate() }; observations.removeAll()
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }; notificationTokens.removeAll()
        teardownTracks()
        currentItem = nil
        if let queue = player as? AVQueuePlayer { queue.pause(); queue.removeAllItems() } else { player?.pause(); player?.replaceCurrentItem(with: nil) }
        player = nil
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
        dropSpare(); seamlessVLC = false
        if let vlc { release(vlc) }
        vlc = nil; vlcRelay = nil; loopApplied = nil
        vlcStreams.values.forEach { $0.close() }; vlcStreams.removeAll()
        vlcSlots = [nil, nil]; vlcFront = 0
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
        // A scrub whose end never came (its timeline went away under the finger) ends here.
        if scrubbing { scrubbing = false; scrubRate = 1 }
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
        seekToken &+= 1
        let token = seekToken
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            let owner = self
            onMain {
                guard let owner, !owner.stopped, owner.seekToken == token, owner.seeking else { return }; owner.seeking = false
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
        // A starved decoder (many videos at once) can hold a seek for long: after three seconds
        // the timeline follows the player again and later seeks go ahead.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.seeking, self.seekToken == token else { return }
                self.seeking = false
                if self.pendingSeek != nil { self.drainSeek() } else if !self.scrubbing { self.finishSeek() }
            }
        }
    }

    private func finishSeek() { if resumeAfterSeek { resumeAfterSeek = false; play(user: false) } }

    // MARK: Loops (A–B, repeat one)

    func toggleLoop() {
        guard duration > 0, !stopped else { return }
        loop = ABLoop.next(loop, at: seconds, duration: duration)
        syncLoop()
    }
    func clearLoop() { loop = nil; syncLoop() }
    /// A saved loop (picture groups), applied once the media's length is known.
    func setLoop(_ value: ABLoop?) { loop = value; syncLoop() }

    /// A stretch played over and over: A–B, or the whole item (`full`) when it repeats itself.
    struct LoopRange: Equatable {
        var start: Double
        var end: Double
        var full: Bool
    }

    /// The loop playback should run now: a complete A–B loop, else the whole item when the stage
    /// says it plays itself again (repeat one, Play Next off, a picture with nothing else to play).
    private func wantedLoop() -> LoopRange? {
        guard duration > 0 else { return nil }
        if let loop, let end = loop.end {
            let start = min(max(0, loop.start), duration), stop = min(max(0, end), duration)
            if stop - start >= ABLoop.minimumLength { return LoopRange(start: start, end: stop, full: false) }
        }
        return loopsItself() ? LoopRange(start: 0, end: duration, full: true) : nil
    }

    /// Puts the wanted loop in place, if it changed. Apple's decoder: a looper keeps the next pass
    /// ready behind the current one, so the loop point has no seek and no pause. VLC: its own A–B
    /// loop, which jumps inside the decoder without stopping.
    func syncLoop() {
        guard !stopped, duration > 0 else { return }
        lastLoopCheck = CACurrentMediaTime()
        if let vlc { syncVLCLoop(vlc); return }
        guard let queue = player as? AVQueuePlayer, let asset else { return }
        let wanted = wantedLoop()
        guard wanted != loopApplied || (wanted != nil && looper == nil) else { return }
        loopChangedAt = CACurrentMediaTime()
        defer { if wantsPlay, !suspended, playing, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) } }
        // Whatever loop ran before ends: the item playing now carries on to the file's end.
        if let looper { looper.disableLooping(); self.looper = nil }
        for item in queue.items() where item !== queue.currentItem { queue.remove(item) }
        queue.currentItem?.forwardPlaybackEndTime = .invalid
        queue.actionAtItemEnd = .none
        loopApplied = wanted
        guard let wanted else { return }
        let range = wanted.full ? CMTimeRange.invalid :
            CMTimeRange(start: CMTime(seconds: wanted.start, preferredTimescale: 600), end: CMTime(seconds: wanted.end, preferredTimescale: 600))
        // The pass playing now ends at B; the copies behind it start ready at A.
        if !wanted.full { queue.currentItem?.forwardPlaybackEndTime = range.end }
        looper = AVPlayerLooper(player: queue, templateItem: makeItem(asset), timeRange: range, existingItemsOrdering: .loopingItemsFollowExistingItems)
    }

    private var seamlessAllowed: Bool {
        (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true) && !seamlessFailed && (vlcSpare != nil || Self.spares < 4)
    }

    /// VLC's loop. Seamless (A–B loops only): a second player waits paused at the loop's start with its first
    /// picture decoded and takes over at the loop's end (`swapVLC`), so VLC never has to seek and
    /// decode at the loop point. Otherwise VLC's own A–B loop, which turns a moment before the
    /// file's very end (VLC stops there).
    private func syncVLCLoop(_ vlc: VLCMediaPlayer) {
        var wanted = wantedLoop()
        // Only A–B loops use the second player.
        if let wanted, !wanted.full, seamlessAllowed {
            guard !seamlessVLC || wanted != loopApplied else { return }
            if !seamlessVLC { _ = vlc.resetABLoop() }
            seamlessVLC = true; loopApplied = wanted
            vlc.timeChangeUpdateInterval = 0.04
            prepareSpare(at: wanted.start)
            return
        }
        if seamlessVLC { dropSpare(); seamlessVLC = false; loopApplied = nil; vlc.timeChangeUpdateInterval = 0.25 }
        // Repeating the whole item: VLC plays to the end and starts again (the stream reopens),
        // which never fights its opening; an A–B loop uses VLC's own loop.
        if wanted?.full == true { wanted = nil }
        guard wanted != loopApplied else { return }
        loopApplied = wanted
        if let wanted {
            _ = vlc.setABLoopFrom(VLCTime(number: NSNumber(value: Int64(wanted.start * 1000))), to: VLCTime(number: NSNumber(value: Int64(wanted.end * 1000))))
        } else { _ = vlc.resetABLoop() }
    }

    /// Opens a second, silent player of the file at `start` in the free slot: it decodes the first
    /// picture and waits paused.
    private func prepareSpare(at start: Double) {
        dropSpare()
        guard vlc != nil, !stopped, let slot = vlcSlots.firstIndex(where: { $0 == nil }) else { return }
        let spare = VLCMediaPlayer()
        spare.timeChangeUpdateInterval = 0.25
        let relay = VLCSpareRelay(owner: self); spare.delegate = relay
        guard let media = makeVLCMedia(for: spare, start: start, paused: true) else { return }
        spare.media = media
        spare.audio?.isMuted = true
        vlcSlots[slot] = spare
        if let view = slotViews[slot]?.view { spare.drawable = view }
        vlcSpare = spare; spareRelay = relay; spareReady = false
        Self.spares += 1
        applyVLCColors(spare)
        spare.play()
    }

    private func dropSpare() {
        guard let spare = vlcSpare else { return }
        vlcSpare = nil; spareRelay = nil; spareReady = false
        Self.spares = max(0, Self.spares - 1)
        release(spare)
    }

    fileprivate func spareForRelay(_ relay: VLCSpareRelay?) -> VLCMediaPlayer? { relay != nil && relay === spareRelay ? vlcSpare : nil }

    fileprivate func spareState(_ player: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        guard !stopped, player === vlcSpare else { return }
        switch state {
        case .paused: spareReady = true; player.audio?.isMuted = true
        case .playing:
            // Opened playing after all: it waits where it is (a few frames past the start at most).
            player.audio?.isMuted = true; player.pause(); spareReady = true
        case .error, .stopped:
            // This item loops with VLC's own A–B loop from now on.
            dropSpare(); seamlessFailed = true; seamlessVLC = false; loopApplied = nil
            if let vlc { vlc.timeChangeUpdateInterval = 0.25; syncVLCLoop(vlc) }
        default: break
        }
    }

    /// The loop's end: the waiting player plays on from the loop's start in its own slot, and the
    /// one that reached the end is let go and opened again as the next spare.
    @discardableResult private func swapVLC() -> Bool {
        guard seamlessVLC, let spare = vlcSpare, spareReady, let old = vlc, let range = loopApplied,
              let slot = vlcSlots.firstIndex(where: { $0 === spare }) else { return false }
        vlcSpare = nil; spareRelay = nil; spareReady = false
        Self.spares = max(0, Self.spares - 1)
        spare.timeChangeUpdateInterval = 0.04
        spare.rate = effectiveRate
        spare.audio?.isMuted = muted
        if wantsPlay && !suspended { spare.play() }
        spare.delegate = vlcRelay
        old.delegate = nil; old.audio?.isMuted = true
        vlcFront = slot; vlc = spare
        observedEnd = false
        clock.seconds = range.start; updateSubtitle()
        if range.full { ResumeCenter.shared.finished(file.entry) }
        applyVLCChoices(spare)
        // The picture that ended stays a moment under the new one, then its player goes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { old.delegate = nil; old.stop(); return }
                self.release(old)
                if !self.stopped, self.seamlessVLC, self.loopApplied == range, self.vlcSpare == nil { self.prepareSpare(at: range.start) }
            }
        }
        return true
    }

    /// Back to the start of a loop while playing on.
    private func jumpBack(to start: Double) {
        guard let player, !stopped else { return }
        observedEnd = false
        clock.seconds = start; updateSubtitle()
        player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if wantsPlay, player.rate == 0 { player.playImmediately(atRate: effectiveRate) }
    }

    // MARK: Time

    private func timeChanged(_ value: Double) {
        guard !stopped, positionTrusted, !scrubbing, !seeking, pendingSeek == nil, value.isFinite else { return }
        clock.seconds = max(0, value)
        updateSubtitle()
        // Whether the item loops itself can change without a word to this controller (it became a
        // picture, its queue changed): checked once a second.
        if CACurrentMediaTime() - lastLoopCheck > 1 { syncLoop() }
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
                // A loop that reached the very end: the spare takes over, or VLC opens the file again.
                if wantsPlay, wantedLoop() != nil {
                    if swapVLC() { break }
                    ResumeCenter.shared.finished(file.entry)
                    if !seamlessVLC { loopApplied = nil }
                    vlc.play(); break
                }
                observedEnd = true; playing = false; wantsPlay = false
                ResumeCenter.shared.finished(file.entry); ended?()
            }
        case .error: error = "VLC could not decode this file."; playing = false; waiting = false
        default: break
        }
        let nowSeekable = vlc.isSeekable
        if nowSeekable != seekable, vlcHasPlayed || state == .playing { seekable = nowSeekable }
        // Without an index VLC cannot go to a remembered place: its own clock is the truth.
        if state == .playing, restoreSeconds == 0 || !vlc.isSeekable { positionTrusted = true }
        if state == .playing, loopApplied == nil { syncLoop() }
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
        if CACurrentMediaTime() - lastLoopCheck > 1 { syncLoop() }
        // A seamless loop's end, a frame or two early: the time it takes the spare to show.
        if seamlessVLC, playing, !scrubbing, let range = loopApplied, reported >= range.end - 0.08 {
            if !swapVLC(), !range.full, reported >= range.end { vlc.time = VLCTime(number: NSNumber(value: Int64(range.start * 1000))) }
        }
        if playing, positionTrusted { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration) }
    }

    private func restoreVLCIfReady() {
        guard !vlcRestored, let vlc, vlc.isSeekable, duration > 0 else { return }
        vlcRestored = true
        if restoreSeconds > 0 { vlc.time = VLCTime(number: NSNumber(value: Int64(min(restoreSeconds, duration) * 1000))); restoredAt = Date() }
        positionTrusted = true
        vlc.rate = effectiveRate
        syncLoop()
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
        if captured.visualIdentity {
            guard composition != nil else { return }
            setComposition(nil); return
        }
        filterTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150)); try captured.validate(duration: duration)
                let composition = try await VideoRendering.composition(asset: asset, edits: captured)
                try Task.checkCancellation(); guard !stopped, !usingVLC else { return }
                setComposition(composition)
                if !playing { await player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    /// The edits' look on the item playing now and on every pass a loop will play.
    private func setComposition(_ value: AVVideoComposition?) {
        composition = value
        currentItem?.videoComposition = value
        if looper != nil { loopApplied = nil; syncLoop() }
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
        applyVLCColors(vlc)
        if let vlcSpare { applyVLCColors(vlcSpare) }
        vlc.audio?.isMuted = muted
        MediaSession.shared.changed(self)
    }
    private func applyVLCColors(_ player: VLCMediaPlayer) {
        player.adjustFilter.isEnabled = edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1
        player.adjustFilter.contrast.value = NSNumber(value: edits.contrast)
        player.adjustFilter.brightness.value = NSNumber(value: 1 + edits.brightness); player.adjustFilter.saturation.value = NSNumber(value: edits.saturation)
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
        state.repeatMode = repeatMode; state.shuffle = shuffle; state.playNext = playNext; state.usingVLC = usingVLC; state.loop = loop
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

/// Events of a seamless loop's waiting player, handled like `VLCRelay`'s on a later main-queue turn.
final class VLCSpareRelay: NSObject, VLCMediaPlayerDelegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    init(owner: PlaybackController) { self.owner = owner }
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { if let owner = self?.owner, let player = owner.spareForRelay(self) { owner.spareState(player, newState) } }
        }
    }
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
