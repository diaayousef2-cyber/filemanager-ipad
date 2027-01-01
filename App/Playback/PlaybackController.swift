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
    /// How often the loop has started over since it was set.
    @Published var turns = 0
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
/// `transport` is the one state machine behind play, pause, scrubbing, covers and the end; the
/// decoders follow it. The rest of the class is in one file per topic:
///
/// - `+Lifecycle`: opening, switching decoders, recovering, covers and the background, closing
/// - `+Transport`: play, pause, edits; `+Speed`; `+Seeking`: seeks, scrubbing, frames, the clock
/// - `+Apple`, `+AppleLoops`, `+AppleStandby`: Apple's decoder
/// - `+VLC`, `+VLCEvents`, `+VLCLoops`, `+VLCReplace`, `+VLCRepeat`: VLC
/// - `+Loops`: A–B and repeat; `+BackAndForth`: the way back; `+Tracks`: subtitles, audio tracks, chapters; `+Choices`: what is
///   remembered for a file; `+Sound`: profiles, volume boost
///
/// Loops (A–B, and an item that repeats itself) never pause at the loop point:
///
/// - Apple's decoder plays a loop as one long timeline (the media up to the loop's end, then the
///   loop again and again), so a turn is neither a seek nor a switch.
/// - VLC plays a short clip the same way, from a repeated file in memory (`RepeatMovie`).
/// - Everything else (longer files and A–B on VLC, edited recordings and saved streams on Apple's
///   decoder) has a second player waiting at the loop's start with that picture ready. It starts at
///   the turn, and the one that reached the end stays in sight until then.
///
/// The clock follows the player at all times: a seek or a scrub shows the place asked for until
/// the player is there, for a second at most, so no state can leave the timeline behind.
///
/// Members without `private` are shared by these files. Views only read them, except where the
/// comment says otherwise.
@MainActor final class PlaybackController: ObservableObject {
    /// Speeds for menus and the Lock Screen (`PlaybackSpeed.presets`).
    static let rates: [Float] = PlaybackSpeed.presets.map(Float.init)
    /// Its place follows when the file is renamed or moved (`MediaStage.follow`).
    var file: OpenFile
    let vault: VaultStore
    /// A picture to choose from (`LiveVideo`), not something being watched: silent, unknown to the Lock
    /// Screen, and nothing about it is remembered.
    let preview: Bool
    let clock = PlaybackClock()
    var seconds: Double { clock.seconds }

    // MARK: What the interface shows

    /// Play, pause, scrubbing, covers and the end, changed only by its own events.
    var transport: PlaybackTransport { didSet { if transport != oldValue { transportChanged() } } }
    /// All of it as one value, for animations: opening, playing, buffering, seeking, ended…
    @Published private(set) var activity = PlaybackActivity.opening
    /// The person's intent: the play/pause button and the lock-screen state follow it.
    @Published private(set) var playing = false
    @Published private(set) var scrubbing = false
    /// Playback has waited a moment for data or a seek (shorter waits are not shown).
    @Published var waiting = false { didSet { if waiting != oldValue { refreshActivity() } } }
    @Published var player: AVPlayer?
    /// The VLC player shown and heard.
    @Published var vlc: VLCMediaPlayer?
    @Published var usingVLC = false
    /// What an MPEG recording does not say itself: its length, its shape, where its clock jumps (`MPEGProbe`).
    var mpeg: MPEGInfo?
    /// The shape VLC shows its picture in, looked up again while its tracks may still be changing.
    var vlcShape: (stored: CGSize, shown: CGSize, reads: Int)?
    @Published var duration = 0.0 { didSet { if (duration > 0) != (oldValue > 0) { refreshActivity() } } }
    @Published var scrubRate = 1.0
    /// Where the current scrub started, for the "+0:30" under the time bubble.
    var scrubOrigin = 0.0
    /// The speed chosen (`setSpeed`), and what this item can play at.
    @Published var rate: Float = 1
    @Published var speedRange = PlaybackSpeed.range
    /// Temporary 2× while a finger holds the video.
    @Published var boosted = false
    @Published var edits = VideoEdits()
    /// Repeat and Play Next decide whether the item loops itself: the loop follows at once.
    @Published var repeatMode = PlaybackRepeat.off { didSet { if repeatMode != oldValue { backward.pressureLimited = false; syncLoop() } } }
    @Published var shuffle = false
    /// Views clear it once it was read.
    @Published var error: String? { didSet { if (error == nil) != (oldValue == nil) { refreshActivity() } } }
    /// False for VLC media without an index: seeking may not move.
    @Published var seekable = true
    /// The A–B loop on the timeline; `end` is nil while only A is set.
    @Published var loop: ABLoop?
    @Published var persistentLoop: ABLoop?
    var persistLoop: ((ABLoop?) -> Void)?
    var canPersistLoop = true
    /// Set when playback continued from a remembered position (the banner offers Start Over).
    @Published var resumedFrom: Double?
    /// A saved adaptive stream served over loopback.
    @Published var streamed = false
    @Published var videoSize = CGSize.zero
    /// Its first picture is on screen. Until then the window shows the file's thumbnail.
    @Published private(set) var pictured = false
    func firstPicture() { if !pictured { pictured = true } }
    static let preferVLCKey = "preferVLC"
    /// Apple's decoder can play this file (so a VLC player may switch back).
    @Published var applePlayable = false
    /// A recording edited after it was made (trimmed in Photos, slow motion): its file holds more
    /// than it shows. Apple's decoder plays only the edit (VLC would play the whole file), and the
    /// player offers to write the edit out as a video of its own.
    @Published var editedRecording = false
    /// Frames per second of the video track, once known (0 until then).
    @Published var frameRate = 0.0
    /// Frame-by-frame mode: every seek lands exactly, also while dragging.
    var exactSeeking = false
    /// While a finger drags: the picture is more than a moment behind it.
    @Published var pictureBehind = false
    /// The item ends within a few seconds and will not start over: time to show what comes next.
    @Published var endsSoon = false
    // Tracks.
    @Published var subtitleText: String?
    @Published var subtitleChoices: [TrackChoice] = []
    @Published var subtitleChoice = "off"
    @Published var subtitleDelay = 0.0
    @Published var audioChoices: [TrackChoice] = []
    @Published var audioChoice = ""
    /// Build at most 200 evenly distributed markers once, not every clock tick. The complete
    /// chapter list remains available for navigation and subtitles.
    private(set) var chapterMarks: [Double] = []
    @Published var chapters: [MediaChapter] = [] {
        didSet {
            chapterRange = nil
            chapterMarks = Self.timelineMarks(chapters)
        }
    }

    static func timelineMarks(_ chapters: [MediaChapter]) -> [Double] {
        let count = chapters.count
        guard count > 200 else { return chapters.map(\.start) }
        let steps = 199, span = count - 1, whole = span / steps, extra = span % steps
        return (0...steps).map { i in chapters[i * whole + i * extra / steps].start }
    }
    /// The chapter playing now, once there are any.
    @Published var chapter: Int?
    @Published var info: [MediaInfoRow] = []
    // Sound.
    /// Sound turned on for this item while Mute All Media is on: an exception for this item only.
    /// The next media to play starts muted again.
    @Published var soundOverride = false
    /// Profile and extra volume, for this file (`setSound`).
    @Published var sound = SoundSettings()
    // Picture in Picture (PlayerSurface).
    @Published var pictureInPicturePossible = false
    @Published var pictureInPictureActive = false

    // MARK: Wiring

    var ended: (() -> Void)?
    /// Asked near the end: whether the item plays again from its start (the stage decides).
    var loopsItself: () -> Bool = { false }
    /// Off, the item does not go on to the next one at its end.
    @Published var playNext = true { didSet { if playNext != oldValue { syncLoop() } } }
    /// Previous (-1) or next (1) item, for remote commands and keyboard shortcuts.
    var navigate: ((Int) -> Void)?
    /// Called for direct user actions so a linked workspace can mirror them.
    var intent: ((PlaybackIntent) -> Void)?
    /// Assigned only by the stage that owns this exact media item and realm.
    var restorePictureInterface: (() -> Bool)?

    // MARK: The file

    /// The file as Apple's decoder opens it.
    var asset: AVURLAsset?
    var privateMedia: Bool { file.entry.vaultID != nil }
    var loader: EncryptedAssetLoader?
    var server: LocalStreamServer?
    var streamURL: URL?
    /// VLC was chosen by the setting, not for this file: a short clip that repeats may still use
    /// whichever decoder loops it without a cut.
    var vlcBySetting = false
    /// What was chosen for this file earlier and still waits for its tracks.
    var remembered: MediaChoices?

    // MARK: Opening and position

    var restoreSeconds = 0.0
    var hasDeferredStageSeek = false
    /// False until a remembered position has been restored: earlier times must not overwrite it.
    var positionTrusted = false
    /// Preloaded next item: VLC must not start decoding (and make sound) before it is shown.
    var preparedOnly = false
    var systemPauseAt: CFTimeInterval?
    var globallyMuted = MediaSession.shared.globalMute

    // MARK: Seeking and the clock

    let seeks = SeekDriver()
    var previewFrame: Int?
    /// A place asked for (a seek, the end of a scrub), shown until the player reports being there.
    var clockHold: (seconds: Double, until: CFTimeInterval)?
    var speedWork: DispatchWorkItem?
    var behindWork: DispatchWorkItem?
    private var waitWork: DispatchWorkItem?
    private var slowSeekWork: DispatchWorkItem?
    private var slowSeek = false { didSet { if slowSeek != oldValue { refreshActivity() } } }

    // MARK: Apple's decoder

    var timeObserver: Any?
    var boundaryObserver: Any?
    var observations: [NSKeyValueObservation] = []
    /// The copy playing now and what watches it.
    var currentItem: AVPlayerItem?
    var itemObservations: [NSKeyValueObservation] = []
    var notificationTokens: [NSObjectProtocol] = []
    /// How the copy playing maps to the media: nil plays the file as it is; a loop plays its timeline.
    var timeline: LoopTimeline?
    /// What the copy playing was made from (the file, or a loop's timeline built from it).
    var playingAsset: AVAsset?
    var lastPass = 0
    /// Where the picture ends when that is a little before the sound does (0: with it).
    var pictureEnd = 0.0
    /// A copy queued to take over exactly where the one playing reaches its end (`cut`, set as that
    /// copy's end): the loop changed, or a long loop's timeline ends. It begins where the other one
    /// ends, so it plays from its own start: nothing is skipped, played twice or sought.
    struct Switch {
        let item: AVPlayerItem
        let asset: AVAsset
        let timeline: LoopTimeline?
    }
    var pending: Switch?
    var nativeGeneration = 0
    /// The copy playing (or one before it) could be decoded; failures since then, answered by
    /// opening the file again; and whether VLC was already tried in its place.
    var nativeReady = false
    var nativeRecoveries = 0
    var fellBack = false
    var replacingForSeek = false
    var buildTask: Task<Void, Never>?
    var buildToken = 0
    /// How long building a copy takes here (a switch is planned at least that far ahead).
    var buildCost = 0.3
    /// A loop whose timeline could not be built: it turns by a seek instead of being built again.
    var unbuildable: LoopRange?
    /// The file is played as it is, never as pieces of a timeline, and a second player takes a loop's
    /// turns: a recording edited after it was made (in pieces its picture stalls at every cut), and a
    /// preview, whose picture can then be moved anywhere, outside its loop too.
    var playsWhole = false
    /// The second player of a loop no timeline can hold (`+AppleStandby`).
    var nativeStandby: NativeStandby?
    var nativeStandbyFailures = 0
    var nativeTurn: DispatchWorkItem?
    /// How long before a turn that player is started, learnt from the last ones.
    var nativeLead = LoopTiming.lead
    /// Where Apple's players draw.
    weak var surface: PlayerLayerView?
    /// The edits' look for copies of the file itself (a loop's timeline gets its own).
    var composition: AVVideoComposition?
    var filterTask: Task<Void, Never>?
    /// Audio and subtitle tracks chosen by hand, chosen again on every copy of the file.
    var selections: [AVMediaCharacteristic: (group: AVMediaSelectionGroup, option: AVMediaSelectionOption?)] = [:]

    // MARK: Loops

    /// The loop in place now, compared with what is wanted.
    var loopApplied: LoopRange?
    /// The copy for the way back and how it is made (`+BackAndForth`).
    var backward = BackwardState()
    @Published var backwardCrowded = false

    // MARK: VLC

    var inputs: [ObjectIdentifier: VLCInput] = [:]
    /// Where VLC's players draw, each on its own canvas, and whether they fill it.
    weak var vlcHost: UIView?
    var vlcFill = false
    /// The seekability of a local file does not change when a VLC input drains.
    var confirmedLocalIndex = false
    /// When the player in front first played (a waiting player is opened only after a moment).
    var vlcStartedAt: CFTimeInterval?
    var vlcRestored = false
    var vlcHasPlayed = false { didSet { if vlcHasPlayed != oldValue { refreshActivity() } } }
    /// VLC failures after playing, recovered with a fresh player at the same place.
    var recoveries = 0
    var buffering = false
    /// VLC's last time report (it reports four times a second).
    var lastReport: (seconds: Double, at: CFTimeInterval)?
    var frontSince = 0.0
    var seekSince = 0.0
    /// The player in front has said where it is (before that, setting its own loop would move it).
    var frontReported = false
    var vlcChoicesToRestore: (audio: String, subtitle: String)?
    var retrack: Task<Void, Never>?
    /// A frame step is drawing the picture of a paused VLC seek (a paused seek alone does not
    /// reliably redraw).
    var frameBusy = false
    var frameToken = 0
    /// VLC while dragging: the newest place waiting for its turn, and where the last seek went
    /// (letting go on that picture needs no seek of its own).
    var scrubTarget: Double?
    var scrubLanded: Double?
    var scrubInFlight: Double?
    /// The place a paused VLC player was sought to and shows: playing starts from exactly there
    /// (after frame steps VLC itself would resume a little later).
    var heldAt: Double?

    // VLC's loops: the waiting players and the timed turn.
    /// The next one first. More than one only when a loop comes round faster than a player opens.
    var standbys: [VLCStandby] = []
    /// Waiting players that failed for this item since a turn worked: after two, VLC turns by itself.
    var standbyFailures = 0
    /// How long opening one takes with this file.
    var openCost = 0.35
    /// Waiting players alive in the whole app. Far more than a screen of looping panes needs.
    static let standbyLimit = 24
    static var standbyCount = 0
    /// The player that just handed over: its last picture stays behind the new one for a moment.
    var leaving: (player: VLCMediaPlayer, work: DispatchWorkItem)?
    /// The file opened again behind the picture shown, about to take its place.
    var successor: VLCSuccessor?
    var turnWork: DispatchWorkItem?
    var turnDeadline: CFTimeInterval?
    /// The end came before the next player was ready: the last picture is held until it is.
    var holdingTurn = false
    /// When the waiting player was started, silent and hidden, ahead of its turn.
    var prerolledAt: CFTimeInterval?
    var rolling: Bool { prerolledAt != nil }
    /// Time spent restarting a paused decoder before its media clock advances.
    var resumeMeasurement: CFTimeInterval?
    var resumeLatency = 0.045

    // VLC's short clips: one repeated file in memory.
    var repeated = RepeatSource()
    var continuousReport: (seconds: Double, at: CFTimeInterval)?
    var continuousSeek: (seconds: Double, until: CFTimeInterval)?
    var repeatClock = VLCRepeatClock()

    // MARK: Tracks, sound and Picture in Picture

    var legible: AVPlayerItemLegibleOutput?
    var legibleRelay: LegibleRelay?
    // The rendered caption stays valid until the next cue start/end. A rewind before the
    // sampled time naturally falls outside this range; replacing the track always resets it.
    @Published var externalSubtitles: SubtitleTrack? { didSet { externalSubtitleWindow = nil } }
    var externalSubtitleWindow: Range<Double>?
    var chapterRange: Range<Double>?
    var subtitleTask: Task<Void, Never>?
    var externalTask: Task<Void, Never>?
    var soundTask: Task<Void, Never>?
    var pictureInPicture: AVPictureInPictureController?
    var pictureInPictureRelay: PictureInPictureRelay?
    weak var pictureInPictureLayer: AVPlayerLayer?

    init(file: OpenFile, state: PreviewWorkspace, vault: VaultStore, preview: Bool = false) {
        self.file = file; self.vault = vault; self.preview = preview; playsWhole = preview
        transport = PlaybackTransport(playing: state.wasPlaying)
        rate = Float(PlaybackSpeed.bounded(Double(state.rate)))
        edits = state.edits; repeatMode = state.repeatMode; shuffle = state.shuffle; playNext = state.playNext; usingVLC = state.usingVLC
        loop = state.loop.flatMap { $0.start.isFinite && $0.start >= 0 && ($0.end.map { $0.isFinite && $0 > 0 } ?? true) ? $0 : nil }
        let start = state.seconds.isFinite ? max(0, state.seconds) : 0
        clock.seconds = start; restoreSeconds = start
        seeks.tolerance = { [weak self] in self?.previewTolerance(at: $0) ?? (0, 0) }
        seeks.settled = { [weak self] in self?.seekSettled(finished: $0) }
        seeks.arrived = { [weak self] in self?.setBehind(false); if self?.seeks.queue.pending != nil { self?.setBehind(true) } }
    }

    // MARK: Published state follows the machine

    var stopped: Bool { transport.closed }
    var suspended: Bool { transport.suspended }

    private func transportChanged() {
        if playing != transport.running { playing = transport.running }
        if scrubbing != transport.scrubbing { scrubbing = transport.scrubbing }
        seeks.dragging = transport.scrubbing
        refreshActivity()
    }
    func refreshActivity() {
        let next = transport.activity(failed: error != nil, ready: duration > 0 || vlcHasPlayed, waiting: waiting, seeking: slowSeek)
        if next != activity { activity = next }
    }

    /// Waits shorter than a third of a second (a quick seek, a switch) show no spinner.
    func setWaiting(_ value: Bool) {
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
    /// The same patience for a seek that has not landed (also while paused).
    func setSeeking(_ value: Bool) {
        guard value else { slowSeekWork?.cancel(); slowSeekWork = nil; slowSeek = false; return }
        guard !slowSeek, slowSeekWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if let self, !self.stopped { self.slowSeek = true } } }
        slowSeekWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// The Lock Screen, the remote controls and the audio session follow this player.
    func announce() { if !preview { MediaSession.shared.changed(self) } }
    /// Only the time jumped (a seek, a loop's turn).
    func announceTime() { if !preview { MediaSession.shared.timeChanged(self) } }

    /// Publishes only a real change: an equal value would still redraw every control.
    func assign<Value: Equatable>(_ path: ReferenceWritableKeyPath<PlaybackController, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
}
