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
/// plays a loop as one long timeline — the media up to the loop's end, then the loop again and
/// again — so a turn is neither a seek nor a switch. VLC keeps a second player paused at the
/// loop's start with its picture shown; at the loop's end it plays on from there and the one that
/// reached the end waits at the start in its place. VLC's own A–B loop stands behind it, so a
/// looping VLC player never stops at the file's end (a stop drops its picture).
///
/// The clock follows the player at all times: a seek or a scrub shows the place asked for until
/// the player is there, for a second at most, so no state can leave the timeline behind.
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
    /// A recording edited after it was made (trimmed in Photos, slow motion): its file holds more
    /// than it shows. Apple's decoder plays only the edit (VLC would play the whole file), and the
    /// player offers to write the edit out as a video of its own.
    @Published private(set) var editedRecording = false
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

    /// The file as Apple's decoder opens it.
    private(set) var asset: AVURLAsset?
    let vault: VaultStore
    var privateMedia: Bool { file.entry.vaultID != nil }
    private var loader: EncryptedAssetLoader?
    private var server: LocalStreamServer?
    private var streamURL: URL?

    // Apple's decoder.
    private var timeObserver: Any?
    private var boundaryObserver: Any?
    private var observations: [NSKeyValueObservation] = []
    /// The copy playing now and what watches it.
    private(set) var currentItem: AVPlayerItem?
    private var itemObservations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    /// How the copy playing maps to the media: nil plays the file as it is; a loop plays its timeline.
    private var timeline: LoopTimeline?
    /// What the copy playing was made from (the file, or a loop's timeline built from it).
    private var playingAsset: AVAsset?
    private var lastPass = 0
    /// A copy queued to take over exactly where the one playing reaches its end (`cut`, set as that
    /// copy's end): the loop changed, or a long loop's timeline ends. It begins where the other one
    /// ends, so it plays from its own start: nothing is skipped, played twice or sought.
    private struct Switch {
        let item: AVPlayerItem
        let asset: AVAsset
        let timeline: LoopTimeline?
    }
    private var pending: Switch?
    private var buildTask: Task<Void, Never>?
    private var buildToken = 0
    /// How long building a copy takes here (a switch is planned at least that far ahead).
    private var buildCost = 0.3
    /// A loop whose timeline could not be built: it turns by a seek instead of being built again.
    private var unbuildable: LoopRange?
    /// A recording edited after it was made (trimmed in Photos, slow motion): its loops turn by a
    /// seek on the file itself, never on a timeline.
    private var edited = false
    /// The edits' look for copies of the file itself (a loop's timeline gets its own).
    private var composition: AVVideoComposition?
    /// Audio and subtitle tracks chosen by hand, chosen again on every copy of the file.
    var selections: [AVMediaCharacteristic: (group: AVMediaSelectionGroup, option: AVMediaSelectionOption?)] = [:]
    private var pendingSeek: Double?
    private var seeking = false
    private var seekToken = 0
    /// How long seeks take on this file: pictures far from a key frame need many frames decoded.
    private var seekCost = 0.0

    // Loops.
    /// The loop in place now, compared with what is wanted.
    private var loopApplied: LoopRange?
    private var lastLoopCheck = 0.0

    // VLC.
    /// The player waiting at the loop's start, where it waits, and how far it got.
    private var vlcSpare: VLCMediaPlayer?
    private var spareCue: Double?
    private var spareOpened = false
    private var spareSettling = false
    private var spareReady = false
    private var spareAttempts = 0
    private var spareWatch: DispatchWorkItem?
    /// When the player in front first played (a waiting player is opened only after a moment).
    private var vlcStartedAt: CFTimeInterval?
    /// Waiting players that failed for this item: after two, its loops are VLC's own.
    private var spareFailures = 0
    /// The loop each VLC player's own A–B loop holds.
    private var ownLoops: [ObjectIdentifier: LoopRange] = [:]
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
    /// Settings → Media → Seamless Loops for Edited Videos (off: they loop by a seek).
    static let seamlessEditedKey = "seamlessEditedLoops"
    /// Waiting players alive in the whole app: past four, loops are VLC's own (decoders are limited).
    private static var spares = 0
    /// A frame step is drawing the picture of a paused VLC seek (a paused seek alone does not
    /// reliably redraw).
    private var frameBusy = false
    private var frameToken = 0
    /// VLC while dragging: the newest place waiting for its turn, and where the last seek went
    /// (letting go on that picture needs no seek of its own).
    private var scrubTarget: Double?
    private var scrubLanded: Double?
    /// The place a paused VLC player was sought to and shows: playing starts from exactly there
    /// (after frame steps VLC itself would resume a little later).
    private var heldAt: Double?
    /// The waiting player was started a moment before the loop's turn (so it is moving when it
    /// takes over, with no frozen picture), and when.
    private var rolledAt: CFTimeInterval?
    private var rollWork: DispatchWorkItem?
    /// How long before the turn the waiting player starts: VLC's own start-up time here, learnt
    /// from where the waiting player is at each turn.
    private var rollLead = 0.12
    /// VLC failures after playing, recovered with a fresh player at the same place.
    private var recoveries = 0
    private var vlcRestored = false
    private var vlcHasPlayed = false

    // Clock.
    /// A place asked for (a seek, the end of a scrub), shown until the player reports being there.
    private var clockHold: (seconds: Double, until: CFTimeInterval)?
    private var lastScrubAt = 0.0

    private var waitWork: DispatchWorkItem?
    private var audioObservers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false
    private var filterTask: Task<Void, Never>?
    private var resumeAfterSeek = false
    private var resumeAfterCover = false
    private var suspended = false
    private(set) var stopped = false
    private var started = false
    private var observedEnd = false
    private var restoreSeconds = 0.0
    private var wantsPlay = true
    /// False until a remembered position has been restored: earlier times must not overwrite it.
    private var positionTrusted = false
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
            // Only QuickTime and MPEG-4 files can be edited recordings: anything else VLC opens at once.
            let ext = (file.entry.name as NSString).pathExtension.lowercased()
            let mayBeEdited = file.entry.kind == .video && !streamed && ["mov", "mp4", "m4v", "qt"].contains(ext)
            if usingVLC, !mayBeEdited {
                startVLC()
                if let asset { applePlayable = (try? await asset.load(.isPlayable)) == true && !stopped }
                return
            }
            guard let asset else { throw FMError.invalidData }
            let playable = (try? await asset.load(.isPlayable)) == true
            try Task.checkCancellation(); guard !stopped else { return }
            applePlayable = playable
            if playable, mayBeEdited {
                editedRecording = await LoopComposer.isEdited(asset)
                try Task.checkCancellation(); guard !stopped else { return }
            }
            // VLC plays an edited recording's whole file (what was trimmed away too, then stops):
            // Apple's decoder plays exactly its edit.
            if editedRecording { usingVLC = false }
            if usingVLC || !playable { usingVLC = true; startVLC(); return }
            try await startNative(asset)
        } catch is CancellationError {} catch { if !stopped { self.error = error.localizedDescription } }
    }

    private func startNative(_ asset: AVURLAsset) async throws {
        let value = try await asset.load(.duration).seconds; try Task.checkCancellation(); guard !stopped else { return }
        let length = value.isFinite && value > 0 ? value : 0
        // An item that loops from the start opens as its loop: no switch right away. The length is
        // published with the player (with both, the item counts as ready).
        let wanted = wantedLoop(length: length)
        let built = await playable(wanted, from: asset, lead: 0, quick: true)
        try Task.checkCancellation(); guard !stopped else { return }
        let player = AVQueuePlayer(items: [built.item])
        player.actionAtItemEnd = .none
        // Waiting to minimize stalls stays on: a player that falls behind (many pictures decoding
        // at once) waits for its picture instead of running its clock on over a frozen one.
        player.allowsExternalPlayback = airPlayAllowed
        player.audiovisualBackgroundPlaybackPolicy = !privateMedia && file.entry.kind == .audio ? .continuesIfPossible : .automatic
        player.isMuted = muted
        self.player = player
        duration = length
        timeline = built.timeline; playingAsset = built.asset; loopApplied = wanted
        updateBoundary()
        if built.timeline == nil, wanted != nil { unbuildable = wanted }
        observeNative(player)
        adopt(built.item)
        if restoreSeconds > 0, duration > 0 {
            let target = targetFor(min(restoreSeconds, duration))
            await player.seek(to: Self.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation(); guard !stopped else { return }
            clock.seconds = target
        }
        lastPass = timeline?.pass(at: player.currentTime().seconds) ?? 0
        positionTrusted = true
        applyEdits()
        loadTracks()
        syncLoop()
        if wantsPlay && !suspended { play(user: false) } else { MediaSession.shared.changed(self) }
    }

    /// A copy to play: the loop's timeline for a loop (not for saved streams, which play as they
    /// are and loop by a seek), else the file itself. A timeline that cannot be built falls back
    /// to the file.
    /// `quick`: someone waits for the picture — a short timeline that opens at once.
    private func playable(_ loop: LoopRange?, from asset: AVURLAsset, lead: Double, quick: Bool) async -> (item: AVPlayerItem, asset: AVAsset, timeline: LoopTimeline?) {
        if let loop, !streamed, !edited, let line = LoopTimeline(start: loop.start, end: loop.end, lead: lead, quick: quick),
           let looped = await composed(asset, line) {
            let item = AVPlayerItem(asset: looped)
            configure(item)
            if file.entry.kind == .video, !edits.visualIdentity, let look = try? await VideoRendering.composition(asset: looped, edits: edits) { item.videoComposition = look }
            return (item, looped, line)
        }
        let item = AVPlayerItem(asset: asset)
        configure(item)
        item.videoComposition = composition
        for choice in selections.values { item.select(choice.option, in: choice.group) }
        return (item, asset, nil)
    }

    private func composed(_ asset: AVURLAsset, _ line: LoopTimeline) async -> AVMutableComposition? {
        do {
            return try await LoopComposer.make(asset: asset, timeline: line, audio: selections[.audible]?.option, legible: selections[.legible]?.option,
                                               edited: UserDefaults.standard.bool(forKey: Self.seamlessEditedKey))
        }
        catch is LoopComposer.Edited { edited = true; return nil }
        catch { return nil }
    }

    private func configure(_ item: AVPlayerItem) {
        item.audioTimePitchAlgorithm = .spectral
        if !streamed { item.preferredForwardBufferDuration = 6 }
    }

    private func observeNative(_ player: AVQueuePlayer) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.timeChanged(time.seconds) }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            let owner = self; onMain { owner?.statusChanged(status) }
        })
        // A switch moved on to the next copy: that copy is the one to watch now.
        observations.append(player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            let item = player.currentItem
            let owner = self; onMain { owner?.adopt(item) }
        })
        // Item notifications concern this player's own copies only (other players post them too).
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated { guard let self, let item, item === self.currentItem else { return }; self.itemEnded(item) }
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

    /// Watches the copy playing now: its failure, what has loaded, its picture size; gives it the
    /// subtitle output. A switch that took over brings its timeline.
    private func adopt(_ item: AVPlayerItem?) {
        guard item !== currentItem, !stopped else { return }
        let previous = currentItem
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        if let legible, let previous, previous.outputs.contains(legible) { previous.remove(legible) }
        currentItem = item
        guard let item, let queue = player as? AVQueuePlayer else { return }
        observedEnd = false
        if let switching = pending, switching.item === item {
            pending = nil
            timeline = switching.timeline; playingAsset = switching.asset
            updateBoundary()
            lastPass = timeline?.pass(at: item.currentTime().seconds) ?? 0
            if wantsPlay, !suspended, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) }
            // Edits changed while the copy was built.
            if file.entry.kind == .video, !edits.visualIdentity, item.videoComposition == nil { applyEdits() }
        }
        // The one that played is gone; nothing else waits unless a switch is on its way.
        for other in queue.items() where other !== item && other !== pending?.item { queue.remove(other) }
        if queue.actionAtItemEnd != .none, pending == nil { queue.actionAtItemEnd = .none }
        itemObservations.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed, message = item.error?.localizedDescription
            let owner = self; onMain { guard let owner, failed, !owner.stopped, item === owner.currentItem else { return }; owner.error = message ?? "Apple's decoder could not play this file. Try VLC."; owner.pause(user: false) }
        })
        itemObservations.append(item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            let end = item.loadedTimeRanges.map { $0.timeRangeValue.end.seconds }.filter(\.isFinite).max() ?? 0
            let owner = self; onMain {
                guard let owner else { return }
                // On a loop's timeline, past its lead-in everything up to the loop's end is loaded.
                let media = owner.timeline.map { end >= $0.end ? $0.end : end } ?? end
                if abs(owner.clock.buffered - media) >= 0.5 { owner.clock.buffered = media }
            }
        })
        itemObservations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            // A copy not yet decoding reports zero: the picture keeps its known shape meanwhile.
            guard size.width > 0, size.height > 0 else { return }
            let owner = self; onMain { if owner?.videoSize != size { owner?.videoSize = size } }
        })
        if let legible, !item.outputs.contains(legible) { item.add(legible) }
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        guard !stopped, !usingVLC else { return }
        setWaiting(status == .waitingToPlayAtSpecifiedRate)
        // Paused by the system (the app left without Picture in Picture, a route change):
        // the controls and the Lock Screen follow instead of claiming to play.
        let now = player?.currentTime().seconds ?? 0
        let end = timeline?.total ?? duration
        let atEnd = end > 0 && now.isFinite && now >= end - 0.3
        if status == .paused, playing, !seeking, pendingSeek == nil, !scrubbing, !observedEnd, !atEnd, player?.rate == 0 {
            playing = false; wantsPlay = false; boosted = false
            if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
            MediaSession.shared.changed(self)
        }
    }

    /// The copy playing reached its end: the item's end, or the end of a long loop's timeline.
    private func itemEnded(_ item: AVPlayerItem) {
        guard !stopped, !observedEnd, !scrubbing, let queue = player as? AVQueuePlayer else { return }
        // A switch waiting for exactly this moment: the queue moves on into it by itself.
        if pending != nil {
            if queue.actionAtItemEnd != .advance { queue.advanceToNextItem() }
            return
        }
        if loopApplied == nil, wantedLoop() != nil { syncLoop() }
        if let loop = loopApplied {
            if loop.full { ResumeCenter.shared.finished(file.entry) }
            // A saved stream, or a copy without the loop: back to the loop's start by a seek.
            seekItem(to: timeline?.time(of: loop.start) ?? loop.start, media: loop.start, resume: true)
            return
        }
        observedEnd = true
        ResumeCenter.shared.finished(file.entry)
        pause(user: false); ended?()
    }

    private func startVLC() {
        teardownNative()
        // Opened at the remembered place: no picture of the file's start first.
        let vlc = makeVLCPlayer(start: restoreSeconds > 0.5 ? restoreSeconds : nil, paused: false)
        self.vlc = vlc
        vlcSlots = [vlc, nil]; setFront(0)
        if let view = slotViews[0]?.view { vlc.drawable = view }
        vlcRestored = false; vlcHasPlayed = false
        if restoreSeconds > 0 { clockHold = (restoreSeconds, CACurrentMediaTime() + 3) }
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
        ownLoops[ObjectIdentifier(vlc)] = nil
        vlcRestored = true; positionTrusted = true
        observedEnd = false; lastReport = nil
        clock.seconds = start; hold(start); updateSubtitle()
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
        relays[id] = nil; ownLoops[id] = nil
        VLCRetirement.retire(player, stream: vlcStreams.removeValue(forKey: id))
        if let slot = vlcSlots.firstIndex(where: { $0 === player }) { vlcSlots[slot] = nil }
    }

    private func teardownNative() {
        buildTask?.cancel(); buildTask = nil
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }; timeObserver = nil
        if let boundaryObserver, let player { player.removeTimeObserver(boundaryObserver) }; boundaryObserver = nil
        observations.forEach { $0.invalidate() }; observations.removeAll()
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        pending = nil
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }; notificationTokens.removeAll()
        teardownTracks()
        currentItem = nil; timeline = nil; playingAsset = nil; loopApplied = nil
        if let queue = player as? AVQueuePlayer { queue.pause(); queue.removeAllItems() } else { player?.pause(); player?.replaceCurrentItem(with: nil) }
        player = nil
    }

    /// Plays the same file with VLC (codecs Apple's decoder lacks).
    func switchDecoder() {
        guard !usingVLC, !stopped, !editedRecording || !applePlayable else { return }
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
        cancelTurn(); dropSpare(); vlcStartedAt = nil
        if let vlc { release(vlc) }
        vlc = nil; loopApplied = nil; lastReport = nil
        frameBusy = false; scrubTarget = nil; scrubLanded = nil; heldAt = nil
        vlcStreams.values.forEach { $0.retire() }; vlcStreams.removeAll(); relays.removeAll(); ownLoops.removeAll()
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

    /// Waits shorter than a third of a second (a quick seek, a switch) show no spinner.
    private func setWaiting(_ value: Bool) {
        waitWork?.cancel(); waitWork = nil
        guard value else { if waiting { waiting = false }; return }
        guard !waiting else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if let self, !self.stopped { self.waiting = true } } }
        waitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    // MARK: Clock

    /// Shows `seconds` until the player reports being there (for a second at most).
    private func hold(_ seconds: Double) { clockHold = (seconds, CACurrentMediaTime() + 1) }

    /// A time the player reported, in the media: shown, unless a finger is on the timeline or a
    /// place just asked for is still on its way. Both end by themselves, so the clock never stays
    /// behind.
    private func report(_ media: Double) {
        guard media.isFinite, !stopped else { return }
        let now = CACurrentMediaTime()
        if scrubbing {
            // A scrub whose end never came (its control went away under the finger) ends here.
            guard now - lastScrubAt > 8 else { return }
            endScrub()
        }
        if let held = clockHold {
            if abs(media - held.seconds) > 0.6, now < held.until { return }
            clockHold = nil
        }
        let value = duration > 0 ? min(duration, max(0, media)) : max(0, media)
        if value != clock.seconds { clock.seconds = value; updateSubtitle() }
    }

    // MARK: Transport

    private var effectiveRate: Float { boosted ? max(2, rate) : rate }
    /// The speed the timeline's thumb glides at between time reports (0: it stays).
    var timelineRate: Double { playing && !scrubbing && !waiting ? Double(effectiveRate) : 0 }

    func play(user: Bool = true) {
        guard !stopped, !suspended else { return }
        // A scrub whose end never came (its timeline went away under the finger) ends here.
        if scrubbing { scrubbing = false; scrubRate = 1; scrubTarget = nil; scrubLanded = nil; if let vlc { leaveVLCScrub(vlc) } }
        wantsPlay = true; preparedOnly = false
        if duration > 0, seconds >= duration - 0.05, loop == nil { seek(0) }
        observedEnd = false; playing = true
        if user { resumedFrom = nil }
        Task { try? await PlaybackAudioSession.shared.activate(mixing: MediaSession.shared.mixing(starting: self)) }
        if let vlc {
            // Stopped at the end: VLC plays on only by opening the file again.
            if vlcHasPlayed, vlc.state == .stopped { reopenVLC(vlc, at: seconds < duration - 0.05 ? seconds : 0) }
            else {
                if let held = heldAt { vlc.time = Self.vlcTime(held) }
                vlc.rate = effectiveRate; vlc.play()
            }
            heldAt = nil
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
        let began = !scrubbing
        if began { scrubOrigin = seconds }
        wantsPlay = false; player?.pause(); playing = false
        cancelTurn()
        scrubbing = true; scrubRate = 1; observedEnd = false; lastScrubAt = CACurrentMediaTime()
        // VLC stays paused while dragging: each new picture under the finger is sought and drawn
        // with a frame step, one at a time (the newest place next), so it never plays on by
        // itself. Its own loop is off meanwhile (it would pull the picture back to A).
        if began, let vlc {
            vlc.audio?.isMuted = true; scrubLanded = nil
            if vlc.isPlaying { vlc.pause() }
            syncOwnLoop(vlc)
        }
    }

    /// The end of a VLC drag: its speed, sound and own loop as before.
    private func leaveVLCScrub(_ vlc: VLCMediaPlayer) {
        vlc.rate = effectiveRate; vlc.audio?.isMuted = muted
        syncOwnLoop(vlc)
    }

    /// Dragging the timeline or the picture: the picture itself follows.
    func scrub(to target: Double, rate: Double) {
        if !scrubbing { beginScrub() }
        lastScrubAt = CACurrentMediaTime()
        // In 1 % steps and only on change: everything observing the controller redraws on a publish.
        let step = rate.isFinite ? min(1, max(0.01, (rate * 100).rounded() / 100)) : 1
        if step != scrubRate { scrubRate = step }
        seek(target)
    }

    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false; scrubRate = 1
        // The newest place still waiting for its turn is sought now, below.
        if scrubTarget != nil { scrubLanded = nil }
        scrubTarget = nil
        if let vlc { leaveVLCScrub(vlc) }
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
        pause(user: false); resumeAfterSeek = false; heldAt = nil
        if let vlc { if direction > 0 { vlc.gotoNextFrame() } else { vlc.gotoPreviousFrame() } }
        else if let item = player?.currentItem, direction > 0 ? item.canStepForward : item.canStepBackward { item.step(byCount: direction) }
        if user { intent?(.step(direction)) }
    }

    /// Where a seek to `time` lands: past an A–B loop's end at its start, at a repeating item's
    /// very end at its start (while dragging, the finger decides).
    private func targetFor(_ time: Double) -> Double {
        let target = min(duration, max(0, time))
        guard !scrubbing, let loop = loopApplied ?? wantedLoop() else { return target }
        return LoopTiming.target(target, start: loop.start, end: loop.end, full: loop.full)
    }

    func seek(_ requested: Double) {
        guard !stopped, requested.isFinite, duration > 0 else { return }
        let target = targetFor(requested)
        clock.seconds = target; hold(target)
        updateSubtitle()
        cancelTurn(); lastReport = nil
        if let vlc {
            pendingSeek = nil
            guard vlc.isSeekable else { if !scrubbing { finishSeek() }; return }
            if scrubbing {
                // The picture follows the finger: the newest place, a new picture at a time.
                scrubTarget = target; seekScrub(vlc)
            } else {
                // Let go on the picture the drag's last seek showed: it is there (or on its way).
                let landed = scrubLanded.map { sameFrame($0, target) } ?? false
                scrubLanded = nil
                if !landed { vlc.time = Self.vlcTime(target) }
                if !wantsPlay && !resumeAfterSeek {
                    if vlc.isPlaying { vlc.pause() }
                    if !landed { showFrame(vlc) }
                    heldAt = target
                } else if !landed { heldAt = nil }
                finishSeek()
            }
            return
        }
        // A switch on its way, or a place this copy cannot show (before where it begins): the right
        // copy is built to begin there and takes over at once.
        let time = timeline.map { $0.time(of: target) } ?? target
        if scrubbing {
            // While dragging, a switch on its way waits for the finger to lift.
            cancelSwitch()
        } else if pending != nil || buildTask != nil || time == nil || !copyHolds {
            rebuildNative(at: target)
        }
        guard let time else { return }
        pendingSeek = time
        drainSeek()
    }

    /// Whether two times show the same picture of this video.
    private func sameFrame(_ a: Double, _ b: Double) -> Bool { FrameMath.frame(at: a, fps: fps) == FrameMath.frame(at: b, fps: fps) }

    /// The newest place of a drag, sought once the last picture is shown. A place on the picture
    /// already sought is skipped: one seek per frame, so a slow drag moves steadily from frame to
    /// frame and never back and forth between two.
    private func seekScrub(_ vlc: VLCMediaPlayer) {
        guard let target = scrubTarget, !frameBusy else { return }
        scrubTarget = nil
        if let landed = scrubLanded, sameFrame(landed, target) { return }
        scrubLanded = target; heldAt = target
        if vlc.isPlaying { vlc.pause() }
        vlc.time = Self.vlcTime(target)
        showFrame(vlc)
    }

    /// A paused VLC picture is drawn by a frame step after a seek.
    private func showFrame(_ vlc: VLCMediaPlayer) {
        frameBusy = true; frameToken &+= 1
        let token = frameToken
        vlc.gotoNextFrame()
        // A step that never reports (VLC busy, sound without pictures) frees the next one.
        DispatchQueue.main.asyncAfter(deadline: .now() + (file.entry.kind == .video ? 0.3 : 0.05)) { [weak self] in
            MainActor.assumeIsolated { guard let self, self.frameToken == token, self.frameBusy else { return }; self.frameShown() }
        }
    }

    /// A frame step reported: done, or (the first step only paused a running player) once more.
    private func frameShown(_ result: VLCMediaPlayerFrameStepResult? = nil) {
        if result == .pending, frameBusy, let vlc { vlc.gotoNextFrame(); return }
        frameBusy = false
        // A drag's newest place waited for this picture.
        if scrubbing, scrubTarget != nil, let vlc { seekScrub(vlc) }
    }

    private func drainSeek() {
        guard !seeking, let target = pendingSeek, let player, !stopped else { return }
        pendingSeek = nil; seeking = true
        // Exact when the finger lifts. While it drags, the picture has to keep up with it: files with
        // sparse key frames (common in saved streams) show a nearby key frame instead — near on the
        // media's own scale (a few percent of a short clip), and never across a loop's turn.
        var before = CMTime.zero, after = CMTime.zero
        if scrubbing && !exactSeeking {
            let slack = min(streamed ? 0.5 : seekCost > 0.12 ? max(2, min(12, duration / 60)) : 0.08, max(0.04, duration * 0.03))
            let around = timeline?.segment(at: target) ?? 0...max(target, duration)
            before = CMTime(seconds: max(0, min(slack, target - around.lowerBound)), preferredTimescale: 600)
            after = CMTime(seconds: max(0, min(slack, around.upperBound - target - 1.0 / 600)), preferredTimescale: 600)
        }
        let begun = CACurrentMediaTime(), dragging = scrubbing
        seekToken &+= 1
        let token = seekToken
        player.seek(to: Self.time(target), toleranceBefore: before, toleranceAfter: after) { [weak self] _ in
            let owner = self
            onMain { owner?.seekLanded(token: token, begun: begun, dragging: dragging) }
        }
        // A starved decoder (many videos at once) can hold a seek for long: after a second and a
        // half later seeks go ahead (the clock follows the player all along).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated { self?.seekLanded(token: token, begun: nil, dragging: false) }
        }
    }

    private func seekLanded(token: Int, begun: CFTimeInterval?, dragging: Bool) {
        guard !stopped, seekToken == token, seeking else { return }
        seeking = false
        // Falls slowly, so fast key-frame seeks do not switch exactness back on at once.
        if let begun, dragging { seekCost = max(CACurrentMediaTime() - begun, seekCost * 0.97) }
        if pendingSeek != nil { drainSeek(); return }
        if !scrubbing {
            // There: the clock shows the player's own time again from now on.
            clockHold = nil
            finishSeek()
        }
        updateSubtitle()
        MediaSession.shared.changed(self)
    }

    /// A seek to a time of the copy playing (a loop's timeline), showing `media`.
    private func seekItem(to time: Double, media: Double, resume: Bool) {
        guard player != nil, !stopped else { return }
        observedEnd = false
        clock.seconds = media; hold(media); updateSubtitle()
        pendingSeek = time
        drainSeek()
        if resume, wantsPlay, !suspended, let player, player.rate == 0 { player.playImmediately(atRate: effectiveRate) }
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
    /// long enough).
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
    private func wantedLoop(length: Double? = nil) -> LoopRange? {
        let duration = length ?? self.duration
        guard duration > 0 else { return nil }
        if let loop, let end = loop.end {
            let start = min(max(0, loop.start), duration), stop = min(max(0, end), duration)
            if stop - start >= ABLoop.minimumLength { return LoopRange(start: start, end: stop, full: false) }
        }
        return loopsItself() ? LoopRange(start: 0, end: duration, full: true) : nil
    }

    /// Puts the wanted loop in place when it changed. On VLC a player waits at A already while
    /// only A is set, so setting B goes back there at once.
    func syncLoop() {
        guard !stopped, duration > 0 else { return }
        lastLoopCheck = CACurrentMediaTime()
        let wanted = wantedLoop()
        if let vlc {
            let cue = wanted?.start ?? loop.flatMap { $0.end == nil ? min(max(0, $0.start), duration) : nil }
            syncVLCLoop(vlc, wanted: wanted, cue: cue)
        } else if player != nil, wanted != loopApplied {
            loopApplied = wanted
            updateBoundary()
            // A saved stream or an edited recording playing as it is loops by a seek at the loop's
            // end (no timeline to build).
            if streamed || (edited && timeline == nil) { unbuildable = wanted; return }
            rebuildNative()
        }
    }

    /// A copy without a timeline for its A–B loop (a saved stream, an edited recording) turns by
    /// a seek exactly when it reaches B.
    private func updateBoundary() {
        if let boundaryObserver, let player { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        guard let player, timeline == nil, let loop = loopApplied, !loop.full else { return }
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: Self.time(loop.end))], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let loop = self.loopApplied, !loop.full, self.timeline == nil, self.playing, !self.scrubbing,
                      self.pending == nil, self.buildTask == nil, !self.seeking, self.pendingSeek == nil else { return }
                self.seekItem(to: loop.start, media: loop.start, resume: true)
            }
        }
    }

    // MARK: Loops: Apple's decoder

    /// Whether the copy playing plays the loop in place (a saved stream loops by a seek: it does).
    private var copyHolds: Bool {
        guard !streamed else { return true }
        guard let loop = loopApplied else { return timeline == nil }
        return holds(loop) || unbuildable == loop
    }

    /// Where the player is, in the media (its copy's time mapped back).
    var playerSeconds: Double? {
        guard let time = player?.currentTime().seconds, time.isFinite else { return nil }
        return timeline?.media(at: time) ?? time
    }

    /// Builds the copy for the loop now wanted (or the plain file) off the main thread and switches
    /// it in: where `media` asks, at once; else — playing — a moment ahead, exactly where the copy
    /// playing gets there (or at the new loop's end, its first turn); else at once where it is.
    private func rebuildNative(at media: Double? = nil) {
        buildTask?.cancel(); cancelSwitch()
        guard let asset, let queue = player as? AVQueuePlayer else { return }
        let wanted = loopApplied
        let plan = planSwitch(queue, at: media)
        buildToken &+= 1
        let token = buildToken, begun = CACurrentMediaTime()
        buildTask = Task { [weak self] in
            guard let self else { return }
            let built = await self.playable(wanted, from: asset, lead: plan.place, quick: plan.cut == nil)
            // Only the newest build clears the mark (a cancelled one must not clear a newer one's).
            if self.buildToken == token { self.buildTask = nil }
            guard !Task.isCancelled, !self.stopped, self.buildToken == token, self.loopApplied == wanted, let queue = self.player as? AVQueuePlayer else { return }
            self.buildCost = min(3, max(0.15, self.buildCost * 0.5 + (CACurrentMediaTime() - begun) * 0.5))
            self.switchIn(built, queue: queue, place: plan.place, cut: plan.cut)
        }
    }

    /// Where the new copy begins (`place`, in the media) and the time of the copy playing where it
    /// takes over (`cut`; nil: at once).
    private func planSwitch(_ queue: AVQueuePlayer, at media: Double?) -> (place: Double, cut: Double?) {
        let time = queue.currentTime().seconds
        let now = time.isFinite ? time : 0
        let mediaNow = timeline?.media(at: now) ?? now
        if let media { return (media, nil) }
        if let loop = loopApplied, !loop.full, mediaNow >= loop.end - 0.02 { return (loop.start, nil) }   // B set behind playback
        guard playing, !scrubbing else { return (targetFor(mediaNow), nil) }
        // Far enough ahead for the build (and the queue to open the copy).
        let ahead = now + (buildCost + 0.5) * Double(effectiveRate)
        let end = timeline?.total ?? duration
        guard ahead < end - 0.05 else { return (targetFor(mediaNow), nil) }
        let mediaAhead = timeline?.media(at: ahead) ?? ahead
        // The file itself cannot begin mid-way without a seek: a loop taken away switches at once.
        guard let loop = loopApplied else { return (mediaNow, nil) }
        if mediaAhead < loop.end - 0.05 { return (mediaAhead, ahead) }
        // The new loop's end comes first: the switch is its first turn, exactly there (while the copy
        // playing still shows the media as it is: the file, or a lead-in).
        let cut = loop.end - (timeline?.lead ?? 0)
        if timeline.map({ cut <= $0.leadIn }) ?? true, now < cut - 0.03 { return (loop.start, cut) }
        return (loop.start, nil)
    }

    private func switchIn(_ built: (item: AVPlayerItem, asset: AVAsset, timeline: LoopTimeline?), queue: AVQueuePlayer, place: Double, cut: Double?) {
        cancelSwitch()
        if built.timeline == nil, let loop = loopApplied { unbuildable = loop }
        for other in queue.items() where other !== queue.currentItem { queue.remove(other) }
        guard let current = queue.currentItem, queue.canInsert(built.item, after: current) else { return }
        queue.insert(built.item, after: current)
        pending = Switch(item: built.item, asset: built.asset, timeline: built.timeline)
        let now = queue.currentTime().seconds
        if let cut, now.isFinite, now < cut - 0.03 {
            // The copy playing ends exactly at the cut; the queue moves on into the new one, which
            // begins right there.
            current.forwardPlaybackEndTime = Self.time(cut)
            queue.actionAtItemEnd = .advance
            return
        }
        // At once (late, paused, or asked): the new copy begins at `place` — the file itself is put
        // there once it plays.
        queue.advanceToNextItem()
        if built.timeline == nil, place > 0.001 { pendingSeek = place; drainSeek() }
        if wantsPlay, !suspended, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) }
        clock.seconds = place; hold(place); updateSubtitle()
    }

    private func cancelSwitch() {
        guard let switching = pending else { return }
        pending = nil
        currentItem?.forwardPlaybackEndTime = .invalid
        if let queue = player as? AVQueuePlayer {
            queue.actionAtItemEnd = .none
            if switching.item !== queue.currentItem { queue.remove(switching.item) }
        }
    }

    // MARK: Loops: VLC

    private var seamlessAllowed: Bool {
        (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true) && spareFailures < 2 && (vlcSpare != nil || Self.spares < 4)
    }

    private func syncVLCLoop(_ vlc: VLCMediaPlayer, wanted: LoopRange?, cue: Double?) {
        if let cue, seamlessAllowed {
            if vlcSpare != nil { if spareCue != cue { cueSpare(at: cue) } }
            else if spareWanted(wanted) { cueSpare(at: cue) }
        } else if vlcSpare != nil { dropSpare() }
        let changed = wanted != loopApplied
        loopApplied = wanted
        for player in vlcPlayers { syncOwnLoop(player) }
        guard changed else { return }
        cancelTurn()
        // B set where playback already is (or past it): back to A now.
        if let wanted, !wanted.full, seconds >= wanted.end - 0.02 { loopTurn(now: true) }
    }

    /// VLC's own A–B loop on `player`, for the loop in place (a whole item: its start to its end).
    /// VLC takes the file's end through it as well, so a looping player never stops there (a stop
    /// drops its picture). Behind the waiting player, it is what turns when that one is not ready.
    private func syncOwnLoop(_ player: VLCMediaPlayer) {
        guard !stopped else { return }
        let id = ObjectIdentifier(player)
        // Off for the player in front while a finger drags it.
        let applied = (scrubbing && player === vlc ? nil : loopApplied).map { LoopRange(start: $0.start, end: ownEnd($0, player), full: $0.full) }
        guard ownLoops[id] != applied else { return }
        if let applied {
            // VLC goes to A when it does not know where it is (paused after a seek, not yet
            // playing): a player in front that is not running stays where the picture and the
            // clock are. A running one knows its place. Refused until the media is open: tried
            // again at the next report.
            let at = player === vlc && positionTrusted && !player.isPlaying ? seconds : nil
            guard player.setABLoopFrom(Self.vlcTime(applied.start), to: Self.vlcTime(applied.end)) else { return }
            ownLoops[id] = applied
            if let at, at > applied.start + 0.02, at < applied.end - 0.02 { player.time = Self.vlcTime(at) }
        } else {
            _ = player.resetABLoop(); ownLoops[id] = nil
        }
    }

    /// Where VLC's own loop of `player` turns. A whole item turns a moment before the file's end
    /// (a stop there drops the picture). An A–B loop turns at B; but while a waiting player takes
    /// over there, the one in front turns only a little past B, so its own seek back (a visible
    /// stall) never beats the hand-over.
    private func ownEnd(_ loop: LoopRange, _ player: VLCMediaPlayer) -> Double {
        if loop.full { return max(loop.start + ABLoop.minimumLength, loop.end - 0.02) }
        guard player === vlc, vlcSpare != nil else { return loop.end }
        return max(loop.end, min(duration - 0.02, loop.end + 0.15))
    }

    /// Where the hand-over happens: at B, or for a whole item a little before VLC's own turn.
    private func turnEnd(_ loop: LoopRange) -> Double { loop.full ? loop.end - 0.025 : loop.end }

    /// A waiting player costs a second decoder: an A–B loop (or its A alone) gets one as soon as the
    /// file plays; a whole item that repeats only near its end, after a moment of playing — an item
    /// opened and closed again quickly never starts one.
    private func spareWanted(_ wanted: LoopRange?) -> Bool {
        guard let started = vlcStartedAt else { return false }
        guard let wanted, wanted.full else { return true }
        // A short item starts its waiting player almost at once: its first turn comes soon.
        return CACurrentMediaTime() - started > (duration < 12 ? 0.2 : 1) && duration - seconds < 10 * Double(max(1, effectiveRate))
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
        // The one in front now leaves the turn at B to it.
        if let vlc { syncOwnLoop(vlc) }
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

    /// A waiting player that does not get ready in time is let go: VLC's own loop turns instead
    /// (after two failures, for the rest of this item).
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
        dropSpare()
        syncLoop()
    }

    private func dropSpare() {
        spareWatch?.cancel(); spareWatch = nil
        rollWork?.cancel(); rollWork = nil; rolledAt = nil
        spareCue = nil; spareReady = false; spareSettling = false; spareOpened = false
        guard let spare = vlcSpare else { return }
        vlcSpare = nil; Self.spares = max(0, Self.spares - 1)
        release(spare)
        // Without a waiting player, VLC's own loop turns exactly at B again.
        if let vlc { syncOwnLoop(vlc) }
    }

    private func spareState(_ spare: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .paused:
            spare.audio?.isMuted = true
            // A pause from before it was started ahead of its turn: nothing to do.
            guard rolledAt == nil else { break }
            syncOwnLoop(spare)
            if !spareOpened { spareOpened = true; settleSpare(spare) }
            // The player that just handed over has paused: it waits at the start next.
            else if !spareReady && !spareSettling { settleSpare(spare) }
        case .playing:
            spare.audio?.isMuted = true
            // Started ahead of its turn: it runs on, hidden and silent, until it takes over.
            guard rolledAt == nil else { break }
            // Opened playing after all, or still running after its turn: it waits paused.
            spare.pause()
        case .stopped, .error:
            // Stopped after its turn, or failed: a fresh one opens; a player that never got ready
            // counts as a failure.
            let start = spareCue, failed = state == .error || !spareOpened
            if failed { spareFailures += 1 }
            dropSpare()
            if let start, seamlessAllowed { openSpare(at: start) } else { syncLoop() }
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
        guard spareReady, let spare = vlcSpare, let old = vlc, let start = spareCue,
              let slot = vlcSlots.firstIndex(where: { $0 === spare }) else { return false }
        rollWork?.cancel(); rollWork = nil
        if rolledAt != nil { learnRollLead(spare, start: start) }
        rolledAt = nil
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
        clock.seconds = start; hold(start); updateSubtitle()
        lastReport = (start, CACurrentMediaTime())
        syncOwnLoop(spare)
        // Already paused (no state change follows): it settles now. Stopped: a fresh one takes its place.
        if oldState == .paused { settleSpare(old) }
        else if oldState != .playing { dropSpare(); openSpare(at: start) }
        else { watchSpare() }
        return true
    }

    /// Times the turn from VLC's last report: the waiting player takes over a frame before the end.
    /// It starts playing (hidden, silent) VLC's start-up time before that, so it is already moving
    /// when it is shown: no frozen picture at the turn.
    private func scheduleTurn() {
        guard spareReady, let loop = loopApplied, playing, !scrubbing, !suspended, let delay = turnDelay(loop) else { return }
        turnWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.turnDue() } }
        turnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        guard rolledAt == nil else { return }
        rollWork?.cancel(); rollWork = nil
        let ahead = delay - rollLead
        if ahead <= 0.004 { rollSpare(); return }
        let roll = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.rollSpare() } }
        rollWork = roll
        DispatchQueue.main.asyncAfter(deadline: .now() + ahead, execute: roll)
    }

    /// Seconds until the hand-over, from where VLC is now (its own clock runs between its reports),
    /// or nil while it is farther than the horizon.
    private func turnDelay(_ loop: LoopRange) -> Double? {
        let rate = Double(effectiveRate)
        let now = vlc?.time.value.map { $0.doubleValue / 1000 } ?? lastReport.map { $0.seconds + (CACurrentMediaTime() - $0.at) * rate }
        guard let now else { return nil }
        return LoopTiming.turnDelay(end: turnEnd(loop), reported: now, age: 0, rate: rate)
    }

    /// The timed hand-over: VLC is asked where it is once more, and a turn still a little ahead
    /// waits for its moment (a dispatch can come a few milliseconds early or late).
    private func turnDue() {
        turnWork = nil
        // Far from B after all (it moved back): no turn; VLC's own loop stands behind anyway.
        guard !stopped, let loop = loopApplied, let left = turnDelay(loop) else { return }
        if left > 0.008 {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.loopTurn(now: false) } }
            turnWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + left, execute: work)
            return
        }
        loopTurn(now: false)
    }

    /// The waiting player starts, still hidden and silent, ahead of its turn.
    private func rollSpare() {
        rollWork = nil
        guard spareReady, rolledAt == nil, let spare = vlcSpare, playing, !scrubbing, !suspended else { return }
        spare.audio?.isMuted = true; spare.rate = effectiveRate
        rolledAt = CACurrentMediaTime()
        spare.play()
    }

    /// At the turn, where the waiting player is tells how early it should have started: still on
    /// its cued picture, earlier next time; already past it, a little later.
    private func learnRollLead(_ spare: VLCMediaPlayer, start: Double) {
        guard let at = spare.time.value.map({ $0.doubleValue / 1000 }), at.isFinite else { return }
        let frame = 1 / fps
        let ahead = at - start - frame
        if ahead < frame * 0.5 { rollLead = min(0.4, rollLead + 0.03) }
        else { rollLead = max(0, rollLead - ahead / Double(max(0.25, effectiveRate)) * 0.5) }
    }

    private func cancelTurn() {
        turnWork?.cancel(); turnWork = nil
        rollWork?.cancel(); rollWork = nil
        // Started ahead of a turn that is not coming now: it waits at the start again.
        guard rolledAt != nil else { return }
        rolledAt = nil
        if let spare = vlcSpare { spare.pause(); spare.audio?.isMuted = true; spareReady = false; spareSettling = false; settleSpare(spare) }
    }

    /// The loop's turn: the waiting player takes over. Without one, VLC's own loop turns by itself;
    /// `now` (B set behind playback, or a late turn) goes back by a seek at once.
    private func loopTurn(now: Bool) {
        turnWork = nil
        guard !stopped, let vlc, let loop = loopApplied else { return }
        if loop.full { ResumeCenter.shared.finished(file.entry) }
        if swapVLC() || !now { return }
        observedEnd = false
        vlc.time = Self.vlcTime(loop.start)
        clock.seconds = loop.start; hold(loop.start); updateSubtitle(); lastReport = nil
        if wantsPlay, !suspended, !vlc.isPlaying { vlc.play() }
    }

    // MARK: Time

    /// Apple's decoder reports its copy's time four times a second (and after every jump).
    private func timeChanged(_ value: Double) {
        guard !stopped, positionTrusted, value.isFinite else { return }
        let media = timeline?.media(at: value) ?? value
        report(media)
        // Whether the item loops itself can change without a word to this controller (it became a
        // picture, its queue changed): checked once a second.
        if CACurrentMediaTime() - lastLoopCheck > 1 { syncLoop() }
        if let line = timeline {
            let pass = line.pass(at: value)
            if pass > lastPass, loopApplied?.full == true { ResumeCenter.shared.finished(file.entry) }
            lastPass = pass
            // Half an hour of loop played: a fresh copy, all passes, goes on at the timeline's end.
            if pending == nil, buildTask == nil, playing, copyHolds, value >= line.total - max(6, buildCost * 2) * Double(effectiveRate) {
                rebuildEnd(line)
            }
        }
        // No timeline holding this loop (a saved stream, one that could not be built, one on its
        // way): back to A by a seek.
        if let loop = loopApplied, !loop.full, timeline == nil, pending == nil, buildTask == nil, playing, !scrubbing, !seeking, pendingSeek == nil, media >= loop.end - 0.05 {
            seekItem(to: loop.start, media: loop.start, resume: true)
        }
        if playing, positionTrusted { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration) }
    }

    /// The copy that goes on after a long loop's timeline: all passes, queued for its end.
    private func rebuildEnd(_ line: LoopTimeline) {
        guard let asset, let loop = loopApplied else { return }
        buildToken &+= 1
        let token = buildToken
        buildTask = Task { [weak self] in
            guard let self else { return }
            let built = await self.playable(loop, from: asset, lead: line.start, quick: false)
            if self.buildToken == token { self.buildTask = nil }
            guard !Task.isCancelled, !self.stopped, self.buildToken == token, self.loopApplied == loop, let queue = self.player as? AVQueuePlayer else { return }
            self.switchIn(built, queue: queue, place: line.start, cut: line.total)
        }
    }

    /// Whether the copy playing loops `loop` by itself.
    private func holds(_ loop: LoopRange) -> Bool {
        guard let timeline else { return false }
        return abs(timeline.start - loop.start) < 0.01 && abs(timeline.end - loop.end) < 0.01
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
        if length.isFinite, length > 0, length != duration { duration = length; syncLoop() }
        restoreVLCIfReady()
        loadVLCTracks()
    }

    fileprivate func vlcFrame(_ result: VLCMediaPlayerFrameStepResult, from id: ObjectIdentifier) {
        guard !stopped else { return }
        if let spare = vlcSpare, ObjectIdentifier(spare) == id { spareFrame(spare, result: result) }
        else if let vlc, ObjectIdentifier(vlc) == id { frameShown(result) }
    }

    private func frontState(_ vlc: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .playing:
            let first = !vlcHasPlayed
            vlcHasPlayed = true; setWaiting(false)
            if vlcStartedAt == nil { vlcStartedAt = CACurrentMediaTime() }
            // A drag keeps VLC paused (its frame steps draw the finger's place).
            if !scrubbing { if suspended || !wantsPlay { vlc.pause() } else { playing = true } }
            else if !frameBusy { vlc.pause() }
            syncOwnLoop(vlc)
            // Tracks often appear only once decoding starts.
            if first { loadVLCTracks() }
        case .opening: setWaiting(true)
        case .paused: setWaiting(false)
        case .stopped:
            setWaiting(false)
            guard vlcHasPlayed, !observedEnd else { break }
            // A loop's end that VLC's own loop did not take (it could not be set): the file opens again.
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
        // VLC's own loop went back to the start of a whole-item loop: a pass ended.
        if let loop = loopApplied, loop.full, let last = lastReport?.seconds, reported + 1 < last, last > loop.end - 1.5 { ResumeCenter.shared.finished(file.entry) }
        lastReport = (reported, CACurrentMediaTime())
        if positionTrusted || restoreSeconds == 0 { report(reported) }
        if (suspended || !wantsPlay) && !frameBusy && vlc.isPlaying { vlc.pause() }
        if CACurrentMediaTime() - lastLoopCheck > 1 { syncLoop() }
        if playing, !scrubbing, let loop = loopApplied {
            // Past an A–B loop's end without a turn (VLC's own loop not in place): back now.
            if !loop.full, reported > loop.end + LoopTiming.overrun { loopTurn(now: true) } else { scheduleTurn() }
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
                let target = min(restoreSeconds, duration)
                vlc.time = Self.vlcTime(target); clockHold = (target, CACurrentMediaTime() + 2.5)
                if !wantsPlay { showFrame(vlc); heldAt = target }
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
        guard file.entry.kind == .video, let target = playingAsset, duration > 0, !streamed else { return }
        let captured = edits
        if captured.visualIdentity {
            composition = nil
            if currentItem?.videoComposition != nil { currentItem?.videoComposition = nil }
            return
        }
        filterTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150)); try captured.validate(duration: duration)
                let look = try await VideoRendering.composition(asset: target, edits: captured)
                try Task.checkCancellation(); guard !stopped, !usingVLC else { return }
                // Built for the copy playing; a plain copy of the file keeps it for later ones too.
                if target === asset { composition = look }
                if currentItem?.asset === target { currentItem?.videoComposition = look }
                if !playing, let item = currentItem { await item.seek(to: item.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    /// Every VLC player of the file: the one in front and the one waiting.
    var vlcPlayers: [VLCMediaPlayer] { [vlc, vlcSpare].compactMap { $0 } }

    /// Audio or subtitles chosen on Apple's decoder: the copy playing takes them, or — a loop's
    /// timeline holds the tracks it was built with — a timeline with them takes over where it is.
    func applySelection(_ option: AVMediaSelectionOption?, in group: AVMediaSelectionGroup, for characteristic: AVMediaCharacteristic) {
        selections[characteristic] = (group, option)
        if timeline == nil, let item = currentItem, item.asset === asset { item.select(option, in: group) }
        else if timeline != nil { rebuildNative(at: seconds) }
        // A copy on its way was built with the old tracks: built again.
        else if pending != nil || buildTask != nil { rebuildNative() }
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

/// Apple's decoder's loop: one composition of the file up to the loop's end, then the loop again
/// and again. Video, the audio chosen and the subtitles chosen go in with the same ranges, so no
/// track ends before another at a turn (a track that is shorter leaves a gap, never a wait).
enum LoopComposer {
    /// A recording edited after it was made: it loops by a seek.
    struct Edited: Error {}

    /// `edited`: edited recordings are built too (Settings → Media).
    static func make(asset: AVURLAsset, timeline: LoopTimeline, audio: AVMediaSelectionOption?, legible: AVMediaSelectionOption?, edited: Bool = false) async throws -> AVMutableComposition {
        var sources: [AVAssetTrack] = []
        if let video = try await asset.loadTracks(withMediaType: .video).first {
            // A trimmed or retimed recording (Photos keeps what was cut away and plays a window of it;
            // slow motion stretches parts of it) does not repeat as pieces: its picture stalls while
            // the clock runs. It plays as it is and loops by a seek. (A short offset at the start is
            // only the encoder's own delay.)
            let plain = EditedRecording.plain(try await video.load(.segments).map(times))
            if !plain && !edited { throw Edited() }
            sources.append(video)
        }
        if let sound = try await pick(try await asset.loadTracks(withMediaType: .audio), matching: audio) { sources.append(sound) }
        if let legible {
            var candidates: [AVAssetTrack] = []
            for type in [AVMediaType.subtitle, .text, .closedCaption] { candidates += try await asset.loadTracks(withMediaType: type) }
            if let text = try await pick(candidates, matching: legible, fallback: false) { sources.append(text) }
        }
        guard !sources.isEmpty else { throw FMError.unsupported("Nothing to loop in this file.") }
        let composition = AVMutableComposition()
        let start = CMTime(value: CMTimeValue((timeline.start * 600).rounded()), timescale: 600)
        let end = CMTime(value: CMTimeValue((timeline.end * 600).rounded()), timescale: 600)
        // Where this copy begins in the media: its time 0 is the media at `lead` (the timeline's
        // own mapping, so the picture and the clock always agree).
        let lead = CMTime(value: CMTimeValue((timeline.lead * 600).rounded()), timescale: 600)
        let length = end - start
        for source in sources {
            guard let track = composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let available = try await source.load(.timeRange)
            var filled = CMTime.zero
            // The part of `from..<to` the source has, placed at `at`; what it lacks stays empty.
            func place(_ from: CMTime, _ to: CMTime, at: CMTime) throws {
                let range = CMTimeRange(start: from, end: to).intersection(available)
                guard range.duration > .zero else { return }
                let target = at + (range.start - from)
                if target > filled { track.insertEmptyTimeRange(CMTimeRange(start: filled, end: target)) }
                try track.insertTimeRange(range, of: source, at: target)
                filled = target + range.duration
            }
            try place(lead, end, at: .zero)
            var at = end - lead
            for _ in 0..<timeline.repeats {
                try place(start, end, at: at)
                at = at + length
            }
            if filled < at { track.insertEmptyTimeRange(CMTimeRange(start: filled, end: at)) }
            if source.mediaType == .video { track.preferredTransform = try await source.load(.preferredTransform) }
            try Task.checkCancellation()
        }
        return composition
    }

    /// Whether `asset` is a recording edited after it was made (see `EditedRecording`).
    static func isEdited(_ asset: AVAsset) async -> Bool {
        guard let video = try? await asset.loadTracks(withMediaType: .video).first, let segments = try? await video.load(.segments) else { return false }
        return !EditedRecording.plain(segments.map(times))
    }

    private static func times(_ segment: AVAssetTrackSegment) -> TrackSegmentTimes {
        let mapping = segment.timeMapping
        return TrackSegmentTimes(sourceStart: mapping.source.start.seconds, sourceDuration: mapping.source.duration.seconds,
                                 targetStart: mapping.target.start.seconds, targetDuration: mapping.target.duration.seconds, empty: segment.isEmpty)
    }

    /// The track playing `option` (by language), else the first enabled one (`fallback`).
    private static func pick(_ tracks: [AVAssetTrack], matching option: AVMediaSelectionOption?, fallback: Bool = true) async throws -> AVAssetTrack? {
        if let option, let wanted = option.extendedLanguageTag ?? option.locale?.identifier {
            for track in tracks {
                let tag = try await track.load(.extendedLanguageTag), code = try await track.load(.languageCode)
                if wanted == tag || (code.map { wanted.hasPrefix($0) } ?? false) { return track }
            }
        }
        guard fallback else { return nil }
        for track in tracks {
            if try await track.load(.isEnabled) { return track }
        }
        return tracks.first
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

/// A VLC player let go. Stopping runs on VLC's own threads, which may still read the file and draw
/// for a moment: the player — and with it its media, the stream it reads and the view it draws in —
/// stays alive until VLC reports it stopped (eight seconds at most), and only then goes. Freeing
/// it while it still opened or stopped was what crashed when VLC items were opened and closed
/// quickly. Its stream refuses reads from the start, so it stops at once.
final class VLCRetirement: NSObject, VLCMediaPlayerDelegate, @unchecked Sendable {
    @MainActor private static var retiring: [ObjectIdentifier: VLCRetirement] = [:]
    private let player: VLCMediaPlayer
    private let stream: EncryptedInputStream?
    private init(_ player: VLCMediaPlayer, stream: EncryptedInputStream?) { self.player = player; self.stream = stream }

    @MainActor static func retire(_ player: VLCMediaPlayer, stream: EncryptedInputStream?) {
        let retirement = VLCRetirement(player, stream: stream)
        retiring[ObjectIdentifier(player)] = retirement
        stream?.retire()
        player.delegate = retirement
        let state = player.state
        if state == .stopped || state == .nothingSpecial || state == .error { retirement.finish(after: 0.5) }
        else { player.stop(); retirement.finish(after: 8) }
    }

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        guard newState == .stopped || newState == .error else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(after: 0.5) } }
    }

    @MainActor private func finish(after delay: Double) {
        let id = ObjectIdentifier(player)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated {
                guard let held = VLCRetirement.retiring[id], held === self else { return }
                self.player.delegate = nil
                VLCRetirement.retiring[id] = nil
            }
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
