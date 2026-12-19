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

/// One media item's playback, with Apple's decoder (AVFoundation) or VLC.
///
/// Loops (A–B, and an item that repeats itself) never pause at the loop point. Apple's decoder
/// keeps copies of the file queued behind the one playing, each already waiting at the loop's
/// start; the playing copy ends at the loop's end and the queue moves on into the next. VLC keeps
/// a second player paused at the loop's start with its picture shown; at the loop's end it plays
/// on from there and the one that reached the end waits at the start in its place.
@MainActor final class PlaybackController: ObservableObject {
    static let rates: [Float] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    let file: OpenFile
    let clock = PlaybackClock()
    var seconds: Double { clock.seconds }
    @Published private(set) var player: AVPlayer?
    /// The VLC player shown and heard.
    @Published private(set) var vlc: VLCMediaPlayer?
    /// VLC's two picture slots: the player shown, and while a loop runs a second player of the same
    /// file waiting at the loop's start. Each keeps its own view; trading places only shows the
    /// other view, so nothing moves on screen.
    @Published private(set) var vlcSlots: [VLCMediaPlayer?] = [nil, nil]
    @Published private(set) var usingVLC = false
    @Published private(set) var duration = 0.0
    /// The person's intent: the play/pause button and the lock-screen state follow it.
    @Published private(set) var playing = false
    /// Playback has waited a moment for data or a seek (shorter waits are not shown).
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
    // Picture in Picture (PlayerSurface).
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
    private var timeObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    /// The copy of the file playing now and what watches it.
    private(set) var currentItem: AVPlayerItem?
    private var itemObservations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []

    // Loops.
    /// The loop in place now, compared with what is wanted.
    private var loopApplied: LoopRange?
    private var lastLoopCheck = 0.0
    /// Apple's decoder: the copies of the file this player owns (the one playing and the passes
    /// queued behind it), where the queued ones wait, and which of them already wait there.
    private var ownedItems: [AVPlayerItem] = []
    private var passStart: Double?
    private var readyPasses: Set<ObjectIdentifier> = []
    private var passObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    /// VLC: the player waiting at the loop's start, where it waits, and how far it got.
    private var vlcSpare: VLCMediaPlayer?
    private var spareCue: Double?
    private var spareOpened = false
    private var spareSettling = false
    private var spareReady = false
    private var spareAttempts = 0
    private var spareWatch: DispatchWorkItem?
    private var seamlessVLC = false
    /// Waiting players that failed for this item: after two, its loops seek instead.
    private var spareFailures = 0
    /// VLC's own A–B loop (seeks back at B), used when no player waits.
    private var vlcABLoop: LoopRange?
    /// The timed turn at the loop's end, and VLC's last time report (it reports four times a second).
    private var turnWork: DispatchWorkItem?
    private var lastReport: (seconds: Double, at: CFTimeInterval)?
    private var relays: [ObjectIdentifier: VLCRelay] = [:]
    private var vlcStreams: [ObjectIdentifier: EncryptedInputStream] = [:]
    private var slotViews: [Int: WeakView] = [:]
    private var frontSlot = 0
    struct WeakView { weak var view: UIView? }
    /// Settings → Media → Seamless VLC Loops (a second decoder per looping VLC item).
    static let seamlessVLCKey = "seamlessVLCLoops"
    /// Waiting players alive in the whole app: past four, loops seek instead (decoders are limited).
    private static var spares = 0

    // VLC pictures while paused.
    /// A frame step is drawing the picture of a seek; the scrub position waiting for the next one.
    private var frameBusy = false
    private var frameToken = 0
    private var scrubTarget: Double?
    /// VLC failures after playing, recovered with a fresh player at the same place.
    private var recoveries = 0

    /// The edits' video composition, given to every copy a loop plays.
    private var composition: AVVideoComposition?
    /// Audio and subtitle tracks chosen by hand, chosen again on every copy a loop plays.
    var selections: [AVMediaCharacteristic: (group: AVMediaSelectionGroup, option: AVMediaSelectionOption?)] = [:]
    private var seekToken = 0
    private var waitWork: DispatchWorkItem?
    private var audioObservers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false
    private var filterTask: Task<Void, Never>?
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
        // A queue player: a loop lines up its next passes behind the one playing.
        let player = AVQueuePlayer(items: [item])
        player.actionAtItemEnd = .none
        player.allowsExternalPlayback = airPlayAllowed
        player.audiovisualBackgroundPlaybackPolicy = !privateMedia && file.entry.kind == .audio ? .continuesIfPossible : .automatic
        player.isMuted = muted
        self.player = player
        ownedItems = [item]
        observeNative(player)
        adopt(item)
        if restoreSeconds > 0, duration > 0 {
            await player.seek(to: Self.time(min(restoreSeconds, duration)), toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation(); guard !stopped else { return }
        }
        positionTrusted = true
        applyEdits()
        loadTracks()
        syncLoop()
        if wantsPlay && !suspended { play(user: false) } else { MediaSession.shared.changed(self) }
    }

    /// A playable copy of the file with the playback settings, the edits' look and the tracks chosen.
    private func makeItem(_ asset: AVURLAsset) -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        if !streamed { item.preferredForwardBufferDuration = 6 }
        item.videoComposition = composition
        for choice in selections.values { item.select(choice.option, in: choice.group) }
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
        // Item notifications concern this player's own copies only (other players post them too).
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated { guard let self, let item, self.owns(item) else { return }; self.itemEnded(item) }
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

    private func owns(_ item: AVPlayerItem) -> Bool { item === currentItem || ownedItems.contains { $0 === item } }

    /// Watches the copy playing now: its failure, what has loaded, its picture size; gives it the
    /// subtitle output. The copy that played before goes back to wait at the loop's start.
    private func adopt(_ item: AVPlayerItem?) {
        guard item !== currentItem, !stopped else { return }
        let previous = currentItem
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        if let legible, let previous, previous.outputs.contains(legible) { previous.remove(legible) }
        currentItem = item
        if let item {
            observedEnd = false
            readyPasses.remove(ObjectIdentifier(item))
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
        }
        guard let queue = player as? AVQueuePlayer else { return }
        if let previous, !queue.items().contains(previous) { passFinished(previous, in: queue) }
        updateItemEndAction(queue)
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        guard !stopped, !usingVLC else { return }
        setWaiting(status == .waitingToPlayAtSpecifiedRate)
        // Paused by the system (the app left without Picture in Picture, a route change):
        // the controls and the Lock Screen follow instead of claiming to play.
        let now = player?.currentTime().seconds ?? 0
        let end = loopApplied.map { $0.full ? duration : $0.end } ?? duration
        let atEnd = end > 0 && now.isFinite && now >= end - 0.3
        if status == .paused, playing, !seeking, pendingSeek == nil, !scrubbing, !observedEnd, !atEnd, player?.rate == 0 {
            playing = false; wantsPlay = false; boosted = false
            if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
            MediaSession.shared.changed(self)
        }
    }

    /// A copy reached its end: the item's end, or a loop pass's end (the loop goes on).
    private func itemEnded(_ item: AVPlayerItem) {
        guard !stopped, !observedEnd, !scrubbing, let queue = player as? AVQueuePlayer else { return }
        // A loop asked for at the very last moment starts from here.
        if loopApplied == nil, wantedLoop() != nil { syncLoop() }
        guard let loop = loopApplied else {
            guard item === queue.currentItem else { return }
            observedEnd = true
            ResumeCenter.shared.finished(file.entry)
            pause(user: false); ended?()
            return
        }
        if loop.full { ResumeCenter.shared.finished(file.entry) }
        if queue.actionAtItemEnd == .advance, queue.items().contains(where: { $0 !== item }) {
            // The queue moves on into the waiting pass by itself; a moment later it must have.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped, let queue = self.player as? AVQueuePlayer, queue.currentItem === item, let loop = self.loopApplied else { return }
                    let at = item.currentTime().seconds
                    guard !at.isFinite || at >= (loop.full ? self.duration : loop.end) - 0.15 else { return }
                    self.loopBack(queue, to: loop.start)
                }
            }
            return
        }
        guard item === queue.currentItem else { return }
        loopBack(queue, to: loop.start)
    }

    private func startVLC() {
        teardownNative()
        // Opened at the remembered place: no picture of the file's start first.
        let vlc = makeVLCPlayer(start: restoreSeconds > 0.5 ? restoreSeconds : nil, paused: false)
        self.vlc = vlc
        vlcSlots = [vlc, nil]; setFront(0)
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

    /// A VLC player of the file, its events relayed to this controller.
    private func makeVLCPlayer(start: Double?, paused: Bool) -> VLCMediaPlayer {
        let player = VLCMediaPlayer()
        player.timeChangeUpdateInterval = 0.25
        let relay = VLCRelay(owner: self, player: player)
        relays[ObjectIdentifier(player)] = relay; player.delegate = relay
        player.media = makeVLCMedia(for: player, start: start, paused: paused)
        return player
    }

    /// The file as VLC media for `player`: a private file through its own decrypting stream.
    /// `start` opens it there; `paused` stops at the first picture (a loop's waiting player).
    private func makeVLCMedia(for player: VLCMediaPlayer, start: Double?, paused: Bool) -> VLCMedia? {
        let media: VLCMedia?
        if let streamURL { media = VLCMedia(url: streamURL) }
        else if let reader = file.reader {
            let stream = EncryptedInputStream(reader: reader)
            vlcStreams.updateValue(stream, forKey: ObjectIdentifier(player))?.retire()
            media = VLCMedia(stream: stream)
        } else if let url = file.url { media = VLCMedia(url: url) }
        else { media = nil }
        if let start, start > 0.001 { media?.addOption(":start-time=" + String(format: "%.3f", start)) }
        if paused { media?.addOption(":start-paused") }
        return media
    }

    /// The file opened again in `vlc` at `start`, playing: after VLC stopped at the end (it can
    /// only play on by opening the file again). New media, so no option of the first opening
    /// (its start) applies again.
    private func reopenVLC(_ vlc: VLCMediaPlayer, at start: Double) {
        vlc.media = makeVLCMedia(for: vlc, start: start > 0.05 ? start : nil, paused: false)
        vlcRestored = true; restoredAt = nil; positionTrusted = true
        observedEnd = false; lastReport = nil
        clock.seconds = start; updateSubtitle()
        vlc.rate = effectiveRate
        vlc.play()
    }

    /// A slot's view (`VLCSlotView`), where its player draws. Only the front slot shows.
    func attach(view: UIView, slot: Int) {
        slotViews[slot] = WeakView(view: view)
        let alpha: CGFloat = slot == frontSlot ? 1 : 0
        if view.alpha != alpha { view.alpha = alpha }
        if let player = vlcSlots[slot], player.drawable as? UIView !== view { player.drawable = view }
    }

    /// Shows the slot of the player now in front, in the same instant it takes over.
    private func setFront(_ slot: Int) {
        frontSlot = slot
        for (index, held) in slotViews { held.view?.alpha = index == slot ? 1 : 0 }
    }

    private func release(_ player: VLCMediaPlayer) {
        let id = ObjectIdentifier(player)
        player.delegate = nil; relays[id] = nil
        player.stop(); player.drawable = nil
        vlcStreams.removeValue(forKey: id)?.retire()
        if let slot = vlcSlots.firstIndex(where: { $0 === player }) { vlcSlots[slot] = nil }
    }

    private func teardownNative() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }; timeObserver = nil
        observations.forEach { $0.invalidate() }; observations.removeAll()
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        passObservations.values.forEach { $0.invalidate() }; passObservations.removeAll()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }; notificationTokens.removeAll()
        teardownTracks()
        currentItem = nil; ownedItems.removeAll(); readyPasses.removeAll(); passStart = nil; loopApplied = nil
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
        usingVLC = false; seekable = true; setWaiting(false); error = nil
        Task { [weak self] in
            guard let self else { return }
            do { try await self.startNative(asset) } catch is CancellationError {} catch { if !self.stopped { self.error = error.localizedDescription } }
        }
    }

    private func teardownVLC() {
        cancelTurn(); dropSpare(); seamlessVLC = false; vlcABLoop = nil
        if let vlc { release(vlc) }
        vlc = nil; loopApplied = nil; lastReport = nil
        frameBusy = false; scrubTarget = nil
        vlcStreams.values.forEach { $0.retire() }; vlcStreams.removeAll(); relays.removeAll()
        vlcSlots = [nil, nil]; frontSlot = 0
        loadVLCTracksReset()
    }

    /// VLC failed after playing (a read error, a decoder that gave up): a fresh player opens the
    /// file again where it was. Only repeated failures reach the person.
    private func recoverVLC() -> Bool {
        guard vlcHasPlayed, recoveries < 3, !stopped else { return false }
        recoveries += 1
        let resume = wantsPlay
        restoreSeconds = seconds
        teardownVLC(); wantsPlay = resume; startVLC()
        return true
    }

    func stop() {
        guard !stopped else { return }
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        ResumeCenter.shared.flush()
        stopped = true
        stopPictureInPicture()
        MediaSession.shared.unregister(self)
        filterTask?.cancel(); subtitleTask?.cancel(); waitWork?.cancel()
        teardownNative()
        audioObservers.forEach { NotificationCenter.default.removeObserver($0) }; audioObservers.removeAll()
        teardownVLC()
        loader = nil; pendingSeek = nil; ended = nil; navigate = nil; intent = nil
        server?.stop(); server = nil
    }

    /// Waits shorter than a third of a second (a loop's turn, a quick seek) show no spinner.
    private func setWaiting(_ value: Bool) {
        waitWork?.cancel(); waitWork = nil
        guard value else { if waiting { waiting = false }; return }
        guard !waiting else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if let self, !self.stopped { self.waiting = true } } }
        waitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    // MARK: Transport

    private var effectiveRate: Float { boosted ? max(2, rate) : rate }

    func play(user: Bool = true) {
        guard !stopped, !suspended else { return }
        // A scrub whose end never came (its timeline went away under the finger) ends here.
        if scrubbing { scrubbing = false; scrubRate = 1; scrubTarget = nil }
        wantsPlay = true; preparedOnly = false
        if duration > 0, seconds >= duration - 0.05, loop == nil { seek(0) }
        observedEnd = false; playing = true
        if user { resumedFrom = nil }
        Task { try? await PlaybackAudioSession.shared.activate(mixing: MediaSession.shared.mixing(starting: self)) }
        if let vlc {
            // Stopped at the end: VLC plays on only by opening the file again.
            if vlcHasPlayed, vlc.state == .stopped { reopenVLC(vlc, at: seconds < duration - 0.05 ? seconds : 0) }
            else { vlc.rate = effectiveRate; vlc.play() }
        } else { player?.playImmediately(atRate: effectiveRate) }
        MediaSession.shared.changed(self)
        if user { intent?(.play) }
    }

    func pause(user: Bool = true, preservingInterruption: Bool = false) {
        if !preservingInterruption { resumeAfterInterruption = false }
        let was = playing
        wantsPlay = false; player?.pause(); vlc?.pause(); playing = false; boosted = false
        cancelTurn()
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        // Quick pauses and plays do not each write the positions; closing and leaving the app do.
        if was { ResumeCenter.shared.flush(ifOlderThan: 30) }
        MediaSession.shared.changed(self)
        if user { intent?(.pause) }
    }

    func toggle() { if playing { resumeAfterSeek = false; pause() } else { play() } }

    func replay() {
        guard duration > 0, !stopped else { return }
        observedEnd = false
        if let vlc, vlcHasPlayed, vlc.state == .stopped { wantsPlay = true; playing = true; reopenVLC(vlc, at: 0); MediaSession.shared.changed(self); return }
        resumeAfterSeek = true; seek(0); if !scrubbing, !seeking, pendingSeek == nil { finishSeek() }
    }

    func setRate(_ value: Float, user: Bool = true) {
        guard !stopped, value.isFinite else { return }
        rate = min(3, max(0.25, value))
        if playing { if let vlc { vlc.rate = effectiveRate } else { player?.rate = effectiveRate } }
        cancelTurn()
        MediaSession.shared.changed(self)
        if user { intent?(.rate(rate)) }
    }

    /// Holding a finger on the video plays at 2× until it lifts.
    func setBoost(_ value: Bool) {
        guard !stopped, boosted != value else { return }
        boosted = value
        if playing { if let vlc { vlc.rate = effectiveRate } else { player?.rate = effectiveRate } }
        cancelTurn()
    }

    func beginScrub() {
        resumeAfterSeek = playing || resumeAfterSeek
        if !scrubbing { scrubOrigin = seconds }
        wantsPlay = false; player?.pause(); vlc?.pause(); playing = false
        cancelTurn()
        scrubbing = true; scrubRate = 1; observedEnd = false
    }

    /// Dragging the timeline or the picture: the picture itself follows.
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

    func seek(_ requested: Double) {
        guard !stopped, requested.isFinite, duration > 0 else { return }
        var target = min(duration, max(0, requested))
        // A seek past an A–B loop's end lands at its start (while dragging, the finger decides).
        if !scrubbing, let loop = loopApplied { target = LoopTiming.target(target, start: loop.start, end: loop.end, full: loop.full) }
        clock.seconds = target
        updateSubtitle()
        cancelTurn(); lastReport = nil
        if let vlc {
            pendingSeek = nil
            guard vlc.isSeekable else { if !scrubbing { finishSeek() }; return }
            if scrubbing {
                // The picture follows the finger: one seek and its picture at a time, the newest place next.
                scrubTarget = target; drawScrub(vlc)
            } else {
                scrubTarget = nil
                vlc.time = Self.vlcTime(target)
                if !wantsPlay && !resumeAfterSeek { showFrame(vlc) }
                finishSeek()
            }
            return
        }
        pendingSeek = target
        drainSeek()
    }

    /// A paused VLC picture does not redraw after a seek: one frame step draws the new place.
    private func showFrame(_ vlc: VLCMediaPlayer) {
        frameBusy = true; frameToken &+= 1
        let token = frameToken
        vlc.gotoNextFrame()
        // A step that never reports (VLC busy, audio without pictures) frees the next one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated { guard let self, self.frameToken == token, self.frameBusy else { return }; self.frameShown() }
        }
    }

    private func drawScrub(_ vlc: VLCMediaPlayer) {
        guard !frameBusy, let target = scrubTarget else { return }
        scrubTarget = nil
        vlc.time = Self.vlcTime(target)
        showFrame(vlc)
    }

    private func frameShown() {
        frameBusy = false
        if let vlc, scrubTarget != nil { drawScrub(vlc) }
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
        player.seek(to: Self.time(target), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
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
        // A starved decoder (many videos at once) can hold a seek for long: after a second and a
        // half the timeline follows the player again and later seeks go ahead.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, self.seeking, self.seekToken == token else { return }
                self.seeking = false
                if self.pendingSeek != nil { self.drainSeek() } else if !self.scrubbing { self.finishSeek() }
            }
        }
    }

    private func finishSeek() { if resumeAfterSeek { resumeAfterSeek = false; play(user: false) } }

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
    static func vlcTime(_ seconds: Double) -> VLCTime { VLCTime(number: NSNumber(value: Int64((seconds * 1000).rounded()))) }

    // MARK: Loops (A–B, repeat one)

    func toggleLoop() {
        guard duration > 0, !stopped else { return }
        loop = ABLoop.next(loop, at: seconds, duration: duration)
        syncLoop()
    }
    func clearLoop() { loop = nil; syncLoop() }
    /// Fine-tunes the loop: A and/or B moved to these times (the loop stays inside the media and
    /// long enough). Playing inside the new loop goes on without a pause.
    func placeLoop(start: Double? = nil, end: Double? = nil) {
        guard let current = loop, duration > 0, !stopped else { return }
        let placed = current.placing(start: start, end: end, duration: duration)
        guard placed != current else { return }
        loop = placed
        syncLoop()
    }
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

    /// Puts the wanted loop in place when it changed. A copy waits at the loop's start already
    /// while only A is set, so setting B goes back there at once.
    func syncLoop() {
        guard !stopped, duration > 0 else { return }
        lastLoopCheck = CACurrentMediaTime()
        let wanted = wantedLoop()
        let cue = wanted?.start ?? loop.flatMap { $0.end == nil ? min(max(0, $0.start), duration) : nil }
        if let vlc { syncVLCLoop(vlc, wanted: wanted, cue: cue) }
        else if let queue = player as? AVQueuePlayer { syncNativeLoop(queue, wanted: wanted, cue: cue) }
    }

    // MARK: Loops: Apple's decoder

    /// Passes wanted behind the one playing.
    private var passCount: Int {
        guard passStart != nil else { return 0 }
        return LoopTiming.passes(length: loopApplied.map { $0.end - $0.start } ?? .infinity)
    }
    /// Where a pass stops: the A–B loop's end (a whole-item loop plays to the file's end).
    private var passEnd: CMTime { loopApplied.flatMap { $0.full ? nil : Self.time($0.end) } ?? .invalid }

    private func syncNativeLoop(_ queue: AVQueuePlayer, wanted: LoopRange?, cue: Double?) {
        guard let asset else { return }
        let waiting = Array(queue.items().dropFirst())
        let count = cue == nil ? 0 : LoopTiming.passes(length: wanted.map { $0.end - $0.start } ?? .infinity)
        guard wanted != loopApplied || cue != passStart || waiting.count != count else { return }
        loopApplied = wanted
        if cue != passStart || waiting.count > count {
            for item in waiting { dropPass(item, from: queue) }
        }
        passStart = cue
        if let cue { while queue.items().count - 1 < count, enqueue(makeItem(asset), in: queue, at: cue, fresh: true) {} }
        let end = passEnd
        for item in queue.items() where item.forwardPlaybackEndTime != end { item.forwardPlaybackEndTime = end }
        updateItemEndAction(queue)
        // B set where playback already is (or past it): back to A now.
        if let wanted, !wanted.full, let now = player?.currentTime().seconds, now.isFinite, now >= wanted.end - 0.02 { loopBack(queue, to: wanted.start) }
    }

    /// Queues `item` behind the others to wait at `start`.
    @discardableResult private func enqueue(_ item: AVPlayerItem, in queue: AVQueuePlayer, at start: Double, fresh: Bool) -> Bool {
        guard queue.canInsert(item, after: nil) else { return false }
        item.forwardPlaybackEndTime = passEnd
        queue.insert(item, after: nil)
        if !ownedItems.contains(where: { $0 === item }) { ownedItems.append(item) }
        cue(item, at: start, fresh: fresh)
        return true
    }

    /// Puts a queued pass at the loop's start. It counts as ready only once its seek has landed, so
    /// the queue never moves on into a pass still somewhere else.
    private func cue(_ item: AVPlayerItem, at start: Double, fresh: Bool) {
        let id = ObjectIdentifier(item)
        readyPasses.remove(id); passObservations.removeValue(forKey: id)?.invalidate()
        // A new copy opens at its start: a loop from the start needs no seek.
        if fresh, start < 0.001 { readyPasses.insert(id); return }
        if item.status == .readyToPlay { seekPass(item, to: start, retry: true); return }
        passObservations[id] = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status != .unknown else { return }
            let owner = self
            onMain { owner?.passLoaded(item, start: start) }
        }
        // Loaded in the meantime: no change will be reported.
        if item.status != .unknown { passLoaded(item, start: start) }
    }

    private func passLoaded(_ item: AVPlayerItem, start: Double) {
        guard let observation = passObservations.removeValue(forKey: ObjectIdentifier(item)) else { return }
        observation.invalidate()
        guard !stopped, let queue = player as? AVQueuePlayer, passStart == start, waits(item, in: queue) else { return }
        if item.status == .readyToPlay { seekPass(item, to: start, retry: true) } else { dropPass(item, from: queue) }
    }

    private func seekPass(_ item: AVPlayerItem, to start: Double, retry: Bool) {
        item.seek(to: Self.time(start), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            let owner = self
            onMain { owner?.passCued(item, at: start, finished: finished, retry: retry) }
        }
    }

    private func passCued(_ item: AVPlayerItem, at start: Double, finished: Bool, retry: Bool) {
        guard !stopped, let queue = player as? AVQueuePlayer, passStart == start, waits(item, in: queue) else { return }
        if finished { readyPasses.insert(ObjectIdentifier(item)); updateItemEndAction(queue) }
        else if retry { seekPass(item, to: start, retry: false) }
    }

    private func waits(_ item: AVPlayerItem, in queue: AVQueuePlayer) -> Bool { item !== queue.currentItem && queue.items().contains(item) }

    private func dropPass(_ item: AVPlayerItem, from queue: AVQueuePlayer) {
        let id = ObjectIdentifier(item)
        readyPasses.remove(id); passObservations.removeValue(forKey: id)?.invalidate()
        if item !== queue.currentItem { queue.remove(item) }
        ownedItems.removeAll { $0 === item }
    }

    /// A pass that played to its end goes back to the end of the queue to wait at the start again
    /// (the same copy, already loaded: no new copy of the file per pass).
    private func passFinished(_ item: AVPlayerItem, in queue: AVQueuePlayer) {
        let id = ObjectIdentifier(item)
        readyPasses.remove(id); passObservations.removeValue(forKey: id)?.invalidate()
        if let start = passStart, item.status == .readyToPlay, queue.items().count - 1 < passCount, enqueue(item, in: queue, at: start, fresh: false) { return }
        ownedItems.removeAll { $0 === item }
    }

    /// The queue moves on by itself only into a pass that waits at the loop's start; otherwise a
    /// copy stays at its end and the end is handled here.
    private func updateItemEndAction(_ queue: AVQueuePlayer) {
        let next = queue.items().dropFirst().first
        let advance = loopApplied != nil && next.map { readyPasses.contains(ObjectIdentifier($0)) } == true
        let action: AVPlayer.ActionAtItemEnd = advance ? .advance : .none
        if queue.actionAtItemEnd != action { queue.actionAtItemEnd = action }
    }

    /// Back to the loop's start now: into the pass waiting there, else by a seek.
    private func loopBack(_ queue: AVQueuePlayer, to start: Double) {
        observedEnd = false
        if let next = queue.items().dropFirst().first, readyPasses.contains(ObjectIdentifier(next)) {
            queue.advanceToNextItem()
            clock.seconds = start; updateSubtitle()
            if wantsPlay, !suspended, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) }
        } else { jumpBack(to: start) }
    }

    /// Back to a loop's start by a seek, playing on.
    private func jumpBack(to start: Double) {
        guard let player, !stopped else { return }
        observedEnd = false
        clock.seconds = start; updateSubtitle()
        pendingSeek = start
        drainSeek()
        if wantsPlay, !suspended, player.rate == 0 { player.playImmediately(atRate: effectiveRate) }
    }

    // MARK: Loops: VLC

    private var seamlessAllowed: Bool {
        (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true) && spareFailures < 2 && (vlcSpare != nil || Self.spares < 4)
    }

    private func syncVLCLoop(_ vlc: VLCMediaPlayer, wanted: LoopRange?, cue: Double?) {
        if let cue, seamlessAllowed {
            seamlessVLC = true
            if vlcSpare == nil || spareCue != cue { cueSpare(at: cue) }
        } else if seamlessVLC || vlcSpare != nil { dropSpare(); seamlessVLC = false }
        // Without a waiting player an A–B loop is VLC's own (it seeks back at B).
        let own = seamlessVLC ? nil : wanted.flatMap { $0.full ? nil : $0 }
        if own != vlcABLoop {
            vlcABLoop = own
            if let own { _ = vlc.setABLoopFrom(Self.vlcTime(own.start), to: Self.vlcTime(own.end)) } else { _ = vlc.resetABLoop() }
        }
        guard wanted != loopApplied else { return }
        loopApplied = wanted
        cancelTurn()
        // B set where playback already is (or past it): back to A now.
        if let wanted, !wanted.full, seconds >= wanted.end - 0.02 { loopTurn() }
    }

    /// The waiting player, paused at `start` with that picture shown. Opened once and reused: after
    /// each turn the player that reached the end waits at the start in its place.
    private func cueSpare(at start: Double) {
        spareCue = start; spareReady = false; spareAttempts = 0
        guard let spare = vlcSpare else { openSpare(at: start); return }
        // Still opening: it settles once open.
        if spareOpened { settleSpare(spare) }
    }

    /// A second, silent player of the file in the free slot, opening paused at `start`.
    private func openSpare(at start: Double) {
        guard vlc != nil, !stopped, let slot = vlcSlots.firstIndex(where: { $0 == nil }) else { return }
        let spare = makeVLCPlayer(start: start, paused: true)
        spare.audio?.isMuted = true
        vlcSlots[slot] = spare
        if let view = slotViews[slot]?.view { spare.drawable = view }
        vlcSpare = spare; spareCue = start; spareOpened = false; spareSettling = false; spareReady = false; spareAttempts = 0
        Self.spares += 1
        applyVLCColors(spare)
        spare.play()
        watchSpare()
    }

    /// Puts the waiting player at the loop's start and shows that picture: a seek, then a frame
    /// step (a paused VLC picture does not redraw after a seek). It is ready once the step lands
    /// there — never while it still shows another place (such as the file's first picture).
    private func settleSpare(_ spare: VLCMediaPlayer) {
        guard let start = spareCue else { return }
        spareReady = false; spareSettling = true; spareAttempts += 1
        spare.audio?.isMuted = true
        spare.time = Self.vlcTime(start)
        // Sound alone has no picture to draw: it is ready once the seek has landed.
        if file.entry.kind == .audio { confirmSpare(spare, start: start, last: false, after: 0.15) } else { spare.gotoNextFrame() }
        watchSpare()
    }

    /// A waiting player that does not get ready in time is let go: loops seek instead until the
    /// loop changes (after two failures, for the rest of this item).
    private func watchSpare() {
        spareWatch?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.spareFailed() } }
        spareWatch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func spareFailed() {
        spareWatch?.cancel(); spareWatch = nil
        guard vlcSpare != nil, !spareReady else { return }
        spareFailures += 1
        dropSpare(); seamlessVLC = false
        syncLoop()
    }

    private func dropSpare() {
        spareWatch?.cancel(); spareWatch = nil
        spareCue = nil; spareReady = false; spareSettling = false; spareOpened = false
        guard let spare = vlcSpare else { return }
        vlcSpare = nil; Self.spares = max(0, Self.spares - 1)
        release(spare)
    }

    private func spareState(_ spare: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .paused:
            spare.audio?.isMuted = true
            if !spareOpened { spareOpened = true; settleSpare(spare) }
            // The player that just handed over has paused: it waits at the start next.
            else if !spareReady && !spareSettling { settleSpare(spare) }
        case .playing:
            // Opened playing after all, or still running after its turn: it waits paused.
            spare.audio?.isMuted = true; spare.pause()
        case .stopped, .error:
            // Stopped at the file's end after its turn, or failed: a fresh one opens; a player that
            // never got ready counts as a failure.
            let start = spareCue, failed = state == .error || !spareOpened
            if failed { spareFailures += 1 }
            dropSpare()
            if let start, seamlessAllowed, seamlessVLC { openSpare(at: start) } else { seamlessVLC = false; syncLoop() }
        default: break
        }
    }

    private func spareFrame(_ spare: VLCMediaPlayer, result: VLCMediaPlayerFrameStepResult) {
        guard spareSettling, let start = spareCue else { return }
        if result == .pending {
            // The first step only paused it: the next one draws.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak spare] in
                MainActor.assumeIsolated { guard let self, let spare, spare === self.vlcSpare, self.spareSettling else { return }; spare.gotoNextFrame() }
            }
            return
        }
        guard result == .success else { retrySpare(spare); return }
        confirmSpare(spare, start: start, last: false, after: 0)
    }

    /// Ready once the waiting player reports the loop's start (VLC may report the new place a
    /// moment after drawing it: one second look before trying again).
    private func confirmSpare(_ spare: VLCMediaPlayer, start: Double, last: Bool, after delay: Double) {
        guard delay <= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak spare] in
                MainActor.assumeIsolated { if let self, let spare { self.confirmSpare(spare, start: start, last: last, after: 0) } }
            }
            return
        }
        guard spare === vlcSpare, spareSettling, spareCue == start else { return }
        let at = spare.time.value.map { $0.doubleValue / 1000 }
        if at.map({ LoopTiming.cued(at: $0, start: start) }) ?? true {
            spareSettling = false; spareReady = true; spareAttempts = 0
            spareWatch?.cancel(); spareWatch = nil
            spare.audio?.isMuted = true
            // Its tracks are known by now: the same subtitles and audio as the one in front.
            applyVLCChoices(spare)
        } else if last { retrySpare(spare) }
        else { confirmSpare(spare, start: start, last: true, after: 0.12) }
    }

    private func retrySpare(_ spare: VLCMediaPlayer) {
        spareSettling = false
        if spareAttempts < 4 { settleSpare(spare) } else { spareFailed() }
    }

    /// The loop's end: the waiting player plays on from the start in its own slot, and the one
    /// that reached the end pauses and waits at the start in its place.
    @discardableResult private func swapVLC() -> Bool {
        guard seamlessVLC, spareReady, let spare = vlcSpare, let old = vlc, let start = spareCue,
              let slot = vlcSlots.firstIndex(where: { $0 === spare }) else { return false }
        spare.rate = effectiveRate
        spare.audio?.isMuted = muted
        if wantsPlay && !suspended { spare.play() }
        old.audio?.isMuted = true
        let oldState = old.state
        old.pause()
        vlc = spare; vlcSpare = old
        setFront(slot)
        spareReady = false; spareSettling = false; spareAttempts = 0; spareOpened = true
        observedEnd = false
        clock.seconds = start; updateSubtitle()
        lastReport = (start, CACurrentMediaTime())
        // Already paused (no state change follows): it settles now. Stopped at the file's end: a
        // fresh one takes its place.
        if oldState == .paused { settleSpare(old) }
        else if oldState != .playing { dropSpare(); openSpare(at: start) }
        else { watchSpare() }
        return true
    }

    /// Times the turn from VLC's last report: the waiting player starts a frame before the end.
    private func scheduleTurn() {
        guard let loop = loopApplied, playing, !scrubbing, !suspended, vlcABLoop == nil, let report = lastReport,
              let delay = LoopTiming.turnDelay(end: loop.end, reported: report.seconds, age: CACurrentMediaTime() - report.at, rate: Double(effectiveRate)) else { return }
        turnWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.loopTurn() } }
        turnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelTurn() { turnWork?.cancel(); turnWork = nil }

    /// The loop's turn: the waiting player takes over, else playback goes back by a seek.
    private func loopTurn() {
        turnWork = nil
        guard !stopped, let vlc, let loop = loopApplied else { return }
        if loop.full { ResumeCenter.shared.finished(file.entry) }
        if swapVLC() { return }
        observedEnd = false
        vlc.time = Self.vlcTime(loop.start)
        clock.seconds = loop.start; updateSubtitle(); lastReport = nil
        if wantsPlay, !suspended, !vlc.isPlaying { vlc.play() }
    }

    // MARK: Time

    private func timeChanged(_ value: Double) {
        guard !stopped, positionTrusted, !scrubbing, !seeking, pendingSeek == nil, value.isFinite else { return }
        clock.seconds = max(0, value)
        updateSubtitle()
        // Whether the item loops itself can change without a word to this controller (it became a
        // picture, its queue changed): checked once a second.
        if CACurrentMediaTime() - lastLoopCheck > 1 { syncLoop() }
        // A pass that ran past B (its end did not hold): back to A.
        if let loop = loopApplied, !loop.full, playing, value > loop.end + LoopTiming.overrun, let queue = player as? AVQueuePlayer { loopBack(queue, to: loop.start) }
        if playing { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration) }
    }

    // MARK: VLC events (each player's own, sorted here: the one in front, or the waiting one)

    fileprivate func vlcState(_ state: VLCMediaPlayerState, from id: ObjectIdentifier) {
        guard !stopped else { return }
        if let vlc, ObjectIdentifier(vlc) == id { frontState(vlc, state) }
        else if let spare = vlcSpare, ObjectIdentifier(spare) == id { spareState(spare, state) }
    }

    fileprivate func vlcLength(_ milliseconds: Int64, from id: ObjectIdentifier) {
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id else { return }
        let length = Double(milliseconds) / 1000
        if length.isFinite, length > 0 { duration = length }
        restoreVLCIfReady()
        loadVLCTracks()
    }

    fileprivate func vlcFrame(_ result: VLCMediaPlayerFrameStepResult, from id: ObjectIdentifier) {
        guard !stopped else { return }
        if let spare = vlcSpare, ObjectIdentifier(spare) == id { spareFrame(spare, result: result) }
        else if let vlc, ObjectIdentifier(vlc) == id { frameShown() }
    }

    private func frontState(_ vlc: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .playing:
            let first = !vlcHasPlayed
            vlcHasPlayed = true; setWaiting(false)
            if suspended || !wantsPlay { vlc.pause() } else { playing = true }
            // Tracks often appear only once decoding starts.
            if first { loadVLCTracks() }
        case .opening: setWaiting(true)
        case .paused: setWaiting(false)
        case .stopped:
            setWaiting(false)
            guard vlcHasPlayed, !observedEnd else { break }
            // The end came before the turn (VLC's length can run past the last picture).
            if wantsPlay, let loop = loopApplied ?? wantedLoop() {
                if loop.full { ResumeCenter.shared.finished(file.entry) }
                cancelTurn()
                if swapVLC() { break }
                reopenVLC(vlc, at: loop.start)
                break
            }
            observedEnd = true; playing = false; wantsPlay = false
            ResumeCenter.shared.finished(file.entry); ended?()
        case .error:
            setWaiting(false)
            if recoverVLC() { return }
            error = "VLC could not decode this file."; playing = false
        default: break
        }
        let nowSeekable = vlc.isSeekable
        if nowSeekable != seekable, vlcHasPlayed || state == .playing { seekable = nowSeekable }
        // Without an index VLC cannot go to a remembered place: its own clock is the truth.
        if state == .playing, restoreSeconds == 0 || !vlc.isSeekable { positionTrusted = true }
        if state == .playing, loopApplied == nil { syncLoop() }
        MediaSession.shared.changed(self)
    }

    fileprivate func vlcTimeReport(from id: ObjectIdentifier) {
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id else { return }
        restoreVLCIfReady()
        if duration <= 0, let length = vlc.media?.length.value?.doubleValue, length > 0 { duration = length / 1000 }
        let size = vlc.videoSize
        if size.width > 0, size.height > 0, size != videoSize { videoSize = size }
        if vlc.isSeekable != seekable { seekable = vlc.isSeekable }
        guard let value = vlc.time.value?.doubleValue else { return }
        let reported = max(0, value / 1000)
        if let restoredAt, Date().timeIntervalSince(restoredAt) < 2, reported < restoreSeconds - 2 { return }
        restoredAt = nil
        lastReport = (reported, CACurrentMediaTime())
        if !scrubbing, positionTrusted || restoreSeconds == 0 { clock.seconds = reported; updateSubtitle() }
        if (suspended || scrubbing || !wantsPlay) && vlc.isPlaying { vlc.pause() }
        if CACurrentMediaTime() - lastLoopCheck > 1 { syncLoop() }
        if playing, !scrubbing, let loop = loopApplied {
            // Past an A–B loop's end without a turn (a report came late): back now.
            if !loop.full, reported > loop.end + LoopTiming.overrun { loopTurn() } else { scheduleTurn() }
        }
        if playing, positionTrusted { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration) }
    }

    private func restoreVLCIfReady() {
        guard !vlcRestored, let vlc, vlc.isSeekable, duration > 0 else { return }
        vlcRestored = true
        if restoreSeconds > 0 {
            // Opened there already (its start time): no second seek.
            let at = vlc.time.value.map { $0.doubleValue / 1000 }
            if at.map({ abs($0 - restoreSeconds) > 1 }) ?? true {
                vlc.time = Self.vlcTime(min(restoreSeconds, duration)); restoredAt = Date()
                if !wantsPlay { showFrame(vlc) }
            }
        }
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
                if !playing { await player?.seek(to: Self.time(seconds), toleranceBefore: .zero, toleranceAfter: .zero) }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    /// The edits' look on the copy playing now and on every pass a loop will play.
    private func setComposition(_ value: AVVideoComposition?) {
        composition = value
        currentItem?.videoComposition = value
        for item in ownedItems where item !== currentItem { item.videoComposition = value }
    }

    /// Every copy of the file this player holds (a track chosen by hand applies to all of them).
    var nativeItems: [AVPlayerItem] { ownedItems.isEmpty ? (currentItem.map { [$0] } ?? []) : ownedItems }
    /// Every VLC player of the file: the one in front and the one waiting.
    var vlcPlayers: [VLCMediaPlayer] { [vlc, vlcSpare].compactMap { $0 } }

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
        for player in vlcPlayers { applyVLCColors(player) }
        vlc.audio?.isMuted = muted
        MediaSession.shared.changed(self)
    }
    private func applyVLCColors(_ player: VLCMediaPlayer) {
        let enabled = edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1
        if player.adjustFilter.isEnabled != enabled { player.adjustFilter.isEnabled = enabled }
        guard enabled else { return }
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

/// One VLC player's events. VLC calls its delegate on its own threads, and sometimes synchronously
/// from inside our own calls while it holds its player lock (a seek reports the new time at once).
/// Reading the player then would lock it again and abort (B-198). Events are therefore always
/// handled on a later turn of the main queue — in order, never inside a VLC call — and carry which
/// player sent them (the one in front and the one waiting at a loop's start trade places).
final class VLCRelay: NSObject, VLCMediaPlayerDelegate, @unchecked Sendable {
    weak var owner: PlaybackController?
    let player: ObjectIdentifier
    init(owner: PlaybackController, player: VLCMediaPlayer) { self.owner = owner; self.player = ObjectIdentifier(player) }
    private func later(_ body: @escaping @MainActor @Sendable (PlaybackController, ObjectIdentifier) -> Void) {
        let id = player
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { if let owner = self?.owner { body(owner, id) } } }
    }
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) { later { $0.vlcState(newState, from: $1) } }
    func mediaPlayerLengthChanged(_ length: Int64) { later { $0.vlcLength(length, from: $1) } }
    func mediaPlayerTimeChanged(_ aNotification: Notification) { later { $0.vlcTimeReport(from: $1) } }
    /// A frame step drew its picture (the selector spelled out: the delegate method is optional).
    @objc(mediaPlayer:nextFrameSteppedWithResult:)
    func mediaPlayer(_ player: VLCMediaPlayer, nextFrameSteppedWith result: VLCMediaPlayerFrameStepResult) {
        later { $0.vlcFrame(result, from: $1) }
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
