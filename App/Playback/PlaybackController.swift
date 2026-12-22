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
    @Published private(set) var persistentLoop: ABLoop?
    var persistLoop: ((ABLoop?) -> Void)?
    var canPersistLoop = true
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
    private var nativeGeneration = 0
    private var replacingForSeek = false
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
    private var seekWatch: DispatchSourceTimer?
    private var extendedSeekWait = false
    private var previewFrame: Int?
    /// How long seeks take on this file: pictures far from a key frame need many frames decoded.
    private var seekCost = 0.0

    // Loops.
    /// The loop in place now, compared with what is wanted.
    private var loopApplied: LoopRange?

    // VLC.
    /// The player waiting at the loop's start, where it waits, and how far it got.
    private var vlcSpare: VLCMediaPlayer?
    // libVLC's :start-time shifts BOTH its clock/length and all subsequent
    // seeks: input time zero is the requested position in the original file.
    private var inputOrigins: [ObjectIdentifier: Double] = [:]
    /// The seekability of a local file does not change when a VLC input drains.
    private var confirmedLocalIndex = false
    /// Short exact-duration MP4s can loop on one continuously decoded,
    /// memory-backed timeline instead of seeking or swapping every pass.
    private var repeatMovie: RepeatMovie?
    private var repeatBuild: Task<Void, Never>?
    private var repeatBuildAttempted = false
    private var repeatBuildMuted = false
    private var repeatGeneration = 0
    private var repeatStreams: [ObjectIdentifier: RepeatMovieStream] = [:]
    private var repeatPeriod: [ObjectIdentifier: Double] = [:]
    private var continuousReport: (seconds: Double, at: CFTimeInterval)?
    private var continuousSeek: (seconds: Double, until: CFTimeInterval)?
    private var repeatClock = VLCRepeatClock()
    private var frontSince = 0.0
    private var seekSince = 0.0
    /// For diagnostics and regression tests: accepted absolute time, never
    /// an unvalidated VLC watch-time interpolation.
    var confirmedContinuousTime: Double? { continuousRepeat ? continuousReport?.seconds : nil }
    private var vlcChoicesToRestore: (audio: String, subtitle: String)?
    var continuousRepeat: Bool { vlc.map { repeatPeriod[ObjectIdentifier($0)] != nil } ?? false }
    private var spareCue: Double?
    private var spareOpened = false
    private var spareOpenedAtCue = false
    private var confirmedCue: Double?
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
    private var turnDeadline: CFTimeInterval?
    private var lastReport: (seconds: Double, at: CFTimeInterval)?
    private var buffering = false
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
    private var scrubInFlight: Double?
    /// The place a paused VLC player was sought to and shows: playing starts from exactly there
    /// (after frame steps VLC itself would resume a little later).
    private var heldAt: Double?
    /// The muted standby is decoding ahead of the handoff.
    private var prerollStart: (seconds: Double, at: CFTimeInterval)?
    private var rolling: Bool { prerollStart != nil }
    /// Time spent restarting a stepped decoder before its media clock advances.
    private var resumeMeasurement: CFTimeInterval?
    private var resumeLatency = 0.045
    /// VLC failures after playing, recovered with a fresh player at the same place.
    private var recoveries = 0
    private var vlcRestored = false
    private var vlcHasPlayed = false

    // Clock.
    /// A place asked for (a seek, the end of a scrub), shown until the player reports being there.
    private var clockHold: (seconds: Double, until: CFTimeInterval)?

    private var waitWork: DispatchWorkItem?
    private var suspension = PlaybackSuspension()
    private var systemPauseAt: CFTimeInterval?
    private var filterTask: Task<Void, Never>?
    private var resumeAfterSeek = false
    private var suspended: Bool { suspension.active }
    private(set) var stopped = false
    private var started = false
    private var observedEnd = false
    private var restoreSeconds = 0.0
    private var hasDeferredStageSeek = false
    private var wantsPlay = true
    /// False until a remembered position has been restored: earlier times must not overwrite it.
    private var positionTrusted = false
    /// Preloaded next item: VLC must not start decoding (and make sound) before it is shown.
    var preparedOnly = false
    var legible: AVPlayerItemLegibleOutput?
    var legibleRelay: LegibleRelay?
    // The rendered caption stays valid until the next cue start/end. A rewind before the
    // sampled time naturally falls outside this range; replacing the track always resets it.
    var externalSubtitles: SubtitleTrack? { didSet { externalSubtitleWindow = nil } }
    var externalSubtitleWindow: Range<Double>?
    var subtitleTask: Task<Void, Never>?
    var externalTask: Task<Void, Never>?
    /// Assigned only by the stage that owns this exact media item and realm.
    var restorePictureInterface: (() -> Bool)?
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
        if !hasDeferredStageSeek, persistentLoop == nil, restoreSeconds == 0, let saved = ResumeCenter.shared.startPosition(for: file.entry) { restoreSeconds = saved; clock.seconds = saved; resumedFrom = saved }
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
            else if let reader = file.reader, let loader = EncryptedAssetLoader(reader: reader, name: file.entry.name, sourceID: file.id) { self.loader = loader; asset = loader.asset }
            guard asset != nil || usingVLC else { throw FMError.invalidData }
            // A host that refuses the playback session still plays (with the default session).
            if wantsPlay, !suspended { await MediaSession.shared.prepareAudio(for: self) }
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
            if usingVLC || !playable {
                usingVLC = true
                // When Repeat 1 is already selected, prepare the continuous
                // source before opening VLC, so even its first boundary does
                // not need a two-decoder handoff.
                let movie = await initialRepeatMovie(for: asset)
                try Task.checkCancellation(); guard !stopped, usingVLC else { return }
                startVLC(movie: movie); return
            }
            try await startNative(asset)
        } catch is CancellationError {} catch { if !stopped { self.error = error.localizedDescription } }
    }

    private func startNative(_ asset: AVURLAsset) async throws {
        guard !usingVLC, !stopped else { return }
        nativeGeneration &+= 1
        let generation = nativeGeneration
        let value = try await asset.load(.duration).seconds
        try Task.checkCancellation()
        guard !stopped, generation == nativeGeneration else { return }
        let length = value.isFinite && value > 0 && value < Double(Int64.max) / Double(LoopTimeline.timescale) ? value : 0
        // An item that loops from the start opens as its loop: no switch right away. The length is
        // published with the player (with both, the item counts as ready).
        boundStoredLoop(to: length)
        let wanted = wantedLoop(length: length)
        let built = await playable(wanted, from: asset, lead: 0, quick: true)
        try Task.checkCancellation(); guard !stopped, generation == nativeGeneration else { return }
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
            let token = seekToken
            let landed = await player.seek(to: Self.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation(); guard !stopped, self.player === player else { return }
            if landed, seekToken == token { clock.seconds = target }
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

    private func composed(_ asset: AVURLAsset, _ line: LoopTimeline) async -> AVComposition? {
        do {
            func choice(_ type: AVMediaCharacteristic) -> LoopComposer.Selection? {
                guard let selection = selections[type], let option = selection.option else { return nil }
                return LoopComposer.Selection(language: option.extendedLanguageTag ?? option.locale?.identifier,
                                              index: selection.group.options.firstIndex(of: option))
            }
            return try await LoopComposer.make(asset: asset, timeline: line, audio: choice(.audible), legible: choice(.legible),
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
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player, player.currentItem === self.currentItem else { return }
                self.timeChanged(player.currentTime().seconds)
            }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let owner = self; onMain { [weak player] in
                guard let player, owner?.player === player else { return }
                owner?.statusChanged(player.timeControlStatus)
            }
        })
        // A switch moved on to the next copy: that copy is the one to watch now.
        observations.append(player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            let owner = self; onMain { [weak player] in
                guard let player, owner?.player === player else { return }
                owner?.adopt(player.currentItem)
            }
        })
        // Item notifications concern this player's own copies only (other players post them too).
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated { guard let self, let item, item === self.currentItem else { return }; self.itemEnded(item) }
        })
        notificationTokens.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] notification in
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
        if previous != nil { invalidateSeek() }
        if clock.buffered != 0 { clock.buffered = 0 }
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
            if let timeline, !scrubbing {
                clockHold = nil
                report(timeline.media(at: item.currentTime().seconds))
                MediaSession.shared.timeChanged(self)
            }
            // Edits changed while the copy was built.
            if file.entry.kind == .video, !edits.visualIdentity, item.videoComposition == nil { applyEdits() }
        }
        // The one that played is gone; nothing else waits unless a switch is on its way.
        for other in queue.items() where other !== item && other !== pending?.item { queue.remove(other) }
        if queue.actionAtItemEnd != .none, pending == nil { queue.actionAtItemEnd = .none }
        itemObservations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let failed = item.status == .failed, message = item.error?.localizedDescription
            let owner = self; onMain { guard let owner, failed, !owner.stopped, item === owner.currentItem else { return }; owner.error = message ?? "Apple's decoder could not play this file. Try VLC."; owner.pause(user: false) }
        })
        itemObservations.append(item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            let end = item.loadedTimeRanges.map { $0.timeRangeValue.end.seconds }.filter(\.isFinite).max() ?? 0
            let owner = self; onMain {
                guard let owner, item === owner.currentItem else { return }
                // On a loop's timeline, past its lead-in everything up to the loop's end is loaded.
                let media = owner.timeline.map { end > 0 ? min($0.end, $0.lead + end) : 0 } ?? end
                if abs(owner.clock.buffered - media) >= 0.5 { owner.clock.buffered = media }
            }
        })
        itemObservations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            // A copy not yet decoding reports zero: the picture keeps its known shape meanwhile.
            guard size.width > 0, size.height > 0 else { return }
            let owner = self; onMain { if item === owner?.currentItem, owner?.videoSize != size { owner?.videoSize = size } }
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
            systemPauseAt = CACurrentMediaTime()
            playing = false; wantsPlay = false; boosted = false
            if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
            MediaSession.shared.changed(self)
        }
    }

    /// The copy playing reached its end: the item's end, or the end of a long loop's timeline.
    private func itemEnded(_ item: AVPlayerItem) {
        guard !stopped, !observedEnd, !scrubbing, wantsPlay, !replacingForSeek, let queue = player as? AVQueuePlayer else { return }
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

    private func startVLC(movie: RepeatMovie? = nil, absoluteRestore: Bool = false) {
        teardownNative()
        if let movie {
            repeatMovie = movie; repeatBuildAttempted = true; repeatBuildMuted = muted
            duration = movie.duration; loopApplied = wantedLoop(length: movie.duration)
        }
        // Opened at the remembered place: no picture of the file's start first.
        let start = movie == nil && !absoluteRestore && !loopsItself() && loop?.complete != true && restoreSeconds > 0.5 ? restoreSeconds : nil
        let vlc = makeVLCPlayer(start: start, paused: false, movie: movie)
        if movie != nil { vlc.timeChangeUpdateInterval = 0.05 }
        else if duration > 0 && duration <= 3 && loopsItself() && file.entry.kind == .video { configureShortClock(vlc) }
        self.vlc = vlc
        frontSince = CACurrentMediaTime()
        repeatClock.reset(seconds: movie != nil ? 0 : nil, at: frontSince)
        vlcSlots = [vlc, nil]; setFront(0)
        if let view = slotViews[0]?.view { attach(view: view, slot: 0) }
        vlcRestored = false; vlcHasPlayed = false; buffering = false; positionTrusted = false; continuousSeek = nil
        setWaiting(false)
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
    private func makeVLCPlayer(start: Double?, paused: Bool, movie: RepeatMovie? = nil) -> VLCMediaPlayer {
        let player = VLCMediaPlayer()
        player.timeChangeUpdateInterval = 0.25
        let relay = VLCRelay(owner: self, player: player)
        relays[ObjectIdentifier(player)] = relay; player.delegate = relay
        player.media = makeVLCMedia(for: player, start: start, paused: paused, movie: movie)
        return player
    }

    /// The file as VLC media for `player`: a private file through its own decrypting stream.
    /// `start` opens it there; `paused` stops at the first picture (a loop's waiting player).
    private func makeVLCMedia(for player: VLCMediaPlayer, start: Double?, paused: Bool, movie: RepeatMovie? = nil) -> VLCMedia? {
        let media: VLCMedia?
        let id = ObjectIdentifier(player)
        repeatStreams.removeValue(forKey: id)?.retire()
        repeatPeriod[id] = nil
        if let movie {
            let stream = RepeatMovieStream(movie)
            media = VLCMedia(stream: stream)
            if media != nil { repeatStreams[id] = stream; repeatPeriod[id] = movie.duration }
        } else if let streamURL { media = VLCMedia(url: streamURL) }
        else if let reader = file.reader {
            let stream = EncryptedInputStream(reader: reader)
            vlcStreams.updateValue(stream, forKey: ObjectIdentifier(player))?.retire()
            media = VLCMedia(stream: stream)
        } else if let url = file.url { media = VLCMedia(url: url) }
        else { media = nil }
        inputOrigins[id] = nil
        if let start, start > 0.001, media != nil {
            let origin = (start * 1000).rounded() / 1000
            inputOrigins[id] = origin
            media?.addOption(":start-time=" + String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), origin))
        }
        if paused { media?.addOption(":start-paused") }
        return media
    }

    /// The file opened again in `vlc` at `start`, playing: after VLC stopped at the end (it can
    /// only play on by opening the file again). New media, so no option of the first opening
    /// (its start) applies again.
    private func reopenVLC(_ vlc: VLCMediaPlayer, at start: Double) {
        vlc.media = makeVLCMedia(for: vlc, start: start > 0.05 && !continuousRepeat ? start : nil, paused: false, movie: continuousRepeat ? repeatMovie : nil)
        ownLoops[ObjectIdentifier(vlc)] = nil
        vlcRestored = true; positionTrusted = true
        observedEnd = false; lastReport = nil; continuousReport = nil; continuousSeek = nil
        frontSince = CACurrentMediaTime(); repeatClock.reset(seconds: start, at: frontSince)
        clock.seconds = start; hold(start); updateSubtitle()
        vlc.rate = effectiveRate
        vlc.play()
    }

    /// A slot's view (`VLCSlotView`), where its player draws. Only the front slot shows.
    func attach(view: UIView, slot: Int) {
        slotViews[slot] = WeakView(view: view)
        guard let player = vlcSlots[slot] else { return }
        // Retiring VLC outputs can still add or remove subviews. Give each
        // decoder its own canvas so a late teardown cannot cover its successor.
        let canvas = (player.drawable as? VLCDrawableView) ?? VLCDrawableView(frame: view.bounds)
        let alpha: CGFloat = slot == frontSlot ? 1 : 0
        if canvas.alpha != alpha { canvas.alpha = alpha }
        if canvas.superview !== view { view.addSubview(canvas) }
        if player.drawable as? UIView !== canvas { player.drawable = canvas }
    }

    /// Shows the slot of the player now in front, in the same instant it takes over.
    private func setFront(_ slot: Int) {
        frontSlot = slot
        UIView.performWithoutAnimation {
            for (index, player) in vlcSlots.enumerated() {
                (player?.drawable as? UIView)?.alpha = index == slot ? 1 : 0
            }
        }
    }

    private func release(_ player: VLCMediaPlayer) {
        let id = ObjectIdentifier(player)
        relays[id] = nil; ownLoops[id] = nil; inputOrigins[id] = nil; repeatStreams.removeValue(forKey: id)?.retire(); repeatPeriod[id] = nil
        (player.drawable as? VLCDrawableView)?.removeFromSuperview()
        VLCRetirement.retire(player, stream: vlcStreams.removeValue(forKey: id))
        if let slot = vlcSlots.firstIndex(where: { $0 === player }) { vlcSlots[slot] = nil }
    }

    private func teardownNative() {
        nativeGeneration &+= 1
        cancelBuild(); invalidateSeek()
        filterTask?.cancel(); filterTask = nil
        clockHold = nil; clock.buffered = 0
        if pictureInPicture != nil { stopPictureInPicture() }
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
        if scrubbing { endScrub() }
        if resumeAfterSeek { wantsPlay = true; resumeAfterSeek = false }
        restoreSeconds = seconds; usingVLC = true; startVLC()
    }

    /// Back from VLC to Apple's decoder (system Picture in Picture, AirPlay, saving frames), where it can play the file.
    func switchToApple() {
        guard usingVLC, applePlayable, let asset, !stopped else { return }
        if scrubbing { endScrub() }
        if resumeAfterSeek { wantsPlay = true; resumeAfterSeek = false }
        restoreSeconds = seconds; positionTrusted = false
        teardownVLC()
        usingVLC = false; seekable = true; setWaiting(false); error = nil
        Task { [weak self] in
            guard let self else { return }
            do { try await self.startNative(asset) } catch is CancellationError {} catch { if !self.stopped { self.error = error.localizedDescription } }
        }
    }

    private func teardownVLC() {
        confirmedLocalIndex = false; vlcChoicesToRestore = nil
        repeatClock.reset()
        clearRepeatMovie()
        dropSpare(restoreSafetyLoop: false); vlcStartedAt = nil; resumeLatency = 0.045
        frameToken &+= 1; clockHold = nil; setWaiting(false)
        if let vlc { release(vlc) }
        teardownTracks()
        vlc = nil; loopApplied = nil; lastReport = nil
        frameBusy = false; scrubTarget = nil; scrubLanded = nil; scrubInFlight = nil; heldAt = nil
        vlcStreams.values.forEach { $0.retire() }; vlcStreams.removeAll(); relays.removeAll(); ownLoops.removeAll()
        repeatStreams.values.forEach { $0.retire() }; repeatStreams.removeAll(); repeatPeriod.removeAll()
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
        let failedContinuous = continuousRepeat
        teardownVLC(); repeatBuildAttempted = failedContinuous; wantsPlay = resume; startVLC()
        return true
    }

    func stop() {
        guard !stopped else { return }
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        ResumeCenter.shared.flush(for: file.entry)
        stopped = true
        stopPictureInPicture()
        MediaSession.shared.unregister(self)
        seekWatch?.cancel(); seekWatch = nil
        filterTask?.cancel(); externalTask?.cancel(); waitWork?.cancel()
        teardownNative()
        teardownVLC()
        loader = nil; pendingSeek = nil; ended = nil; navigate = nil; intent = nil; persistLoop = nil
        server?.stop(); server = nil
    }

    /// Waits shorter than a third of a second (a quick seek, a switch) show no spinner.
    private func setWaiting(_ value: Bool) {
        guard value else {
            waitWork?.cancel(); waitWork = nil
            if waiting { waiting = false }
            return
        }
        guard !waiting, waitWork == nil else { return }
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
    @discardableResult private func report(_ media: Double) -> Bool {
        guard media.isFinite, !stopped, !scrubbing, !seeking, !replacingForSeek else { return false }
        let now = CACurrentMediaTime()
        if let held = clockHold {
            let tolerance = max(0.08, Double(effectiveRate) * 0.32)
            if abs(media - held.seconds) > tolerance, now < held.until { return false }
            clockHold = nil
        }
        let value = duration > 0 ? min(duration, max(0, media)) : max(0, media)
        if value != clock.seconds { clock.seconds = value; updateSubtitle() }
        return true
    }

    var canMeasureDrift: Bool {
        guard timelineRate > 0, seekable, !stopped, !seeking, !replacingForSeek,
              positionTrusted, clockHold == nil, duration > 0 else { return false }
        if usingVLC {
            guard !buffering, let lastReport else { return false }
            return CACurrentMediaTime() - lastReport.at <= 0.35
        }
        return player?.timeControlStatus == .playing
    }

    /// Only visible timeline controls call this at display cadence. Apple exposes
    /// the actual player clock, including stalls and turns within a composition.
    /// VLC time is cached, so advance only briefly from its last accepted event.
    func timelinePosition() -> Double {
        guard timelineRate > 0, !seeking, !replacingForSeek, clockHold == nil, positionTrusted else { return seconds }
        if usingVLC {
            guard let report = lastReport else { return seconds }
            if let vlc, let period = repeatPeriod[ObjectIdentifier(vlc)] {
                // Do not project through the boundary before VLC itself
                // reports it: that would reset the slider early, then bounce
                // back to the last frame on a delayed decoder clock sample.
                return LoopTiming.projected(seconds: report.seconds, age: CACurrentMediaTime() - report.at,
                                            rate: timelineRate, end: period)
            }
            return LoopTiming.projected(seconds: report.seconds, age: CACurrentMediaTime() - report.at,
                                        rate: timelineRate, end: loopApplied?.end ?? duration)
        }
        guard player?.currentItem === currentItem else { return seconds }
        return playerSeconds ?? seconds
    }

    // MARK: Transport

    private var effectiveRate: Float { boosted ? max(2, rate) : rate }
    /// The speed the timeline's thumb glides at between time reports (0: it stays).
    var timelineRate: Double { playing && !scrubbing && !waiting ? Double(effectiveRate) : 0 }

    func play(user: Bool = true) {
        guard !stopped, !suspended else { return }
        // A scrub whose end never came (its timeline went away under the finger) ends here.
        if scrubbing { scrubbing = false; scrubRate = 1; scrubTarget = nil; scrubLanded = nil; scrubInFlight = nil; if let vlc { leaveVLCScrub(vlc) } }
        resumeAfterSeek = false
        systemPauseAt = nil; wantsPlay = true; preparedOnly = false
        if duration > 0, seconds >= duration - 0.05, loop?.complete != true { seek(0) }
        observedEnd = false; playing = true
        if user { resumedFrom = nil }
        if let vlc {
            frameToken &+= 1; frameBusy = false
            // Stopped at the end: VLC plays on only by opening the file again.
            if vlcHasPlayed, vlc.state == .stopped { reopenVLC(vlc, at: seconds < duration - 0.05 ? seconds : 0) }
            else {
                if needsFreshLoopInput {
                    let position = continuousRepeat ? repeatClock.seconds : seconds
                    repeatClock.reset(seconds: position, at: CACurrentMediaTime())
                }
                if let held = heldAt { seekVLC(vlc, to: held) }
                vlc.rate = effectiveRate; vlc.play()
            }
            heldAt = nil
            // Resume can be followed by a jump straight to the last seconds.
            // Start warming now, without first arming a competing rewind.
            syncLoop()
        } else { player?.playImmediately(atRate: effectiveRate) }
        MediaSession.shared.changed(self)
        if user { intent?(.play) }
    }

    func pause(user: Bool = true, preservingSuspension: Bool = false) {
        systemPauseAt = nil
        if !preservingSuspension { suspension.cancelResume() }
        let was = playing
        resumeAfterSeek = false
        if was, !usingVLC, let time = playerSeconds { report(time) }
        if was, continuousRepeat {
            // Snapshot the projected current frame rather than displaying
            // the previous callback's old slider value until pause settles.
            let time = timelinePosition()
            if time.isFinite { clock.seconds = time; updateSubtitle() }
        }
        wantsPlay = false; player?.pause(); vlc?.pause(); playing = false; boosted = false
        cancelTurn(); lastReport = nil; continuousReport = nil
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
        // Quick pauses and plays do not each write the positions; closing and leaving the app do.
        if was { ResumeCenter.shared.flush(for: file.entry, ifOlderThan: 30) }
        MediaSession.shared.changed(self)
        if user { intent?(.pause) }
    }

    func toggle() { if playing { pause() } else { play() } }

    func replay() {
        guard duration > 0, !stopped else { return }
        observedEnd = false
        if let vlc, vlcHasPlayed, vlc.state == .stopped { wantsPlay = true; playing = true; reopenVLC(vlc, at: 0); MediaSession.shared.changed(self); return }
        resumeAfterSeek = true; seek(0); if !scrubbing, !seeking, pendingSeek == nil { finishSeek() }
    }

    func setRate(_ value: Float, user: Bool = true) {
        guard !stopped, value.isFinite else { return }
        let position = timelinePosition()
        rate = min(3, max(0.25, value))
        changeSpeed(at: position)
        MediaSession.shared.changed(self)
        if user { intent?(.rate(rate)) }
    }

    private func changeSpeed(at position: Double) {
        guard playing else { return }
        if let vlc {
            cancelTurn()
            vlc.rate = effectiveRate
            if needsFreshLoopInput { repeatClock.reset(seconds: continuousRepeat ? repeatClock.seconds : position, at: CACurrentMediaTime()) }
            continuousReport = nil
            if lastReport != nil { lastReport = (position, CACurrentMediaTime()); if !continuousRepeat { scheduleTurn() } }
        } else { player?.rate = effectiveRate }
    }

    /// Holding a finger on the video plays at 2× until it lifts.
    func setBoost(_ value: Bool) {
        guard !stopped, boosted != value else { return }
        let position = timelinePosition()
        boosted = value
        changeSpeed(at: position)
        MediaSession.shared.timeChanged(self)
    }

    func beginScrub() {
        guard !scrubbing, !stopped, duration > 0 else { return }
        resumeAfterSeek = playing || resumeAfterSeek
        previewFrame = nil
        scrubOrigin = timelinePosition()
        if scrubOrigin != seconds { clock.seconds = scrubOrigin }
        cancelBuild(); cancelSwitch()
        wantsPlay = false; player?.pause(); playing = false
        cancelTurn()
        scrubbing = true; scrubRate = 1; observedEnd = false
        MediaSession.shared.changed(self)
        // VLC stays paused while dragging: each new picture under the finger is sought and drawn
        // with a frame step, one at a time (the newest place next), so it never plays on by
        // itself. Its own loop is off meanwhile (it would pull the picture back to A).
        if let vlc {
            vlc.audio?.isMuted = true; scrubLanded = nil; scrubInFlight = nil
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
        guard scrubbing else { return }
        // In 1 % steps and only on change: everything observing the controller redraws on a publish.
        let step = rate.isFinite ? min(1, max(0.01, (rate * 100).rounded() / 100)) : 1
        if step != scrubRate { scrubRate = step }
        seek(target)
    }

    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false; scrubRate = 1
        // The final exact seek supersedes an expensive approximate preview now,
        // without blocking behind its watchdog.
        if seeking { invalidateSeek(); currentItem?.cancelPendingSeeks() }
        // The newest place still waiting for its turn is sought now, below.
        if scrubTarget != nil || scrubInFlight != nil { scrubLanded = nil }
        scrubTarget = nil; scrubInFlight = nil
        if let vlc { leaveVLCScrub(vlc) }
        seek(seconds)
        if !seeking && pendingSeek == nil && !replacingForSeek { finishSeek() }
        intent?(.seek(seconds))
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration) }
    }

    /// Seeks by `delta` seconds as one user action (buttons, keys, double-tap).
    func jump(_ delta: Double) {
        guard duration > 0 else { return }
        go(to: seconds + delta)
    }

    /// A saved group on the shelf receives synchronized seeks without opening a
    /// decoder just to move its future start position.
    @discardableResult func setDeferredStageSeek(to requested: Double) -> Bool {
        guard !started, !stopped, requested.isFinite else { return false }
        hasDeferredStageSeek = true; restoreSeconds = max(0, requested); clock.seconds = restoreSeconds
        return true
    }

    /// A playing decoder continues through ordinary seeks. Only a paused scrub
    /// needs an explicit resume when its final seek finishes.
    func go(to target: Double, user: Bool = true) {
        guard duration > 0, !stopped, target.isFinite else { return }
        seek(target)
        if user { intent?(.seek(seconds)) }
    }

    var fps: Double { FrameMath.fps(frameRate) }
    var currentFrame: Int { FrameMath.frame(at: seconds, fps: fps) }
    var frameCount: Int { FrameMath.count(duration: duration, fps: fps) }

    /// Shows frame `frame` (paused), exactly.
    func go(toFrame frame: Int) {
        guard duration > 0, !stopped else { return }
        pause(user: false)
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
        pause(user: false); heldAt = nil
        clockHold = nil
        if let vlc { if direction > 0 { vlc.gotoNextFrame() } else { vlc.gotoPreviousFrame() } }
        else if let item = player?.currentItem, direction > 0 ? item.canStepForward : item.canStepBackward { item.step(byCount: direction) }
        if user { intent?(.step(direction)) }
    }

    /// Where a seek to `time` lands: past an A–B loop's end at its start, at a repeating item's
    /// very end at its start (while dragging, the finger decides).
    private func targetFor(_ time: Double) -> Double {
        let target = min(duration, max(0, time))
        guard !scrubbing, let loop = loopApplied ?? wantedLoop() else { return target }
        // Paused, a repeating item stays exactly where it was put, its very end included (its
        // last picture): it starts over only when it plays. VLC does not turn its own loop while
        // paused; a loop's timeline (Apple's decoder) holds its end a millisecond inside.
        if loop.full, !wantsPlay, !resumeAfterSeek { return usingVLC ? target : min(target, max(loop.start, loop.end - 0.001)) }
        return LoopTiming.target(target, start: loop.start, end: loop.end, full: loop.full)
    }

    func seek(_ requested: Double) {
        guard !stopped, requested.isFinite, duration > 0 else { return }
        let target = targetFor(requested)
        if let vlc, target + 0.0005 < origin(of: vlc) {
            // A prepared segment cannot seek before its physical start. Switch
            // back to the original input once, retaining the latest user intent.
            restoreSeconds = target; clock.seconds = target; updateSubtitle()
            let choices = (audio: audioChoice, subtitle: subtitleChoice)
            teardownVLC()
            vlcChoicesToRestore = choices
            startVLC(absoluteRestore: true)
            return
        }
        if let vlc, !vlc.isSeekable {
            if !vlcRestored && streamURL == nil {
                // A second drag/jump supersedes the pending restore while
                // the replacement local decoder is still opening.
                restoreSeconds = target; clock.seconds = target; hold(target); updateSubtitle()
                return
            }
            if !scrubbing {
                clockHold = nil
                if let value = vlc.time.value?.doubleValue { report(mediaTime(value / 1000, player: vlc)) }
                finishSeek()
            }
            return
        }
        if clock.seconds != target { clock.seconds = target }
        hold(target)
        updateSubtitle()
        cancelTurn(); lastReport = nil; continuousReport = nil
        if let vlc {
            pendingSeek = nil
            if playing, !scrubbing, let loop = loopApplied, loop.full,
               vlcSpare == nil, spareWanted(loop), seamlessAllowed { cueSpare(at: loop.start) }
            if !scrubbing, !wantsPlay, !resumeAfterSeek {
                heldAt = target
                syncOwnLoop(vlc)
            }
            if scrubbing {
                // The picture follows the finger: the newest place, a new picture at a time.
                scrubTarget = target; seekScrub(vlc)
            } else {
                // Only skip a seek if the decoder confirmed the requested picture.
                // An outstanding frame step can still belong to the preceding jump.
                let landed = scrubLanded.map { sameFrame($0, target) } == true && closeToFrame(vlc, target)
                scrubLanded = nil
                if !landed { seekVLC(vlc, to: target) }
                if !wantsPlay && !resumeAfterSeek {
                    if vlc.isPlaying { vlc.pause() }
                    if !landed { showFrame(vlc) }
                    verifyPausedFrame(vlc, target: target)
                } else { heldAt = landed ? target : nil }
                finishSeek()
                MediaSession.shared.timeChanged(self)
            }
            return
        }
        // A switch on its way, or a place this copy cannot show (before where it begins): the right
        // copy is built to begin there and takes over at once.
        let time = timeline.map { $0.time(of: target) } ?? target
        if scrubbing, file.entry.kind == .video, frameRate > 0, let time {
            let frame = FrameMath.frame(at: time, fps: fps)
            guard previewFrame != frame else { return }
            previewFrame = frame
        }
        if !scrubbing {
            if time == nil || !copyHolds {
                rebuildNative(at: target)
                return
            }
            cancelBuild(); cancelSwitch()
        }
        guard let time else { return }
        pendingSeek = time
        if seeking, extendedSeekWait { seekDeadline(seekToken) } else { drainSeek() }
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
        scrubInFlight = target; heldAt = target
        if vlc.isPlaying { vlc.pause() }
        seekVLC(vlc, to: target)
        showFrame(vlc)
    }

    private func closeToFrame(_ player: VLCMediaPlayer, _ target: Double) -> Bool {
        guard let ms = player.time.value?.doubleValue, ms >= 0 else { return false }
        return abs(mediaTime(ms / 1000, player: player) - target) <= max(0.08, 2 / fps)
    }

    /// A jump immediately followed by a pause and a scrub can finish out of order.
    /// Reissue only the current target once the pause settles. A permanently
    /// refused seek reports its real position instead of pinning the slider.
    private func verifyPausedFrame(_ player: VLCMediaPlayer, target: Double, retried: Bool = false) {
        let token = frameToken
        DispatchQueue.main.asyncAfter(deadline: .now() + (retried ? 0.75 : 0.22)) { [weak self, weak player] in
            MainActor.assumeIsolated {
                guard let self, let player, self.vlc === player, self.frameToken == token,
                      self.heldAt == target, !self.scrubbing, !self.playing, !self.stopped else { return }
                self.clockHold = nil
                guard !self.closeToFrame(player, target) else { return }
                if !retried, player.isSeekable {
                    self.seekVLC(player, to: target)
                    self.showFrame(player)
                    self.verifyPausedFrame(player, target: target, retried: true)
                } else if let ms = player.time.value?.doubleValue, ms >= 0 {
                    let media = self.mediaTime(ms / 1000, player: player)
                    self.heldAt = media
                    self.report(media)
                    MediaSession.shared.timeChanged(self)
                }
            }
        }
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
        guard frameBusy else { return }
        if result == .pending, let vlc { vlc.gotoNextFrame(); return }
        frameBusy = false
        if let target = scrubInFlight {
            scrubInFlight = nil
            if result == .success, let vlc, closeToFrame(vlc, target) { scrubLanded = target }
            else { scrubLanded = nil }
        }
        // A drag's newest place waited for this picture.
        if scrubbing, scrubTarget != nil, let vlc { seekScrub(vlc) }
    }

    /// One dormant watchdog per controller instead of one delayed closure per
    /// decoded preview frame. The final scrub target always supersedes previews.
    private func watchSeek(token: Int) {
        if seekWatch == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.activate()
            seekWatch = timer
        }
        extendedSeekWait = false
        seekWatch?.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.seekDeadline(token) }
        }
        seekWatch?.schedule(deadline: .now() + 1.5, leeway: .milliseconds(50))
    }

    private func seekDeadline(_ token: Int) {
        guard !stopped, seeking, seekToken == token else { return }
        switch PlaybackSeekDeadline.action(dragging: scrubbing, hasNewer: pendingSeek != nil, extended: extendedSeekWait) {
        case .waitForDecoder:
            // A slow exact seek is still in flight. Keep its thumb and
            // resume intent; only AVPlayer's finished=true acknowledges it.
            extendedSeekWait = true
            seekWatch?.schedule(deadline: .now() + 10, leeway: .milliseconds(100))
        case .supersede, .abandon:
            currentItem?.cancelPendingSeeks()
            seekLanded(token: token, finished: false, begun: nil, dragging: scrubbing)
        }
    }

    private func invalidateSeek() {
        seekWatch?.schedule(deadline: .distantFuture)
        seekToken &+= 1
        pendingSeek = nil; seeking = false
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
            before = CMTime(seconds: max(0, min(slack, target - around.lowerBound)), preferredTimescale: LoopTimeline.timescale)
            after = CMTime(seconds: max(0, min(slack, around.upperBound - target - 1.0 / Double(LoopTimeline.timescale))), preferredTimescale: LoopTimeline.timescale)
        }
        let begun = CACurrentMediaTime(), dragging = scrubbing
        seekToken &+= 1
        let token = seekToken
        watchSeek(token: token)
        player.seek(to: Self.time(target), toleranceBefore: before, toleranceAfter: after) { [weak self] finished in
            let owner = self
            onMain { owner?.seekLanded(token: token, finished: finished, begun: begun, dragging: dragging) }
        }
    }

    private func seekLanded(token: Int, finished: Bool, begun: CFTimeInterval?, dragging: Bool) {
        guard !stopped, seekToken == token, seeking else { return }
        seekWatch?.schedule(deadline: .distantFuture)
        seeking = false
        // Falls slowly, so fast key-frame seeks do not switch exactness back on at once.
        if finished, let begun, dragging { seekCost = max(CACurrentMediaTime() - begun, seekCost * 0.97) }
        if pendingSeek != nil { drainSeek(); return }
        if !scrubbing {
            if !finished { resumeAfterSeek = false }
            // Success or a genuine cancellation: show the verified decoder
            // time. A cancelled final scrub stays paused, never plays old audio.
            clockHold = nil
            if let time = playerSeconds { report(time) }
            finishSeek()
            MediaSession.shared.timeChanged(self)
        }
    }

    /// A seek to a time of the copy playing (a loop's timeline), showing `media`.
    private func seekItem(to time: Double, media: Double, resume: Bool) {
        guard player != nil, !stopped else { return }
        observedEnd = false
        clock.seconds = media; hold(media); updateSubtitle()
        pendingSeek = time
        if seeking, extendedSeekWait { seekDeadline(seekToken) } else { drainSeek() }
        if resume, wantsPlay, !suspended, let player, player.rate == 0 { player.playImmediately(atRate: effectiveRate) }
    }

    private func finishSeek() { if resumeAfterSeek, !replacingForSeek, !scrubbing, !seeking { play(user: false) } }

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: LoopTimeline.timescale) }
    static func vlcTime(_ seconds: Double) -> VLCTime {
        // VLCKit converts milliseconds to signed microseconds internally.
        let value = seconds.isFinite ? min(Double(Int64.max / 1_000 - 1), max(0, seconds * 1_000)) : 0
        return VLCTime(number: NSNumber(value: Int64(value.rounded())))
    }

    // MARK: Loops (A–B, repeat one)

    func toggleLoop() {
        guard duration > 0, !stopped else { return }
        loop = ABLoop.next(loop, at: seconds, duration: duration)
        if loop == nil { savePersistentLoop(nil) }
        syncLoop()
    }
    func clearLoop() { loop = nil; savePersistentLoop(nil); syncLoop() }
    func configurePersistentLoop(_ value: ABLoop?) { persistentLoop = value.flatMap { $0.persistable ? $0 : nil } }
    func togglePersistentLoop() {
        guard canPersistLoop, !stopped, let loop, loop.persistable else { return }
        savePersistentLoop(persistentLoop == loop ? nil : loop)
    }
    private func savePersistentLoop(_ value: ABLoop?) {
        guard canPersistLoop, persistentLoop != value else { return }
        persistentLoop = value; persistLoop?(value)
    }
    /// A replacement file may be shorter than the previously saved loop.
    /// Never seek to EOF and make it appear frozen. Keep this normalization
    /// in memory, not a periodic metadata write as decoder length fluctuates.
    private func boundStoredLoop(to length: Double) {
        guard length.isFinite, length > 0, let saved = persistentLoop else { return }
        let start = saved.start
        let end = min(length, saved.end ?? length)
        if end - start < ABLoop.minimumLength {
            if loop == saved { loop = nil }
            persistentLoop = nil
            if restoreSeconds >= length { restoreSeconds = 0; clock.seconds = 0 }
        } else if end != saved.end {
            let bounded = ABLoop(start: start, end: end)
            if loop == saved { loop = bounded }
            persistentLoop = bounded
            if restoreSeconds >= end { restoreSeconds = start; clock.seconds = start }
        }
    }
    /// Fine-tunes the loop: A and/or B moved to these times (the loop stays inside the media and
    /// long enough).
    func placeLoop(start: Double? = nil, end: Double? = nil) {
        guard let current = loop, duration > 0, !stopped else { return }
        let placed = current.placing(start: start, end: end, duration: duration)
        guard placed != current else { return }
        loop = placed
        if persistentLoop != nil, placed.persistable { savePersistentLoop(placed) }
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

    func loopPreferenceChanged() {
        guard !stopped else { return }
        if usingVLC { syncLoop(); return }
        guard editedRecording || edited else { return }
        edited = !UserDefaults.standard.bool(forKey: Self.seamlessEditedKey)
        unbuildable = nil
        if loopApplied != nil, !scrubbing { rebuildNative(at: seconds) }
    }

    /// Puts the wanted loop in place when it changed. On VLC a player waits at A already while
    /// only A is set, so setting B goes back there at once.
    func syncLoop() {
        guard !stopped, duration > 0 else { return }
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
            if !scrubbing { rebuildNative(at: seeking || replacingForSeek ? targetFor(seconds) : nil) }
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

    private func cancelBuild() {
        buildTask?.cancel(); buildTask = nil
        buildToken &+= 1; replacingForSeek = false
    }

    /// Builds the copy for the loop now wanted (or the plain file) off the main thread and switches
    /// it in: where `media` asks, at once; else — playing — a moment ahead, exactly where the copy
    /// playing gets there (or at the new loop's end, its first turn); else at once where it is.
    private func rebuildNative(at media: Double? = nil) {
        cancelBuild(); cancelSwitch()
        guard let asset, let queue = player as? AVQueuePlayer else { return }
        let wanted = loopApplied
        let plan = planSwitch(queue, at: media)
        replacingForSeek = media != nil
        if replacingForSeek { invalidateSeek() }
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
        let requested = replacingForSeek
        replacingForSeek = false
        // A plain item cannot join the queue at a nonzero source time. Keep
        // the current plain decoder when a composition couldn't be built.
        if built.timeline == nil, let loop = loopApplied {
            unbuildable = loop
            if timeline == nil {
                let now = playerSeconds ?? seconds
                if requested || now >= loop.end {
                    let target = requested ? place : loop.start
                    seekItem(to: target, media: target, resume: wantsPlay)
                }
                return
            }
        } else { unbuildable = nil }
        for other in queue.items() where other !== queue.currentItem { queue.remove(other) }
        guard let current = queue.currentItem, queue.canInsert(built.item, after: current) else {
            clockHold = nil
            if let actual = playerSeconds { report(actual) }
            finishSeek()
            return
        }
        queue.insert(built.item, after: current)
        pending = Switch(item: built.item, asset: built.asset, timeline: built.timeline)
        let now = queue.currentTime().seconds
        if built.timeline != nil, let cut, now.isFinite, now < cut - 0.03 {
            // The copy playing ends exactly at the cut; the queue moves on into the new one, which
            // begins right there.
            current.forwardPlaybackEndTime = Self.time(cut)
            queue.actionAtItemEnd = .advance
            return
        }
        // At once (late, paused, or asked): the new copy begins at `place` — the file itself is put
        // there once it plays.
        let destination: Double
        if requested { destination = place }
        else if let here = playerSeconds, loopApplied == nil || cut != nil {
            destination = targetFor(here)
        } else { destination = built.timeline?.lead ?? place }
        queue.advanceToNextItem()
        adopt(queue.currentItem)
        let offset = built.timeline.map { $0.time(of: destination) } ?? destination
        if let offset, offset > 0.001 {
            seekItem(to: offset, media: destination, resume: wantsPlay)
        } else {
            clockHold = nil
            clock.seconds = built.timeline?.lead ?? destination
            updateSubtitle()
            finishSeek()
        }
        if wantsPlay, !suspended, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) }
        MediaSession.shared.timeChanged(self)
    }

    private func cancelSwitch() {
        guard let switching = pending else { return }
        if player?.currentItem === switching.item {
            adopt(switching.item)
            return
        }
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

    private func clearRepeatMovie() {
        repeatGeneration &+= 1
        repeatBuild?.cancel(); repeatBuild = nil
        repeatMovie = nil; repeatBuildAttempted = false; continuousReport = nil; continuousSeek = nil
    }

    private func seekVLC(_ player: VLCMediaPlayer, to target: Double) {
        let mapped: Double
        if let period = repeatPeriod[ObjectIdentifier(player)] {
            mapped = min(target, max(0, period - 0.001))
            continuousReport = nil
            continuousSeek = (mapped, CACurrentMediaTime() + 1)
        } else { mapped = max(0, target - origin(of: player)) }
        if player === vlc {
            seekSince = CACurrentMediaTime()
            if needsFreshLoopInput { repeatClock.reset(seconds: continuousRepeat ? mapped : target, at: seekSince) }
        }
        player.time = Self.vlcTime(mapped)
    }

    private func origin(of player: VLCMediaPlayer) -> Double { inputOrigins[ObjectIdentifier(player)] ?? 0 }

    private func mediaTime(_ raw: Double, player: VLCMediaPlayer) -> Double {
        guard raw.isFinite, raw >= 0 else { return raw }
        if let period = repeatPeriod[ObjectIdentifier(player)] { return raw.truncatingRemainder(dividingBy: period) }
        return raw + origin(of: player)
    }

    private func configureShortClock(_ player: VLCMediaPlayer) {
        // The interpolation timer's interval takes effect on play(), not on
        // assignment. The source watch defaults to 500ms, a quarter of a 2s clip.
        player.timeChangeUpdateInterval = 0.05
        if player.minimalTimePeriod != 100_000 { player.minimalTimePeriod = 100_000 }
    }

    nonisolated private static func buildRepeatMovie(_ source: OpenFile, asset: AVURLAsset?, length: Double, silent: Bool) async -> RepeatMovie? {
        guard !Task.isCancelled, let bytes = try? source.data(limit: RepeatMovie.byteLimit), !Task.isCancelled else { return nil }
        if let exact = try? RepeatMovie.build(bytes, expectedDuration: length) { return exact }
        if silent { return try? RepeatMovie.build(bytes, expectedDuration: length, omitAudio: true) }
        // Encoder priming/padding must not replay every 1–3 seconds. Decode just
        // this one short audio pass; VLC still decodes the original video and
        // plays both tracks from one continuous input, without a per-pass seek.
        guard let asset, let pcm = try? await ShortLoopAudio.read(asset: asset, length: length), !Task.isCancelled else { return nil }
        return try? RepeatMovie.build(bytes, expectedDuration: length, replacingAudio: pcm)
    }

    private func initialRepeatMovie(for asset: AVURLAsset) async -> RepeatMovie? {
        guard wantsPlay, !streamed, file.entry.kind == .video, loop?.complete != true, loopsItself(),
              (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true),
              ["mp4", "m4v", "mov"].contains((file.entry.name as NSString).pathExtension.lowercased()),
              file.entry.size <= Int64(RepeatMovie.byteLimit),
              let length = try? await asset.load(.duration).seconds, length.isFinite, length > 0, length <= 3,
              !Task.isCancelled, !stopped else { return nil }
        // Even an unsupported source benefits from the short clock configured
        // before its first play(), rather than after VLC snapshots the interval.
        duration = length
        let source = file, silent = muted
        // The pure builder is detached, but its work must not survive a
        // cancelled opening or a vault lock.
        let build = Task.detached(priority: .userInitiated) { await Self.buildRepeatMovie(source, asset: asset, length: length, silent: silent) }
        let movie = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
        if movie == nil, !Task.isCancelled, !stopped, muted == silent {
            repeatBuildAttempted = true; repeatBuildMuted = silent
        }
        guard let movie, !stopped, !Task.isCancelled, loopsItself(), loop?.complete != true,
              !movie.omitsAudio || muted, (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true) else { return nil }
        return movie
    }

    private func prepareRepeatMovie() {
        guard !repeatBuildAttempted, isShortVideoRepeat, !streamed, playing, !scrubbing,
              vlcSpare != nil || Self.spares < 4,
              (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true),
              ["mp4", "m4v", "mov"].contains((file.entry.name as NSString).pathExtension.lowercased()) else { return }
        repeatBuildAttempted = true; repeatBuildMuted = muted
        let source = file, sourceAsset = asset, length = duration, generation = repeatGeneration, silent = muted
        repeatBuild = Task.detached(priority: .userInitiated) { [weak self] in
            let movie = await Self.buildRepeatMovie(source, asset: sourceAsset, length: length, silent: silent)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.stopped, self.repeatGeneration == generation else { return }
                self.repeatBuild = nil
                guard self.isShortVideoRepeat,
                      (UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true) else { return }
                guard let movie, !movie.omitsAudio || self.muted else {
                    // A mute toggle can race the detached preparation. Do not latch
                    // "already tried" for a different audio configuration.
                    if self.muted != silent { self.repeatBuildAttempted = false; self.syncLoop() }
                    return
                }
                self.repeatMovie = movie
                // Do not interrupt the visible pass; prepare this source for
                // its next boundary. A single-player fallback remains available.
                if self.vlcSpare != nil { self.dropSpare(restoreSafetyLoop: false) }
                self.spareFailures = 0
                if self.playing, !self.scrubbing, self.seamlessAllowed, !self.continuousRepeat { self.openSpare(at: 0) }
            }
        }
    }

    private func syncVLCLoop(_ vlc: VLCMediaPlayer, wanted: LoopRange?, cue: Double?) {
        let seamless = UserDefaults.standard.object(forKey: Self.seamlessVLCKey) as? Bool ?? true
        let eligible = wanted?.full == true && duration <= 3 && file.entry.kind == .video && seamless &&
            (repeatMovie?.omitsAudio != true || muted)
        if !eligible {
            if continuousRepeat {
                // The virtual source contains additional passes. On disabling
                // repeat or selecting A-B, return to the original file once.
                let originalDuration = repeatMovie?.sourceDuration ?? duration
                restoreSeconds = min(originalDuration, timelinePosition())
                let choices = (audio: audioChoice, subtitle: subtitleChoice)
                teardownVLC()
                duration = originalDuration
                vlcChoicesToRestore = choices
                // VLC can treat :start-time as a new time origin and report
                // only the remaining length. Restore with an absolute seek
                // on the original input instead.
                startVLC(absoluteRestore: true)
                return
            }
            if repeatBuildAttempted || repeatMovie != nil {
                clearRepeatMovie()
                if let spare = vlcSpare, repeatPeriod[ObjectIdentifier(spare)] != nil { dropSpare() }
            }
        }
        let changed = wanted != loopApplied
        if changed { cancelTurn() }
        loopApplied = wanted
        if continuousRepeat { return }
        if needsFreshLoopInput {
            if changed || repeatClock.seconds == nil { repeatClock.reset(seconds: min(duration, seconds), at: CACurrentMediaTime()) }
            if changed { configureShortClock(vlc) }
        } else if changed {
            vlc.timeChangeUpdateInterval = 0.25
            if vlc.minimalTimePeriod != 500_000 { vlc.minimalTimePeriod = 500_000 }
        }
        if eligible {
            if muted != repeatBuildMuted, repeatMovie == nil, repeatBuild == nil { repeatBuildAttempted = false }
            prepareRepeatMovie()
        }
        if let wanted, !wanted.full, needsFreshLoopInput, let spare = vlcSpare,
           abs(origin(of: spare) - wanted.start) > 0.001 {
            // A may have been marked before B, while the final length and
            // preparation strategy were still unknown.
            dropSpare(restoreSafetyLoop: false)
        }
        if let cue, seamlessAllowed, !isShortVideoRepeat || repeatMovie != nil {
            // Seekability may briefly disappear while the front player seeks or
            // drains at EOF. It says nothing about the independent standby.
            if vlcSpare != nil { if spareCue != cue { cueSpare(at: cue) } }
            else if vlc.isSeekable, spareWanted(wanted) { cueSpare(at: cue) }
        } else if vlcSpare != nil { dropSpare() }
        syncOwnLoop(vlc)
        if let spare = vlcSpare { syncOwnLoop(spare) }
        guard changed else { return }
        // B set where playback already is (or past it): back to A now.
        if let wanted, !wanted.full, !scrubbing, seconds >= wanted.end - 0.02 { loopTurn(now: true) }
        else { scheduleTurn() }
    }

    /// VLC's own A–B loop on `player`, for the loop in place (a whole item: its start to its end).
    /// VLC takes the file's end through it as well, so a looping player never stops there (a stop
    /// drops its picture). Behind the waiting player, it is what turns when that one is not ready.
    private func syncOwnLoop(_ player: VLCMediaPlayer) {
        guard !stopped else { return }
        let id = ObjectIdentifier(player)
        // Installing an internal loop on each newly promoted decoder can
        // seek again and invalidate its first picture. Only single-player
        // playback uses that mechanism. A cold spare has a timed fallback.
        let managed = player === vlc && !scrubbing && heldAt == nil && vlcSpare == nil && repeatPeriod[id] == nil &&
            !usesSinglePlayerCut && (loopApplied?.start ?? 0) + 0.0005 >= origin(of: player)
        let applied = (managed ? loopApplied : nil).map { loop in
            // B is exclusive. Moving the safety cut past B while the spare is
            // ready lets the next scene leak through if the main queue is late.
            guard loop.full else { return loop }
            let end = loop.end - min(0.02, (loop.end - loop.start) * 0.05)
            return LoopRange(start: loop.start, end: end, full: true)
        }
        guard ownLoops[id] != applied else { return }
        if let applied {
            // VLC goes to A when it does not know where it is (paused after a seek, not yet
            // playing): a player in front that is not running stays where the picture and the
            // clock are. A running one knows its place. Refused until the media is open: tried
            // again at the next report.
            let at = player === vlc && positionTrusted && !player.isPlaying ? seconds : nil
            let origin = self.origin(of: player)
            guard player.setABLoopFrom(Self.vlcTime(applied.start - origin), to: Self.vlcTime(applied.end - origin)) else { return }
            ownLoops[id] = applied
            if let at, at > applied.start + 0.02, at < applied.end - 0.02 { player.time = Self.vlcTime(at - origin) }
        } else {
            if player.resetABLoop() { ownLoops[id] = nil }
        }
    }

    /// A waiting player costs a second decoder: an A–B loop (or its A alone) gets one as soon as the
    /// file plays; a whole item that repeats only near its end, after a moment of playing — an item
    /// opened and closed again quickly never starts one.
    private func spareWanted(_ wanted: LoopRange?) -> Bool {
        guard !continuousRepeat, playing, !scrubbing, !suspended, let started = vlcStartedAt else { return false }
        // An unsupported short clip uses the single native VLC loop. Do
        // not repeatedly open/step a second decoder for every two seconds.
        if isShortVideoRepeat, repeatMovie == nil { return false }
        guard let wanted, wanted.full else { return true }
        // A short item starts its waiting player almost at once: its first turn comes soon.
        return duration - seconds < 10 * Double(max(1, effectiveRate)) &&
            (duration - seconds < 3 * Double(effectiveRate) || CACurrentMediaTime() - started > (duration < 12 ? 0.2 : 1))
    }

    /// The waiting player, paused at `start` with that picture shown. Opened once and reused: after
    /// each turn the player that reached the end waits at the start in its place.
    private func cueSpare(at start: Double) {
        if let spare = vlcSpare, origin(of: spare) > 0, abs(origin(of: spare) - start) > 0.001 {
            dropSpare(restoreSafetyLoop: false)
        }
        confirmedCue = nil; spareCue = start; spareReady = false; spareAttempts = 0
        guard let spare = vlcSpare else { openSpare(at: start); return }
        // Still opening: it settles once open.
        if spareOpened { settleSpare(spare) }
    }

    /// Open a second, silent player paused, then cue it in file coordinates.
    private func openSpare(at start: Double) {
        guard vlc != nil, !stopped, let slot = vlcSlots.firstIndex(where: { $0 == nil }) else { return }
        // A short A–B pass starts on its own first decoded picture. An
        // asynchronous seek immediately followed by a frame step can certify
        // the *requested* cursor while showing a buffered picture far beyond A.
        // Do neither on this fresh input. Its local zero maps back to A.
        let segmentStart = needsFreshLoopInput && loopApplied?.full == false && start > 0.001 ? start : nil
        let spare = makeVLCPlayer(start: segmentStart, paused: true, movie: isShortVideoRepeat && start == 0 ? repeatMovie : nil)
        if repeatPeriod[ObjectIdentifier(spare)] != nil { spare.timeChangeUpdateInterval = 0.05 }
        else if needsFreshLoopInput { configureShortClock(spare) }
        spare.audio?.isMuted = true
        vlcSlots[slot] = spare
        if let view = slotViews[slot]?.view { attach(view: view, slot: slot) }
        spareOpenedAtCue = start == 0 || segmentStart != nil
        confirmedCue = nil
        vlcSpare = spare; spareCue = start; spareOpened = false; spareSettling = false; spareReady = false; spareAttempts = 0
        Self.spares += 1
        applyVLCColors(spare)
        spare.play()
        watchSpare()
        if let vlc { syncOwnLoop(vlc) }
    }

    /// Puts the waiting player at the loop's start and shows that picture: a seek, then a frame
    /// step (a paused VLC picture does not redraw after a seek). It is ready once the step lands
    /// there — never while it still shows another place (such as the file's first picture).
    private func settleSpare(_ spare: VLCMediaPlayer) {
        guard let start = spareCue else { return }
        spareReady = false; spareSettling = true; spareAttempts += 1
        spare.audio?.isMuted = true
        spare.time = cueTime(start, for: spare)
        // Sound alone has no picture to draw: it is ready once the seek has landed.
        if file.entry.kind == .audio { confirmSpare(spare, start: start, last: false, after: 0.15) } else { spare.gotoNextFrame() }
        watchSpare()
    }

    private func cueTime(_ start: Double, for player: VLCMediaPlayer) -> VLCTime {
        let media = start > 0 && file.entry.kind == .video ? LoopTiming.videoCue(start: start, end: loopApplied?.end ?? duration, fps: frameRate) : start
        return Self.vlcTime(media - origin(of: player))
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
        if let spare = vlcSpare, repeatPeriod[ObjectIdentifier(spare)] != nil, !continuousRepeat {
            repeatMovie = nil
        } else { spareFailures += 1 }
        dropSpare()
        syncLoop()
    }

    private func dropSpare(restoreSafetyLoop: Bool = true) {
        spareWatch?.cancel(); spareWatch = nil
        disarmTurn(); prerollStart = nil; resumeMeasurement = nil
        spareCue = nil; confirmedCue = nil; spareReady = false; spareSettling = false; spareOpened = false; spareOpenedAtCue = false
        guard let spare = vlcSpare else { return }
        vlcSpare = nil; Self.spares = max(0, Self.spares - 1)
        release(spare)
        // Without a waiting player, VLC's own loop turns exactly at B again.
        if restoreSafetyLoop, let vlc { syncOwnLoop(vlc) }
    }

    private func spareState(_ spare: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .paused:
            spare.audio?.isMuted = true
            // A pause from before it was started ahead of its turn: nothing to do.
            guard !rolling else { break }
            syncOwnLoop(spare)
            if !spareOpened {
                spareOpened = true
                // An input opened at its cue already owns the first picture;
                // seeking and stepping would invalidate that prepared output.
                if let start = spareCue, spareOpenedAtCue {
                    spareSettling = true
                    confirmSpare(spare, start: start, last: false, after: 0)
                } else { settleSpare(spare) }
            }
            // The player that just handed over has paused: it waits at the start next.
            else if !spareReady && !spareSettling { settleSpare(spare) }
        case .playing:
            spare.audio?.isMuted = true
            // Started ahead of its turn: it runs on, hidden and silent, until it takes over.
            guard !rolling else { break }
            // Opened playing after all, or still running after its turn: it waits paused.
            spare.pause()
        case .stopped, .error:
            // Stopped after its turn, or failed: a fresh one opens; a player that never got ready
            // counts as a failure.
            let start = spareCue, failed = state == .error || !spareOpened
            if failed, repeatPeriod[ObjectIdentifier(spare)] != nil, !continuousRepeat {
                repeatMovie = nil
            } else if failed { spareFailures += 1 }
            dropSpare()
            if let start, seamlessAllowed, !continuousRepeat { openSpare(at: start) } else { syncLoop() }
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
        let at = spare.time.value.flatMap { $0.doubleValue >= 0 ? mediaTime($0.doubleValue / 1000, player: spare) : nil }
        // Only a newly opened, unseeked input paused at its physical start
        // may qualify without a clock sample. Require a real video output.
        let fresh = spareOpenedAtCue && spareAttempts == 0
        let firstPicture = fresh && at == nil && spare.state == .paused &&
            (file.entry.kind == .audio || (spare.hasVideoOut && spare.videoSize.width > 0))
        // A zero timestamp can precede the creation of the video output.
        // Do not expose an empty slot on a short whole-file repeat.
        let needsPicture = needsFreshLoopInput && file.entry.kind == .video
        let outputReady = !needsPicture || (spare.hasVideoOut && spare.videoSize.width > 0)
        if outputReady, (firstPicture || at.map { LoopTiming.cued(at: $0, start: start, end: loopApplied?.end ?? duration,
                                    fps: loopApplied?.full == true && !needsPicture ? 0 : frameRate) } == true) {
            // An unstepped first picture starts at the input origin; on
            // some decoders the paused cursor already points to its end.
            confirmedCue = fresh ? start : (at ?? start)
            spareSettling = false; spareReady = true; spareAttempts = 0
            spareWatch?.cancel(); spareWatch = nil
            spare.audio?.isMuted = true
            // Its tracks are known by now: the same subtitles and audio as the one in front.
            applyVLCChoices(spare)
            if let vlc { syncOwnLoop(vlc) }
            scheduleTurn()
        } else if fresh, needsFreshLoopInput {
            // The state callback may precede video output creation. Keep the
            // fresh decoder unseeked and let the existing watchdog bound this.
            confirmSpare(spare, start: start, last: true, after: 0.05)
        } else if last { retrySpare(spare) }
        else { confirmSpare(spare, start: start, last: true, after: 0.12) }
    }

    private func retrySpare(_ spare: VLCMediaPlayer) {
        spareSettling = false
        if spareAttempts < 4 { settleSpare(spare) } else { spareFailed() }
    }

    /// Resume the prepared short-loop input from its confirmed paused frame.
    /// Issuing a second seek after play() can briefly present the previous
    /// keyframe (outside A-B) before the asynchronous seek has landed.
    private func startSpare(_ spare: VLCMediaPlayer, at start: Double) {
        if spare.rate != effectiveRate { spare.rate = effectiveRate }
        spare.play()
        if start > 0 && file.entry.kind == .video && !needsFreshLoopInput { spare.time = cueTime(start, for: spare) }
    }

    /// The loop's end: the waiting player plays on from the start in its own slot, and the one
    /// that reached the end pauses and waits at the start in its place.
    @discardableResult private func swapVLC() -> Bool {
        guard spareReady, let spare = vlcSpare, let old = vlc, let start = spareCue,
              let slot = vlcSlots.firstIndex(where: { $0 === spare }) else { return false }
        // Once playing, VLC's raw time can be a future decoder timestamp.
        // Bound progress from the last confirmed paused frame instead.
        if let loop = loopApplied, !loop.full {
            let elapsed = prerollStart.map { max(0, CACurrentMediaTime() - $0.at) } ?? 0
            let at = prerollStart?.seconds ?? confirmedCue
            guard start == loop.start, let at, LoopTiming.cued(at: at, start: loop.start, end: loop.end, fps: frameRate),
                  elapsed <= LoopTiming.preroll(length: loop.end - loop.start, rate: Double(effectiveRate), fps: frameRate,
                                                restart: resumeLatency) + 1 / (FrameMath.fps(frameRate) * Double(effectiveRate)) else {
                if rolling { cancelTurn() } else { cueSpare(at: loop.start) }
                syncOwnLoop(old)
                return false
            }
        }
        disarmTurn()
        let alreadyRunning = rolling
        let cueClock = (seconds: confirmedCue ?? start, at: prerollStart?.at ?? CACurrentMediaTime())
        resumeMeasurement = file.entry.kind == .video ? prerollStart?.at : nil
        prerollStart = nil
        old.audio?.isMuted = true
        spare.audio?.isMuted = muted
        if wantsPlay && !suspended && !alreadyRunning { startSpare(spare, at: start) }
        let oldState = old.state
        let replaceInput = origin(of: old) > 0
        if oldState == .playing { old.pause() }
        vlc = spare; vlcSpare = old; spareOpenedAtCue = false; confirmedCue = nil
        if let period = repeatPeriod[ObjectIdentifier(spare)], duration != period {
            duration = period
            loopApplied = LoopRange(start: 0, end: period, full: true)
        }
        frontSince = CACurrentMediaTime()
        if continuousRepeat { repeatClock.reset(seconds: start, at: frontSince) }
        else { repeatClock.reset(seconds: cueClock.seconds, at: max(cueClock.at, frontSince - 0.2)) }
        setFront(slot)
        updateSeekability(spare)
        spareReady = false; spareSettling = false; spareAttempts = 0; spareOpened = true
        observedEnd = false; heldAt = nil; buffering = false
        frameBusy = false; frameToken &+= 1
        setWaiting(false)
        clock.seconds = start; clockHold = nil; updateSubtitle()
        lastReport = (start, CACurrentMediaTime())
        continuousReport = continuousRepeat ? lastReport : nil
        MediaSession.shared.timeChanged(self)
        syncOwnLoop(spare)
        // Already paused (no state change follows): it settles now. Stopped: a fresh one takes its place.
        if loopApplied?.full == true, duration > 20 * Double(max(1, effectiveRate)) { dropSpare() }
        // A resumed file may have been opened with a nonzero :start-time.
        // Replace that input once before using its slot for absolute seeks.
        else if continuousRepeat { dropSpare() }
        // Frame stepping a recently drained decoder can leave its input clock
        // moving over a stale picture. Never recycle that stepped input for a
        // short full-file repeat; prepare an unseeked start in its place.
        else if replaceInput || needsFreshLoopInput { dropSpare(restoreSafetyLoop: false); openSpare(at: start) }
        else if oldState == .paused { settleSpare(old) }
        else if oldState != .playing { dropSpare(); openSpare(at: start) }
        else { watchSpare() }
        return true
    }

    private var isShortVideoRepeat: Bool {
        loopApplied?.full == true && duration <= 3 && file.entry.kind == .video
    }

    /// Keep a non-concatenable short clip on one decoder. Drive its seek
    /// from the last picture's display time; libVLC's A–B and EOF handlers
    /// can otherwise both fire, tear down the output and reopen the input.
    private var usesSinglePlayerCut: Bool {
        guard isShortVideoRepeat, !continuousRepeat, vlcSpare == nil, repeatMovie == nil, let vlc else { return false }
        return (confirmedLocalIndex || vlc.isSeekable) && origin(of: vlc) == 0
    }

    private var needsFreshLoopInput: Bool {
        guard let loop = loopApplied, file.entry.kind == .video else { return false }
        return loop.end - loop.start <= 3
    }

    /// One timer per phase. Keep its deadline across ordinary clock reports.
    /// A discontinuity (seek, automatic wrap, stall, rate change) invalidates
    /// both the deadline and any silent playback started on its behalf.
    private var vlcTurnRange: LoopRange? {
        if continuousRepeat, let movie = repeatMovie {
            // The virtual source itself supplies all ordinary repeats. Only
            // its far-off EOF needs the regular prepared handoff.
            return LoopRange(start: 0, end: movie.duration * Double(movie.repeats), full: true)
        }
        return loopApplied
    }

    private func scheduleTurn() {
        let now = CACurrentMediaTime()
        guard let loop = vlcTurnRange, usesSinglePlayerCut || spareReady || (!loop.full && vlcSpare != nil),
              playing, wantsPlay, !scrubbing, !suspended,
              !buffering, let sample = continuousRepeat ? continuousReport : lastReport,
              let delay = LoopTiming.turnDelay(end: loop.end, reported: sample.seconds,
                                               age: now - sample.at, rate: Double(effectiveRate), length: loop.end - loop.start,
                                               fps: loop.full && duration > 3 ? 0 : frameRate) else {
            if turnDeadline != nil || rolling { cancelTurn() }
            return
        }
        let rate = Double(effectiveRate)
        let window = isShortVideoRepeat ? LoopTiming.lastPictureWindow(duration: duration, fps: frameRate, rate: rate) : 0
        let end = sample.at + (loop.end - sample.seconds) / rate
        // With audible sound, keep playing through the last picture. Leave
        // enough time for the compositor to swap before VLC destroys the view.
        let due = window > 0 ? min(now + delay, end - min(0.025, window * 0.5)) : now + delay
        if let old = turnDeadline, abs(old - due) < 0.008 { return }
        if rolling, let old = turnDeadline, due > old + 0.04 { cancelTurn(); return }
        disarmTurn()
        turnDeadline = due
        let stepped = (loop.start > 0 || isShortVideoRepeat) && file.entry.kind == .video
        let lead = LoopTiming.preroll(length: loop.end - loop.start, rate: Double(effectiveRate),
                                      fps: loop.full && duration > 3 ? 0 : frameRate,
                                      restart: stepped ? resumeLatency : nil)
        armTurn(at: rolling || usesSinglePlayerCut ? due : due - lead)
    }

    private func armTurn(at deadline: CFTimeInterval) {
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.turnDue() } }
        turnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - CACurrentMediaTime()), execute: work)
    }

    private func turnDue() {
        turnWork = nil
        guard let due = turnDeadline, !stopped, playing, wantsPlay, !scrubbing, !suspended,
              !buffering, let loop = vlcTurnRange,
              let sample = continuousRepeat ? continuousReport : lastReport else { cancelTurn(); return }
        let now = CACurrentMediaTime()
        guard now - sample.at < 0.7, now - due < min(0.15, (loop.end - loop.start) / Double(effectiveRate)) else {
            cancelTurn(); return
        }
        if usesSinglePlayerCut, let front = vlc {
            if now + 0.001 < due { armTurn(at: due); return }
            disarmTurn()
            // Do not publish a synthetic wrap. The first actual in-range
            // sample from this seek is what moves the slider back to zero.
            continuousReport = nil; lastReport = nil; clockHold = nil
            seekVLC(front, to: loop.start)
            return
        }
        guard let spare = vlcSpare else { cancelTurn(); return }
        if !spareReady {
            if due > now { armTurn(at: due) }
            else if !loop.full { loopTurn(now: true) }
            else { disarmTurn() }
            return
        }
        if due - now > 0.004 {
            if !rolling {
                let at = loop.full ? loop.start : confirmedCue
                guard let at, loop.full || LoopTiming.cued(at: at, start: loop.start, end: loop.end, fps: frameRate) else {
                    disarmTurn()
                    cueSpare(at: loop.start)
                    if let vlc { syncOwnLoop(vlc) }
                    return
                }
                prerollStart = (at, now)
                spare.audio?.isMuted = true
                startSpare(spare, at: loop.start)
            }
            armTurn(at: due)
            return
        }
        loopTurn(now: false)
    }

    private func disarmTurn() {
        turnWork?.cancel(); turnWork = nil; turnDeadline = nil
    }

    private func cancelTurn() {
        resumeMeasurement = nil
        disarmTurn()
        guard rolling else { return }
        prerollStart = nil
        if needsFreshLoopInput {
            dropSpare(restoreSafetyLoop: !continuousRepeat)
            return
        }
        if let spare = vlcSpare {
            spare.pause(); spare.audio?.isMuted = true
            spareReady = false; spareSettling = false; settleSpare(spare)
            if let vlc { syncOwnLoop(vlc) }
        }
    }

    /// The loop's turn: the waiting player takes over. Without one, VLC's own loop turns by itself;
    /// `now` (B set behind playback, or a late turn) goes back by a seek at once.
    private func loopTurn(now: Bool) {
        disarmTurn()
        guard !stopped, let vlc, let loop = loopApplied else { return }
        if loop.full { ResumeCenter.shared.finished(file.entry) }
        if swapVLC() || !now { return }
        observedEnd = false
        if !wantsPlay { seek(loop.start); return }
        heldAt = nil
        if loop.start + 0.0005 < origin(of: vlc) { seek(loop.start); return }
        seekVLC(vlc, to: loop.start)
        clock.seconds = loop.start; hold(loop.start); updateSubtitle(); lastReport = nil
        if wantsPlay, !suspended, !vlc.isPlaying { vlc.play() }
    }

    // MARK: Time

    /// Apple's decoder reports its copy's time four times a second (and after every jump).
    private func timeChanged(_ value: Double) {
        guard !stopped, positionTrusted, value.isFinite else { return }
        let media = timeline?.media(at: value) ?? value
        guard report(media) else { return }
        if let line = timeline {
            let pass = line.pass(at: value)
            if pass > lastPass {
                if loopApplied?.full == true { ResumeCenter.shared.finished(file.entry) }
                MediaSession.shared.timeChanged(self)
            }
            lastPass = pass
            // Queue a longer composition before this one's final pass ends.
            if pending == nil, buildTask == nil, playing, copyHolds, value >= line.total - max(6, buildCost * 2) * Double(effectiveRate) {
                rebuildEnd(line)
            }
        }
        // No timeline holding this loop (a saved stream, one that could not be built, one on its
        // way): back to A by a seek.
        if let loop = loopApplied, !loop.full, timeline == nil, pending == nil, buildTask == nil, playing, !scrubbing, !seeking, pendingSeek == nil, media >= loop.end {
            seekItem(to: loop.start, media: loop.start, resume: true)
        }
        if playing, positionTrusted { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration, periodic: true) }
    }

    /// The copy that goes on after a long loop's timeline: all passes, queued for its end.
    private func rebuildEnd(_ line: LoopTimeline) {
        guard let asset, let loop = loopApplied else { return }
        // Once the repeating body has no special lead-in, the exact same immutable
        // media can back each successor. Only AVPlayerItem carries decoder state.
        if line.lead == line.start, let playingAsset, let queue = player as? AVQueuePlayer,
           line.total >= 30 || line.repeats == LoopTimeline.maxRepeats {
            let next = AVPlayerItem(asset: playingAsset)
            configure(next)
            next.videoComposition = currentItem?.videoComposition
            switchIn((next, playingAsset, line), queue: queue, place: line.start, cut: line.total)
            return
        }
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

    fileprivate func vlcState(_ state: VLCMediaPlayerState, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped else { return }
        if let vlc, ObjectIdentifier(vlc) == id {
            guard measuredAt >= frontSince else { return }
            if state == .paused && vlc.isPlaying { return }
            if state == .stopped && vlc.state != .stopped { return }
            if state == .stopping && vlc.state != .stopping && vlc.state != .stopped { return }
            frontState(vlc, state)
        } else if let spare = vlcSpare, ObjectIdentifier(spare) == id {
            if state == .paused && spare.isPlaying { return }
            spareState(spare, state)
        }
    }

    fileprivate func vlcLength(_ milliseconds: Int64, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped, milliseconds > 0, let vlc, ObjectIdentifier(vlc) == id, measuredAt >= frontSince else { return }
        guard repeatPeriod[id] == nil else { loadVLCTracks(); return }
        let length = Double(milliseconds) / 1000 + origin(of: vlc)
        if length.isFinite, length > 0, length != duration { boundStoredLoop(to: length); duration = length; syncLoop() }
        restoreVLCIfReady()
        loadVLCTracks()
    }

    fileprivate func vlcFrame(_ result: VLCMediaPlayerFrameStepResult, from id: ObjectIdentifier) {
        guard !stopped else { return }
        if let spare = vlcSpare, ObjectIdentifier(spare) == id { spareFrame(spare, result: result) }
        else if let vlc, ObjectIdentifier(vlc) == id { frameShown(result) }
    }

    private func updateSeekability(_ player: VLCMediaPlayer) {
        guard player === vlc, !confirmedLocalIndex else { return }
        let available = player.isSeekable
        if available, streamURL == nil { confirmedLocalIndex = true }
        guard available != seekable else { return }
        // Opening, stopping and stopped are lifecycle events, not evidence
        // that a file has no index. Real seek commands still check VLC.
        guard available || (player.state == .playing && !buffering && !scrubbing) else { return }
        seekable = available
        MediaSession.shared.timeChanged(self)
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
            if first {
                loadVLCTracks()
                if let choices = vlcChoicesToRestore {
                    vlcChoicesToRestore = nil
                    audioChoice = choices.audio; subtitleChoice = choices.subtitle
                    applyVLCChoices(vlc)
                }
            }
            // A seek issued during play() can be superseded by the decoder's
            // asynchronous resume. Honor the newest request on the playing edge.
            if !first, wantsPlay, !scrubbing, vlc.isSeekable, let held = clockHold,
               held.until > CACurrentMediaTime(), !closeToFrame(vlc, held.seconds) {
                seekVLC(vlc, to: held.seconds)
            }
        case .opening: setWaiting(true)
        case .paused:
            setWaiting(false)
            if !vlc.isPlaying { cancelTurn(); lastReport = nil }
        case .stopping:
            // An EOF can arrive before the main queue delivers its deadline.
            // Switch before the outgoing vout is dismantled.
            if wantsPlay, !suspended, !scrubbing, loopApplied?.full == true, spareReady {
                loopTurn(now: false)
                return
            }
        case .stopped:
            setWaiting(false)
            guard vlcHasPlayed, !observedEnd else { break }
            // A loop's end that VLC's own loop did not take (it could not be set): the file opens again.
            if wantsPlay, let loop = loopApplied ?? wantedLoop() {
                if loop.full { ResumeCenter.shared.finished(file.entry) }
                if swapVLC() { return }
                cancelTurn()
                reopenVLC(vlc, at: loop.start)
                break
            }
            cancelTurn()
            guard wantsPlay, !scrubbing else { break }
            observedEnd = true; playing = false; wantsPlay = false
            ResumeCenter.shared.finished(file.entry); ended?()
        case .error:
            setWaiting(false)
            if recoverVLC() { return }
            cancelTurn(); dropSpare()
            error = "VLC could not decode this file."; playing = false; wantsPlay = false
        default: break
        }
        if state == .playing { updateSeekability(vlc) }
        // Without an index VLC cannot go to a remembered place: its own clock is the truth.
        if state == .playing, restoreSeconds == 0 || !vlc.isSeekable { positionTrusted = true }
        if state == .playing { syncLoop() }
        MediaSession.shared.changed(self)
    }

    fileprivate func vlcBuffering(_ active: Bool, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id, measuredAt >= max(frontSince, seekSince), buffering != active else { return }
        buffering = active
        if needsFreshLoopInput { repeatClock.reset(seconds: repeatClock.seconds, at: measuredAt) }
        if active { cancelTurn(); lastReport = nil; continuousReport = nil }
        setWaiting(active && playing)
    }

    fileprivate func vlcTimeReport(from id: ObjectIdentifier, milliseconds: Double?, at measuredAt: CFTimeInterval) {
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id,
              measuredAt >= max(frontSince, max(seekSince, lastReport?.at ?? 0)) else { return }
        if duration <= 0, repeatPeriod[id] == nil, let length = vlc.media?.length.value?.doubleValue, length > 0 {
            boundStoredLoop(to: length / 1000); duration = length / 1000; syncLoop()
        }
        restoreVLCIfReady()
        let size = vlc.videoSize
        if size.width > 0, size.height > 0, size != videoSize { videoSize = size }
        let canSeek = vlc.isSeekable
        if !confirmedLocalIndex {
            let previous = seekable
            updateSeekability(vlc)
            if seekable != previous { syncLoop() }
        }
        if (suspended || !wantsPlay) && !frameBusy && vlc.isPlaying { vlc.pause() }
        guard positionTrusted || restoreSeconds == 0, !scrubbing, heldAt == nil,
              !buffering || !playing, let value = milliseconds, value.isFinite, value >= 0 else { return }
        var raw = value / 1000
        if continuousRepeat, let seek = continuousSeek {
            if abs(raw - seek.seconds) > max(0.1, Double(effectiveRate) * 0.32), measuredAt < seek.until { return }
            continuousSeek = nil; continuousReport = nil
        }
        var reported = mediaTime(raw, player: vlc)
        if needsFreshLoopInput, playing, !buffering, let range = vlcTurnRange {
            // A prepared input's raw clock is relative to A. Filter in media
            // coordinates, except for the continuous movie's monotonic clock.
            // At an exclusive B, a sample from the frame after B can request
            // a turn only once wall time also permits reaching the boundary.
            if !continuousRepeat, reported > duration + 0.001 { return }
            let sample = continuousRepeat ? raw : min(range.end, reported)
            guard let accepted = repeatClock.accept(sample, at: measuredAt, rate: Double(effectiveRate), end: range.end,
                                                   start: range.start, mayWrap: ownLoops[id] != nil,
                                                   frameTolerance: !range.full && origin(of: vlc) > 0 ? 0.5 / FrameMath.fps(frameRate) : nil) else { return }
            if continuousRepeat { raw = accepted; reported = mediaTime(raw, player: vlc) } else { reported = accepted }
        }
        if continuousRepeat, !playing, let accepted = repeatClock.seconds, continuousSeek == nil,
           abs(raw - accepted) > 0.3 { return }
        guard report(reported), playing, !buffering else { return }
        if continuousRepeat {
            // The clock stays in original-file coordinates even though VLC
            // reads monotonically through the expanded source.
            if continuousReport?.seconds != raw {
                lastReport = (reported, measuredAt)
                continuousReport = (raw, measuredAt)
            }
            if let movie = repeatMovie, movie.duration * Double(movie.repeats) - raw < 10 * Double(max(1, effectiveRate)),
               vlcSpare == nil, seamlessAllowed { openSpare(at: 0) }
            if vlcSpare != nil { scheduleTurn() }
            return
        }
        if let began = resumeMeasurement, let loop = loopApplied, reported > loop.start {
            resumeMeasurement = nil
            // Subtract the time actually played from the wall time since play().
            // A stall, user action or a stale sample must not train the next turn.
            let delay = measuredAt - began - (reported - loop.start) / Double(effectiveRate)
            if (-0.2...0.2).contains(delay) {
                resumeLatency += (max(0, delay) - resumeLatency) * 0.25
            }
        }
        if let previous = lastReport, reported < previous.seconds - 0.01 {
            // The demuxer may already have buffered the old safety turn before
            // resetABLoop. Hand off on that edge instead of waiting another pass.
            if let loop = loopApplied, loop.full, spareReady, previous.seconds > loop.end - Double(effectiveRate),
               reported < min(loop.end * 0.5, Double(effectiveRate)) {
                loopTurn(now: false)
                return
            }
            cancelTurn()
            if loopApplied?.full == true { ResumeCenter.shared.finished(file.entry) }
            MediaSession.shared.timeChanged(self)
        }
        if lastReport?.seconds != reported { lastReport = (reported, measuredAt) }
        if let loop = loopApplied {
            if isShortVideoRepeat { prepareRepeatMovie() }
            if ownLoops[id] == nil, vlcSpare == nil { syncOwnLoop(vlc) }
            if !loop.full, reported >= loop.end { loopTurn(now: true); return }
            if vlcSpare == nil, canSeek, spareWanted(loop), seamlessAllowed { cueSpare(at: loop.start) }
            scheduleTurn()
        } else if let loop, loop.end == nil, vlcSpare == nil, canSeek, spareWanted(nil), seamlessAllowed {
            cueSpare(at: min(duration, max(0, loop.start)))
        }
        if positionTrusted { ResumeCenter.shared.note(file.entry, position: clock.seconds, duration: duration, periodic: true) }
    }

    private func restoreVLCIfReady() {
        guard !vlcRestored, let vlc, vlc.isSeekable, duration > 0 else { return }
        vlcRestored = true
        if restoreSeconds > 0 || origin(of: vlc) > 0 {
            // Opened there already (its start time): no second seek, unless
            // a shortened file invalidated the saved start.
            let at = vlc.time.value.map { mediaTime($0.doubleValue / 1000, player: vlc) }
            let startedThere = origin(of: vlc) > 0 && abs(origin(of: vlc) - restoreSeconds) <= 0.001
            if !startedThere, at.map({ abs($0 - restoreSeconds) > max(0.08, 2 / fps) }) ?? true {
                let target = min(restoreSeconds, duration)
                seekVLC(vlc, to: target); clockHold = (target, CACurrentMediaTime() + 2.5)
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
        // A queued composition owns the filters it was built with.
        if pending != nil || buildTask != nil { rebuildNative(at: replacingForSeek ? seconds : nil) }
        if target !== asset { composition = nil }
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
                if !playing, !scrubbing, !seeking, !replacingForSeek, let item = currentItem, item.asset === target {
                    await item.seek(to: item.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
                }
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
        if timeline != nil || pending != nil || buildTask != nil { rebuildNative(at: seconds) }
    }

    private var globallyMuted = MediaSession.shared.globalMute
    /// Mute All Media changed in Settings.
    func setGlobalMute(_ value: Bool) {
        globallyMuted = value
        updateSound()
    }

    private func updateSound() {
        player?.isMuted = muted; vlc?.audio?.isMuted = scrubbing || muted
        if isShortVideoRepeat { syncLoop() }
        MediaSession.shared.changed(self)
    }

    /// Sound turned on for this item while Mute All Media is on: an exception for this item only.
    /// The next media to play starts muted again.
    @Published private(set) var soundOverride = false
    /// Silent: muted by hand, or by Mute All Media unless this item overrides it.
    var muted: Bool { edits.muted || (globallyMuted && !soundOverride) }
    var audible: Bool { !muted }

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

    private func applyVLCColors() {
        guard let vlc else { return }
        for player in vlcPlayers { applyVLCColors(player) }
        vlc.audio?.isMuted = scrubbing || muted
        if isShortVideoRepeat { syncLoop() }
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
        if covered {
            if suspension.cover(wantsPlay: wantsPlay || resumeAfterSeek) {
                pause(user: false, preservingSuspension: true); dropSpare()
            }
        } else if suspension.uncover() { play(user: false) }
    }

    func interruptionBegan() {
        guard !stopped else { return }
        // AVPlayer can send its system-pause KVO just before the audio session
        // posts the interruption. An intervening explicit pause clears this.
        let wasSystemPaused = systemPauseAt.map { CACurrentMediaTime() - $0 < 1 } ?? false
        if suspension.beginInterruption(wantsPlay: wantsPlay || resumeAfterSeek || wasSystemPaused) {
            pause(user: false, preservingSuspension: true); dropSpare()
        }
    }
    func interruptionEnded(shouldResume: Bool) {
        guard !stopped else { return }
        if suspension.endInterruption(shouldResume: shouldResume) { play(user: false) }
    }

    /// The app went to the background: public audio keeps playing (and video in Picture in
    /// Picture); VLC video cannot render off screen and pauses.
    func enteredBackground() {
        guard !pictureInPictureActive else { return }
        if usingVLC && file.entry.kind == .video {
            if playing || resumeAfterSeek { pause(user: false) }
            dropSpare()
        }
    }

    func stateSnapshot() -> PreviewWorkspace {
        var state = PreviewWorkspace(); state.seconds = seconds; state.rate = rate; state.edits = edits
        state.repeatMode = repeatMode; state.shuffle = shuffle; state.playNext = playNext; state.usingVLC = usingVLC; state.loop = loop
        state.wasPlaying = suspended ? suspension.resumeWanted : (scrubbing ? resumeAfterSeek : wantsPlay)
        return state
    }
}

/// Apple's decoder's loop: one composition of the file up to the loop's end, then the loop again
/// and again. Video, the audio chosen and the subtitles chosen go in with the same ranges, so no
/// track ends before another at a turn (a track that is shorter leaves a gap, never a wait).
enum LoopComposer {
    /// A recording edited after it was made: it loops by a seek.
    struct Edited: Error {}

    /// Snapshot the choice before leaving the main actor. Several tracks can
    /// share a language, and some files have no language tags at all.
    struct Selection: Sendable {
        let language: String?
        let index: Int?
    }

    /// `edited`: edited recordings are built too (Settings → Media).
    static func make(asset: AVURLAsset, timeline: LoopTimeline, audio: Selection?, legible: Selection?, edited: Bool = false) async throws -> AVComposition {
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
        let start = CMTime(seconds: timeline.start, preferredTimescale: LoopTimeline.timescale)
        let end = CMTime(seconds: timeline.end, preferredTimescale: LoopTimeline.timescale)
        // Where this copy begins in the media: its time 0 is the media at `lead` (the timeline's
        // own mapping, so the picture and the clock always agree).
        let lead = CMTime(seconds: timeline.lead, preferredTimescale: LoopTimeline.timescale)
        let length = end - start
        for source in sources {
            guard let track = composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            track.naturalTimeScale = LoopTimeline.timescale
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
                try Task.checkCancellation()
                try place(start, end, at: at)
                at = at + length
            }
            if filled < at { track.insertEmptyTimeRange(CMTimeRange(start: filled, end: at)) }
            if source.mediaType == .video { track.preferredTransform = try await source.load(.preferredTransform) }
            try Task.checkCancellation()
        }
        guard let frozen = composition.copy() as? AVComposition else { throw FMError.invalidData }
        return frozen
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
    private static func pick(_ tracks: [AVAssetTrack], matching option: Selection?, fallback: Bool = true) async throws -> AVAssetTrack? {
        if let option, let wanted = option.language {
            var match: AVAssetTrack?
            for (index, track) in tracks.enumerated() {
                let tag = try await track.load(.extendedLanguageTag), code = try await track.load(.languageCode)
                if wanted == tag || (code.map { wanted.hasPrefix($0) } ?? false) {
                    if index == option.index { return track }
                    if match == nil { match = track }
                }
            }
            if let match { return match }
        }
        if let index = option?.index, tracks.indices.contains(index) { return tracks[index] }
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
    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        let at = CACurrentMediaTime()
        later { $0.vlcState(newState, from: $1, at: at) }
    }
    func mediaPlayerLengthChanged(_ length: Int64) {
        let at = CACurrentMediaTime()
        later { $0.vlcLength(length, from: $1, at: at) }
    }
    func mediaPlayerBufferingChanged(_ progress: Float) {
        let at = CACurrentMediaTime()
        later { $0.vlcBuffering(progress < 1, from: $1, at: at) }
    }
    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        // VLCKit interpolates its clock immediately before this callback. A new
        // decoder time point can overwrite it before the main queue runs.
        let measuredAt = CACurrentMediaTime()
        let milliseconds = (aNotification.object as? VLCMediaPlayer)?.time.value?.doubleValue
        later { $0.vlcTimeReport(from: $1, milliseconds: milliseconds, at: measuredAt) }
    }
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
        // play() queues work on VLCKit's background queue, but stop()
        // is submitted immediately. A cached idle state is not a fence.
        // Queue pause behind any submitted play as well as stopping now.
        player.audio?.isMuted = true
        player.pause()
        player.stop()
        retirement.finish(after: 8, deadline: true)
    }

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        // Never call back into libVLC from its state callback/lock.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, Self.retiring[ObjectIdentifier(self.player)] === self else { return }
                switch newState {
                case .opening, .playing, .paused:
                    self.player.audio?.isMuted = true; self.player.stop()
                case .stopped, .error: self.finish(after: 0.5, deadline: false)
                default: break
                }
            }
        }
    }

    @MainActor private func finish(after delay: Double, deadline: Bool) {
        let id = ObjectIdentifier(player)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, VLCRetirement.retiring[id] === self else { return }
                let state = self.player.state
                if state != .stopped && state != .error && state != .nothingSpecial {
                    self.player.audio?.isMuted = true; self.player.stop()
                    guard deadline else { return }
                }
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
    func cancel() { finish(nil) }
    func mediaThumbnailerDidTimeOut(_ mediaThumbnailer: VLCMediaThumbnailer) {
        finish(nil)
    }
    func mediaThumbnailer(_ mediaThumbnailer: VLCMediaThumbnailer, didFinishThumbnail thumbnail: CGImage) {
        finish(thumbnail)
    }
    private func finish(_ image: CGImage?) {
        guard once.claim() else { return }; let done = self.done; DispatchQueue.main.async { MainActor.assumeIsolated { done(image) } }
    }
}
