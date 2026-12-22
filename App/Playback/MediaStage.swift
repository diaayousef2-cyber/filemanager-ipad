import SwiftUI
import AVFoundation
import Combine
import FileManagerCore

struct StageGroupPoster: Codable {
    var group: UUID
    var member: UUID
    var seconds: Double
    var photoArtwork: Data? = nil
}

struct MediaItemSnapshot: Codable {
    var id: UUID
    var source: UUID
    var playback: PreviewWorkspace
    var viewport: MediaViewport
    var fill: Bool
    var imagePaused: Bool
    var queue: [UUID]
    var playlistID: UUID?
    var groupPoster: StageGroupPoster? = nil
}
/// The private library's media windows, sealed with the library when it locks and reopened with it.
struct MediaStageSnapshot: Codable {
    var items: [MediaItemSnapshot]
    var windows: [StageWindow]
}

/// One piece of media on the stage: its decoder or picture, its queue and how it is viewed.
/// `id` is its window's: an item that moves to the next file in its queue is replaced by a new
/// item with the same `id`, so the window stays where it is.
@MainActor final class MediaItem: ObservableObject, Identifiable {
    let id: UUID
    let file: OpenFile
    let playback: PlaybackController?
    /// What Previous and Next move through, and the playlist it came from.
    var queue: [ExplorerEntry] { didSet { rebuildQueue(); playback?.syncLoop() } }
    // Player controls are redrawn frequently. Filter and index the queue only when
    // membership changes, rather than allocating/scanning an entire album per redraw.
    private var realmQueue: [ExplorerEntry] = []
    private var kindQueue: [ExplorerEntry] = []
    private var realmPositions: [String: Int] = [:]
    private var kindPositions: [String: Int] = [:]
    private func rebuildQueue() {
        let privateMode = privateMedia, mediaKind = kind
        realmQueue = queue.allSatisfy { ($0.vaultID != nil) == privateMode } ? queue : queue.filter { ($0.vaultID != nil) == privateMode }
        kindQueue = realmQueue.allSatisfy { $0.kind == mediaKind } ? realmQueue : realmQueue.filter { $0.kind == mediaKind }
        realmPositions = Dictionary(realmQueue.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        kindPositions = kindQueue.count == realmQueue.count ? realmPositions : Dictionary(kindQueue.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }
    func eligibleQueue(album: Bool) -> [ExplorerEntry] { album ? realmQueue : kindQueue }
    func queuePosition(album: Bool) -> Int? { (album ? realmPositions : kindPositions)[file.entry.id] }
    /// Immutable provenance. A vanished album is not permission to edit the original file.
    let playlistID: UUID?
    @Published var viewport = MediaViewport()
    /// Resistance shown while fingers pull past the zoom and pan limits; springs back to none.
    @Published var stretch = MediaStretch()
    /// Aspect fill instead of fit.
    @Published var fill = false
    /// Photos: the slideshow (or a GIF) is paused.
    @Published var imagePaused = false
    @Published private(set) var image: UIImage?
    @Published private(set) var gifSource: GIFFrameSource?
    @Published private(set) var imageSize = CGSize.zero
    @Published private(set) var error: String?
    /// A still for the shelf, made when the window is put away. Memory only.
    @Published private(set) var poster: UIImage?
    /// A saved group's durable (and private, when needed, sealed) cache slot.
    var groupPoster: StageGroupPoster?
    /// A saved shelf tile can display its cached poster without pinning a
    /// private reader or loading the metadata for its playback queue.
    var needsGroupSource = false
    var deferredQueue: [PlaylistReference]?
    var needsAlbumQueue = false
    fileprivate var queueRequest = UUID()
    fileprivate var groupSourceTask: Task<Void, Never>?
    fileprivate var groupQueueTask: Task<Void, Never>?
    fileprivate var queuedAdvance: (direction: Int, automatic: Bool)?
    var groupPosterEntry: ExplorerEntry? { groupPoster.map { file.entry.savedGroupIcon(group: $0.group, memberID: $0.member, at: $0.seconds, photoArtwork: $0.photoArtwork) } }
    fileprivate var stageConnected = false
    var displayStarted: Bool { task != nil }
    /// Was playing when the stage hid it: plays again when it is back on screen.
    var resumeWhenShown = false
    var slideElapsed = 0.0
    private var task: Task<Void, Never>?
    private var posterTask: Task<Void, Never>?
    private var posterMaker: VLCStillMaker?
    private(set) var stopped = false

    init(id: UUID = UUID(), file: OpenFile, state: PreviewWorkspace, vault: VaultStore, queue: [ExplorerEntry], playlistID: UUID?, saved: MediaItemSnapshot? = nil) {
        self.id = id; self.file = file; self.queue = queue; self.playlistID = playlistID
        let storedLoop = playlistID == nil ? file.entry.annotation?.alwaysLoop : file.entry.albumAlwaysLoop
        var initial = state
        if saved == nil, initial.loop == nil, let storedLoop, storedLoop.persistable {
            initial.loop = storedLoop; initial.seconds = storedLoop.start
        }
        playback = [.video, .audio].contains(file.entry.kind) ? PlaybackController(file: file, state: initial, vault: vault) : nil
        playback?.configurePersistentLoop(storedLoop)
        if let saved { viewport = saved.viewport.bounded; fill = saved.fill; imagePaused = saved.imagePaused; groupPoster = saved.groupPoster }
        rebuildQueue()
    }

    var kind: FileKind { file.entry.kind }
    var name: String { file.entry.displayedName }
    var privateMedia: Bool { file.entry.vaultID != nil }
    /// Width ÷ height of what is shown, once known. Audio windows are wide enough for their controls.
    var aspect: Double? {
        if kind == .audio { return 16.0 / 9 }
        let size = playback?.videoSize ?? imageSize
        guard size.width > 0, size.height > 0 else { return nil }
        return Double(size.width / size.height)
    }
    /// A video, a running slideshow or an animating GIF.
    var running: Bool { playback?.playing ?? !imagePaused }

    func start() {
        guard task == nil, !stopped else { return }
        task = Task { [weak self] in
            guard let self else { return }
            if let playback { await playback.start(); return }
            do {
                if file.entry.ext.lowercased() == "gif" {
                    let source = GIFFrameSource(file: file)
                    guard let first = await source.frame(at: 0, maxSide: 320) else { throw FMError.invalidData }
                    try Task.checkCancellation(); guard !stopped else { return }
                    imageSize = first.canvasSize
                    if first.count > 1 {
                        poster = UIImage(cgImage: first.image); gifSource = source
                        return
                    }
                    // A single-frame GIF is a still, not a reason to run a display clock.
                }
                guard let decoded = await ThumbnailWorker.shared.image(file: file, dimension: 4096) else { throw FMError.invalidData }
                try Task.checkCancellation(); guard !stopped else { return }
                imageSize = decoded.size; image = decoded
            } catch is CancellationError {} catch { if !Task.isCancelled && !stopped { self.error = error.localizedDescription } }
        }
    }

    /// A hidden still/GIF retains its aspect but not its full-resolution pixels,
    /// source data or active decoder. A later reveal starts one fresh request.
    func releaseHiddenImage() {
        guard kind == .image else { return }
        task?.cancel(); task = nil; image = nil; gifSource = nil; poster = nil; error = nil
    }

    func stop() {
        guard !stopped else { return }; stopped = true
        task?.cancel(); task = nil; posterTask?.cancel(); posterTask = nil; posterMaker?.cancel(); posterMaker = nil
        groupSourceTask?.cancel(); groupSourceTask = nil; groupQueueTask?.cancel(); groupQueueTask = nil; queuedAdvance = nil
        playback?.stop(); image = nil; gifSource = nil; poster = nil
    }

    /// Pauses; returns whether it was running.
    @discardableResult func pause() -> Bool {
        let was = playback?.stateSnapshot().wasPlaying ?? !imagePaused
        if let playback { playback.pause(user: false) } else { imagePaused = true }
        return was
    }
    func resume() {
        if let playback { playback.play(user: false) } else { imagePaused = false }
    }

    /// The current frame, small, for the shelf: read by Apple's decoder where it can (also while
    /// VLC plays), else by VLC's thumbnailer, in memory.
    func makePoster() {
        guard !stopped, displayStarted, kind == .video, let playback else { return }
        let seconds = playback.seconds, edits = playback.edits
        posterTask?.cancel(); posterMaker?.cancel(); posterMaker = nil
        if let asset = playback.asset, !playback.usingVLC || playback.applePlayable {
            posterTask = Task { [weak self] in
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 320, height: 320)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600); generator.requestedTimeToleranceAfter = .zero
                if !edits.visualIdentity { generator.videoComposition = try? await VideoRendering.composition(asset: asset, edits: edits, maxSide: 320) }
                let frame = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
                guard let self, !Task.isCancelled, !self.stopped, let frame else { return }
                self.poster = UIImage(cgImage: frame)
            }
        } else if playback.usingVLC {
            let maker = VLCStillMaker(playback: playback, width: 320)
            posterMaker = maker
            posterTask = Task { [weak self] in
                let frame = await maker.image(at: seconds)
                guard let self, !Task.isCancelled, !self.stopped, self.posterMaker === maker else { return }
                self.posterMaker = nil
                if let frame { self.poster = UIImage(cgImage: frame) }
            }
        }
    }

    func snapshot() -> MediaItemSnapshot? {
        guard let source = file.entry.vaultID else { return nil }
        var state = playback?.stateSnapshot() ?? PreviewWorkspace()
        if resumeWhenShown { state.wasPlaying = true }
        return MediaItemSnapshot(id: id, source: source, playback: state, viewport: viewport.bounded, fill: fill, imagePaused: !resumeWhenShown && imagePaused,
                                 queue: playlistID == nil ? (deferredQueue?.compactMap(\.item) ?? Array(queue.prefix(5_000)).compactMap(\.vaultID)) : [], playlistID: playlistID, groupPoster: groupPoster)
    }
}

/// Sleep timer: stop after a while or when the current item ends.
enum SleepTimer: Hashable {
    case minutes(Int)
    case endOfItem
    static let choices: [SleepTimer] = [.minutes(15), .minutes(30), .minutes(45), .minutes(60), .minutes(90), .endOfItem]
    var title: String {
        switch self { case let .minutes(value): return value >= 60 ? "\(value / 60) h" + (value % 60 > 0 ? " \(value % 60) min" : "") : "\(value) min"; case .endOfItem: return "End of current item" }
    }
}

/// What changes many times a second while a finger works on the stage, kept apart so the app
/// beneath (which follows `MediaStage` for its docks) is not redrawn with every movement.
@MainActor final class StageLive: ObservableObject {
    struct Drag: Equatable {
        var id: UUID
        /// The frame under the finger, in stage points.
        var frame: CGRect
        /// Where letting go docks the picture (or swaps it with a docked one).
        var target: StageDockTarget?
    }
    @Published var drag: Drag?
    /// A dock divider being moved: its side and the size under the finger (fraction, not yet
    /// bounded: below `StageDivider.collapse` letting go puts the dock away).
    @Published var divider: (side: StageDockSide, size: Double)?
    /// Where the shelf's stack sits (its center in stage points), once it has been dragged.
    @Published var shelfCenter: CGPoint?
    /// The full-screen player's bars.
    @Published private(set) var controlsVisible = true
    /// The picture whose small controls are showing.
    @Published var pictureControls: UUID?
    @Published var shelfOpen = false
    /// A short message over the stage ("Sleep timer ended").
    @Published private(set) var banner: String?
    /// How far the full-screen player has been pulled (points) and the point it shrinks around:
    /// where the finger went down, so the picture stays under it.
    @Published var pull = CGSize.zero
    @Published var pullAnchor = UnitPoint.center
    /// The dock a pulled player would join, as the frame it would take (stage points).
    @Published var pullTarget: CGRect?
    /// The full-screen player swiped up: lifted to a picture's size under the finger (`liftScale`
    /// of its size), becoming that picture when the finger lifts.
    @Published var lifted = false
    var liftScale = 1.0
    /// Where a window that is about to change place shows now (stage points), when that is not its
    /// frame: a player pulled or lifted into a picture. Its move starts there.
    var morphFrom: [UUID: CGRect] = [:]
    /// A picture opened by spreading two fingers whose fingers came back together: letting go
    /// closes it, and it says so.
    @Published var closingPicture: UUID?
    /// A sheet or menu from the player is open: plain-key shortcuts pause.
    @Published var modalOpen = false
    /// Pictures in flight after a throw (stage points), each on its own: a touch on another
    /// picture never stops or moves them.
    @Published private(set) var glides: [UUID: CGRect] = [:]
    private var flights: [UUID: (glide: StageGlide, safe: StageRect)] = [:]
    private var link: CADisplayLink?
    private var linkTarget: DisplayLinkTarget?
    private var lastTick: CFTimeInterval?
    /// A flight came to rest at this frame (fractions of the safe area): the stage takes it.
    var landed: (UUID, StageRect) -> Void = { _, _ in }
    private var hideTask: Task<Void, Never>?
    private var pictureTask: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?
    /// Asked before the bars hide: only while the media plays.
    var canHide: () -> Bool = { true }

    /// Shows the bars; they hide again after three seconds of playback.
    func showControls() {
        if !controlsVisible { Design.Motion.run(Design.Motion.quick) { controlsVisible = true } }
        hideTask?.cancel()
        #if DEBUG
        // Album UI checks exercise real menu actions, not transport auto-hide.
        // Slow hosted accessibility snapshots can otherwise outlast three
        // seconds between finding a visible control and tapping it.
        if ProcessInfo.processInfo.arguments.contains("--album-ui-fixture") { return }
        #endif
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, !self.modalOpen, self.canHide() else { return }
            Design.Motion.run(Design.Motion.fade) { self.controlsVisible = false }
        }
    }
    func toggleControls() {
        if controlsVisible { hideTask?.cancel(); Design.Motion.run(Design.Motion.fade) { controlsVisible = false } } else { showControls() }
    }
    func keepControls() { hideTask?.cancel(); if !controlsVisible { controlsVisible = true } }

    func showPictureControls(_ id: UUID) {
        if pictureControls != id { Design.Motion.run(Design.Motion.quick) { pictureControls = id } }
        pictureTask?.cancel()
        pictureTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.pictureControls == id, self.drag?.id != id else { return }
            Design.Motion.run(Design.Motion.fade) { self.pictureControls = nil }
        }
    }
    /// Keeps a picture's controls up (a finger is on its timeline) until `showPictureControls`.
    func holdPictureControls(_ id: UUID) {
        pictureTask?.cancel()
        if pictureControls != id { pictureControls = id }
    }
    func togglePictureControls(_ id: UUID) {
        if pictureControls == id { pictureTask?.cancel(); Design.Motion.run(Design.Motion.fade) { pictureControls = nil } } else { showPictureControls(id) }
    }

    // MARK: Throws

    /// Sends a released picture on its way from `frame` at the finger's speed; `landed` gives the
    /// stage its place. Thrown, it comes to rest whole inside `safe` (a margin from its edges);
    /// let go gently (`hanging`), it may rest hanging off an edge, as it can be dragged.
    func throwPicture(_ id: UUID, from frame: CGRect, velocity: CGSize, safe: StageRect, hanging: Bool = false) {
        let margin = hanging ? 0 : 8.0
        let bounds = StageRect(x: safe.x + margin, y: safe.y + margin, width: max(1, safe.width - 2 * margin), height: max(1, safe.height - 2 * margin))
        flights[id] = (StageGlide(frame: StageRect(frame), velocityX: Double(velocity.width), velocityY: Double(velocity.height), bounds: bounds,
                                  keep: hanging ? StageLayout.visible : nil), safe)
        glides[id] = frame
        guard link == nil else { return }
        let target = DisplayLinkTarget { [weak self] link in self?.tick(link) }
        let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.fire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link; linkTarget = target; lastTick = nil
    }

    /// A finger takes a picture in flight: it stops where it is, which is returned.
    @discardableResult
    func catchPicture(_ id: UUID) -> CGRect? {
        guard flights.removeValue(forKey: id) != nil else { return nil }
        let frame = glides.removeValue(forKey: id)
        if flights.isEmpty { stopLink() }
        return frame
    }

    /// Ends the flights of windows `gone` says left (closed, docked, put away), where they are.
    func endGlides(_ gone: (UUID) -> Bool) {
        for id in flights.keys where gone(id) { flights[id] = nil; glides[id] = nil }
        if flights.isEmpty { stopLink() }
    }

    private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTick.map { min(0.05, max(0, now - $0)) } ?? 1.0 / 120
        lastTick = now
        for id in Array(flights.keys) {
            // A landing below may end other flights (its window changed the stage).
            guard var flight = flights[id] else { continue }
            if flight.glide.step(dt) {
                flights[id] = nil
                landed(id, flight.glide.frame.normalized(in: flight.safe))
            } else { flights[id] = flight }
        }
        glides = flights.mapValues { $0.glide.frame.cgRect }
        if flights.isEmpty { stopLink() }
    }

    private func stopLink() { link?.invalidate(); link = nil; linkTarget = nil; lastTick = nil }

    func flash(_ text: String) {
        Design.Motion.run(Design.Motion.fade) { banner = text }
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled else { return }
            Design.Motion.run(Design.Motion.fade) { self.banner = nil }
        }
    }
}

/// Every piece of media the app plays: one opened normally (full screen, under the pictures),
/// any number of pictures that float, dock beside the app (four a side) or wait on the shelf, and at most one
/// picture opened full screen over everything. Decoders and readers live here, independent of
/// SwiftUI layout and rotation; `state` (pure, host-checked) says where each window is.
/// The stage as it would be once the gesture under way ends (a divider moved, a picture over a
/// dock): the app and the docks follow it live. Apart from `StageLive` so the app redraws only
/// when the layout changes, not with every movement of a finger.
@MainActor final class StagePreview: ObservableObject {
    @Published var state: StageState?
    /// The side a file dragged from the explorer would dock on.
    @Published var dropZone: StageDockSide?
    /// A file dragged over a docked picture: the dock place it would take. `slot` stands for it
    /// in `state` (nothing is drawn there but the box that says so).
    @Published var dropTarget: StageDockTarget?
    static let slot = UUID()
}

/// A display link's target that does not keep its owner alive.
@MainActor final class DisplayLinkTarget: NSObject {
    private let body: @MainActor (CADisplayLink) -> Void
    init(_ body: @escaping @MainActor (CADisplayLink) -> Void) { self.body = body }
    @objc func fire(_ link: CADisplayLink) { body(link) }
}

@MainActor final class MediaStage: ObservableObject {
    @Published private(set) var state = StageState()
    @Published private(set) var items: [UUID: MediaItem] = [:]
    @Published private(set) var sleep: SleepTimer? {
        didSet { if (sleep == .endOfItem) != (oldValue == .endOfItem) { fullItem?.playback?.syncLoop() } }
    }
    @Published private(set) var sleepDeadline: Date?
    /// Windows that play, pause, seek and change speed together, keeping their offsets.
    @Published private(set) var synced: Set<UUID> = []
    /// Width ÷ height of every window's media, for the layout. Published when a size becomes known
    /// (the next item of a queue may have another shape), so the window takes the new shape at once.
    @Published private(set) var aspects: [UUID: Double] = [:]
    private var shapeWatches: [UUID: AnyCancellable] = [:]
    /// The app shows through while the full-screen player is pulled down.
    @Published var revealing = false
    let live = StageLive()
    let preview = StagePreview()
    private weak var app: AppModel?
    /// The other library's windows while this one is open: off the stage and paused.
    private var away: (windows: [StageWindow], items: [UUID: MediaItem])?
    private let vault: VaultStore
    private enum Cover { case privateMedia, everything }
    private var cover: Cover?
    private var generation = UUID()
    private var ticker: Task<Void, Never>?
    var maintenanceClockActive: Bool { ticker != nil }
    private var replacing: Set<UUID> = []
    private var offsets: [UUID: Double] = [:]
    private var prepared: (window: UUID, entry: ExplorerEntry, item: MediaItem)?
    private var preparing = false
    private var albumQueueRevision = UUID()
    private var pendingAlbumQueues = Set<UUID>()
    private var albumQueueTask: Task<Void, Never>?
    private var music: AVPlayer?
    private var musicLoader: EncryptedAssetLoader?
    private var musicReader: CryptoReader?
    private var musicFor: PlaylistReference?
    private var musicRequest: UUID?
    private var musicLoop: NSObjectProtocol?

    init(app: AppModel) {
        self.app = app; vault = app.vault
        live.canHide = { [weak self] in self?.fullItem?.running ?? false }
        // A thrown picture at rest: the stage takes its place (where it already shows, so nothing moves).
        live.landed = { [weak self] id, frame in
            guard let self, self.state.window(id)?.mode.floating == true else { return }
            withAnimation(nil) { self.apply(animated: false) { $0.float(id, frame: frame) } }
        }
    }

    private var layoutCache = StageLayoutCache()
    func layout(_ state: StageState, full: StageRect, safe: StageRect, preview: Bool = false) -> StageLayout {
        layoutCache.layout(state, bounds: full, safe: safe, aspects: aspects, minimum: 140, preview: preview)
    }

    static func supported(_ entry: ExplorerEntry) -> Bool { [.video, .audio, .image].contains(entry.kind) }

    /// The item drawn full screen on top: a picture opened full screen, else the main one.
    var fullItem: MediaItem? { (state.expanded ?? state.main).flatMap { items[$0.id] } }
    var isEmpty: Bool { items.isEmpty }
    func item(_ id: UUID) -> MediaItem? { items[id] }

    // MARK: Opening and closing

    /// Shows `file` full screen (or as a picture). The stage owns the file's reader from here on.
    /// `id` names the window (a spread of two fingers follows it from before it opens); `position`
    /// is its place in the dock on `side`.
    @discardableResult
    func open(_ file: OpenFile, queue: [ExplorerEntry] = [], playlist: UUID? = nil, state playbackState: PreviewWorkspace = .fresh, asPicture: Bool = false,
              frame: StageRect? = nil, dock side: StageDockSide? = nil, position: Int? = nil, id: UUID? = nil) -> Bool {
        guard Self.supported(file.entry), app != nil, id.map({ items[$0] == nil }) ?? true else { revoke(file); return false }
        var frame = frame, following: CGRect?
        if let id, let spread = spreads[id] {
            // Fingers closed again before the file opened: it never shows.
            if spread.ended == .close { spreads[id] = nil; revoke(file); return false }
            frame = spread.place
            if spread.ended == nil { following = spread.frame } else { spreads[id] = nil }
        }
        var playbackState = playbackState
        // A picture opened beside audible media starts quiet; its speaker button gives it sound.
        if asPicture, items.values.contains(where: { $0.playback?.playing == true && $0.playback?.audible == true }) { playbackState.edits.muted = true }
        let item = MediaItem(id: id ?? UUID(), file: file, state: playbackState, vault: vault, queue: queue.isEmpty ? [file.entry] : queue, playlistID: playlist)
        items[item.id] = item
        if asPicture {
            apply { state in
                state.openPicture(item.id, frame: frame)
                if let side { state.place(item.id, at: .dock(side, position ?? Int.max)) }
            }
            if let following { live.drag = StageLive.Drag(id: item.id, frame: following) }
            // A file dropped on a dock has taken the place its preview showed.
            if side != nil { clearDrop() }
        }
        else {
            var replaced: UUID?
            apply { replaced = $0.openMain(item.id) }
            if let replaced, let old = items.removeValue(forKey: replaced) { teardown(old) }
            live.showControls()
            // Keys go to the player, not to a field or list left under it.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        connect(item); activate(item, shown: visible(state).contains(item.id))
        updateStageClock()
        return true
    }

    /// Closes a window. `gracefully`: it leaves at once, silent, and its decoder stops once it has
    /// gone, so nothing stops drawing in a window still on screen (a VLC picture left a black box).
    func close(_ id: UUID, gracefully: Bool = true) {
        guard let item = items[id] else { return }
        // A live preview from a gesture on this window would outlive it.
        if preview.state?.window(id) != nil { preview.state = nil }
        if live.closingPicture == id { live.closingPicture = nil }
        apply { $0.close(id) }
        items[id] = nil
        if gracefully {
            item.pause(); item.resumeWhenShown = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated { if let self { self.teardown(item) } else { item.stop() } }
            }
        } else { teardown(item) }
        if items.isEmpty { stopTicker(); live.shelfOpen = false; revealing = false }
    }

    func closeAll() {
        spreads = [:]
        for item in Array(items.values) { close(item.id, gracefully: false) }
        if let away { self.away = nil; away.items.values.forEach(teardown) }
    }

    // MARK: Libraries

    /// The other library opens: every window steps off the stage, paused, until `stepBack`.
    func stepAside() {
        guard away == nil else { return }
        albumQueueTask?.cancel(); albumQueueRevision = UUID(); dropPrepared()
        var next = state
        let windows = next.take(Set(items.keys))
        // Paused and held: nothing (the Lock Screen included) plays them until this library is back.
        for item in items.values { item.resumeWhenShown = item.pause() || item.resumeWhenShown; item.releaseHiddenImage(); item.playback?.setCovered(true) }
        away = (windows, items)
        items = [:]; preview.state = nil
        live.drag = nil; live.divider = nil; live.shelfOpen = false; revealing = false
        withAnimation(nil) { state = next }
        stopTicker()
    }

    /// Back in this library: its windows return where they were, playing again if they were.
    func stepBack() {
        guard let away else { return }
        self.away = nil
        var next = state
        let adopted = next.adopt(away.windows)
        for (id, item) in away.items {
            if adopted.contains(id) { items[id] = item } else { teardown(item) }
        }
        withAnimation(nil) { state = next }
        // Back while the app is in the background (the library locked on its timer), nothing starts playing unseen.
        let shown = visible(state), active = UIApplication.shared.applicationState == .active
        for id in adopted {
            guard let item = items[id] else { continue }
            activate(item, shown: active && shown.contains(id))
        }
        if !items.isEmpty { if active { updateStageClock() }; if state.covering { live.showControls() } }
    }

    /// The private library's windows, for sealing with it.
    func snapshot() -> MediaStageSnapshot? {
        let saved = items.values.filter(\.privateMedia).compactMap { $0.snapshot() }
        guard !saved.isEmpty else { return nil }
        let ids = Set(saved.map(\.id))
        return MediaStageSnapshot(items: saved, windows: state.windows.filter { ids.contains($0.id) })
    }

    /// Closes the private library's windows (it is locking); their readers end with them.
    /// Closes every window of the private library's session, public files opened from its Public
    /// folder too: after a lock nothing on screen may show where the person has been. (My Files'
    /// own windows stepped aside when the library opened and come back with `stepBack`.)
    func closePrivate() {
        albumQueueTask?.cancel(); albumQueueRevision = UUID(); dropPrepared()
        for item in Array(items.values) { close(item.id, gracefully: false) }
    }

    /// Reopens sealed private windows where they were, playing if they were.
    func restore(_ snapshot: MediaStageSnapshot, isCurrent: () -> Bool) async {
        guard let app, isCurrent() else { return }
        let origin = app.fileInteractionSession
        func current() -> Bool { !Task.isCancelled && isCurrent() && origin == app.fileInteractionSession }
        // Resolve only actual windows, once each, in one inventory hop. A
        // malformed duplicated/detached snapshot must not open an orphan reader.
        let windows = Dictionary(snapshot.windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = []
        let savedItems = snapshot.items.filter { windows[$0.id] != nil && items[$0.id] == nil && seen.insert($0.id).inserted }
        let ids = Array(Set(savedItems.map(\.source)))
        guard !ids.isEmpty, let records = try? await vault.albumItems(ids), current() else { return }
        let notes = (try? await vault.itemAnnotations(for: ids)) ?? [:]
        guard current() else { return }
        let found = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let needed = Set(savedItems.compactMap(\.playlistID))
        var albums: [UUID: FileAlbum] = [:], styles: [UUID: AlbumStyleIndex] = [:]
        for album in app.playlists where needed.contains(album.id) { albums[album.id] = album; styles[album.id] = AlbumStyleIndex(album) }
        let hasExpanded = snapshot.windows.contains { $0.mode.expanded }
        var opened: [UUID: MediaItem] = [:], queues: [UUID: [ExplorerEntry]] = [:]
        for saved in savedItems {
            guard current() else { break }
            guard items[saved.id] == nil, let record = found[saved.source], !record.folder, let window = windows[saved.id] else { continue }
            let dormant = window.mode.minimized || (window.mode == .main && hasExpanded)
            var entry = AppModel.entry(record); entry.annotation = notes[saved.source] ?? entry.annotation
            guard Self.supported(entry) else { continue }
            entry.albumBound = saved.playlistID != nil
            if let id = saved.playlistID, let style = styles[id] { entry = Self.presented(entry, style: style) }
            var queue: [ExplorerEntry] = [], later: [PlaylistReference]?, albumLater = false
            if let id = saved.playlistID, let album = albums[id] {
                if dormant { albumLater = true }
                else if let known = queues[id] { queue = known }
                else { queue = (try? await app.playlistEntries(album)) ?? []; queues[id] = queue }
            } else if !saved.queue.isEmpty {
                let refs = saved.queue.prefix(5_000).map { PlaylistReference(item: $0) }
                if dormant { later = refs }
                else {
                    let resolved = (try? await app.resolveGroupReferences(refs)) ?? [:]
                    queue = refs.compactMap { resolved[$0] }
                }
            }
            guard current(), items[saved.id] == nil else { continue }
            let file: OpenFile
            if dormant { file = OpenFile(entry: entry) }
            else {
                guard let openedFile = try? await app.open(entry) else { continue }
                guard current(), items[saved.id] == nil else { await release(openedFile); continue }
                file = openedFile
            }
            var playback = saved.playback
            if dormant { playback.wasPlaying = false }
            let item = MediaItem(id: saved.id, file: file, state: playback, vault: vault, queue: queue.isEmpty ? [entry] : queue, playlistID: saved.playlistID, saved: saved)
            item.needsGroupSource = dormant; item.deferredQueue = later; item.needsAlbumQueue = albumLater
            item.imagePaused = dormant || saved.imagePaused
            item.resumeWhenShown = dormant && (entry.kind == .image ? !saved.imagePaused : saved.playback.wasPlaying)
            opened[saved.id] = item
        }
        guard current() else { for item in opened.values { item.stop(); await release(item.file) }; return }
        var next = state
        let adopted = next.adopt(snapshot.windows.filter { opened[$0.id] != nil })
        for (id, item) in opened where !adopted.contains(id) { item.stop(); revoke(item.file) }
        for id in adopted { if let item = opened[id] { items[id] = item } }
        withAnimation(nil) { state = next }
        let writable = writableAlbumMembers(for: Array(opened.values), in: app.playlists), shown = visible(state)
        for id in adopted {
            guard let item = items[id] else { continue }
            connect(item, albumMember: writable[id] != nil); activate(item, shown: shown.contains(id))
        }
        if !items.isEmpty { updateStageClock(); if state.covering { live.showControls() } }
    }

    // MARK: Picture groups

    /// Pictures on the stage (every window but the main player), back to front.
    var pictureCount: Int { state.windows.filter { $0.mode != .main }.count }

    /// The pictures on the stage as members of a group: each file, where its window is and how it
    /// plays. Files in Recently Deleted are left out.
    func groupMembers() -> (members: [PictureGroupMember], synced: [UUID]) {
        var members: [PictureGroupMember] = [], synced: [UUID] = []
        for window in state.windows where window.mode != .main {
            guard let item = items[window.id], !item.file.entry.inTrash, let reference = Self.reference(item.file.entry) else { continue }
            let snapshot = item.playback?.stateSnapshot()
            var playback = PictureGroupPlayback()
            if let snapshot {
                playback.seconds = snapshot.seconds; playback.rate = Double(snapshot.rate); playback.repeatMode = snapshot.repeatMode
                playback.shuffle = snapshot.shuffle; playback.playNext = snapshot.playNext; playback.usingVLC = snapshot.usingVLC
                playback.playing = snapshot.wasPlaying || item.resumeWhenShown; playback.loop = snapshot.loop; playback.edits = snapshot.edits
            } else { playback.playing = !item.imagePaused || item.resumeWhenShown }
            let eligible = item.eligibleQueue(album: true)
            let range = PictureGroups.queueRange(count: eligible.count, position: item.queuePosition(album: true))
            let queue = item.deferredQueue ?? (eligible.count > 1 ? eligible[range].compactMap(Self.reference) : [])
            var member = PictureGroupMember(id: window.id, source: reference, name: item.name, kind: item.kind.rawValue, placement: window.mode.placement ?? .floating,
                                            minimized: window.mode.minimized, frame: window.frame, opacity: window.opacity, passThrough: window.passThrough,
                                            fill: item.fill, viewport: item.viewport.bounded, playback: playback, queue: queue, playlistID: item.playlistID)
            if item.kind == .image, item.playlistID != nil { member.photoArtwork = item.file.entry.thumbnail?.encoded() ?? Data() }
            members.append(member)
            if self.synced.contains(window.id) { synced.append(member.id) }
        }
        return (members, synced.count > 1 ? synced : [])
    }

    static func reference(_ entry: ExplorerEntry) -> PlaylistReference? {
        if let id = entry.vaultID { return PlaylistReference(item: id) }
        return entry.publicPath.map { PlaylistReference(path: $0, identity: entry.publicIdentity) }
    }

    private static func presented(_ entry: ExplorerEntry, style: AlbumStyleIndex) -> ExplorerEntry {
        var value = entry; value.albumBound = true
        if let ref = reference(entry), let info = style.style(for: ref) {
            value.albumAlwaysLoop = info.alwaysLoop; value.albumTitle = info.alias; value.thumbnail = info.effectiveThumbnail(original: entry.thumbnail)
        }
        return value
    }

    /// Opens a group's pictures, each where it was and playing as it was. `files` holds the
    /// members whose file opened (the stage owns their readers from here on) and each one's queue.
    /// Replacing, the pictures on the stage close first. On the shelf, every picture waits there.
    func openGroup(_ group: PictureGroup, files: [UUID: (file: OpenFile, queue: [ExplorerEntry])], replacing: Bool, shelf: Bool, deferredSources: Set<UUID> = [], deferQueues: Bool = false) {
        let members = group.members.filter { files[$0.id] != nil }
        guard !members.isEmpty, app != nil else { files.values.forEach { revoke($0.file) }; return }
        var opened: [UUID: MediaItem] = [:], ids: [UUID] = []
        // Compile only the albums used by this group, once per open. The previous per-row
        // scans multiplied each saved queue by the full album (and scanned the styles again).
        let needed = Set(members.compactMap(\.playlistID))
        var albums: [UUID: AlbumStyleIndex] = [:]
        if !needed.isEmpty {
            for album in app?.playlists ?? [] where needed.contains(album.id) { albums[album.id] = AlbumStyleIndex(album) }
        }
        for member in members {
            guard let source = files[member.id] else { continue }
            var file = source.file, queue = source.queue
            let album = member.playlistID.flatMap { albums[$0] }
            file.entry.albumBound = member.playlistID != nil
            if let album {
                file.entry = Self.presented(file.entry, style: album)
                queue = queue.map { Self.presented($0, style: album) }
            }
            var playback = PreviewWorkspace()
            playback.seconds = member.playback.seconds; playback.rate = Float(member.playback.rate); playback.edits = member.playback.edits
            playback.repeatMode = member.playback.repeatMode; playback.shuffle = member.playback.shuffle; playback.playNext = member.playback.playNext
            playback.usingVLC = member.playback.usingVLC; playback.loop = member.playback.loop
            // Hidden pictures wait paused and play once they are shown.
            let hidden = shelf || member.minimized
            playback.wasPlaying = member.playback.playing && !hidden
            let item = MediaItem(file: file, state: playback, vault: vault, queue: queue.isEmpty ? [file.entry] : queue, playlistID: member.playlistID)
            item.needsGroupSource = deferredSources.contains(member.id)
            if deferQueues && !member.queue.isEmpty { item.deferredQueue = member.queue }
            // New album-origin photos carry their saved framing. For a group predating
            // that field, its saved dock slot used the library photo, not today's album crop.
            let recipe = member.photoArtwork ?? (member.kind == "image" && member.playlistID != nil ? (source.file.entry.thumbnail?.encoded() ?? Data()) : nil)
            item.groupPoster = StageGroupPoster(group: group.id, member: member.id, seconds: member.playback.seconds, photoArtwork: recipe)
            item.viewport = member.viewport.bounded; item.fill = member.fill
            item.imagePaused = !member.playback.playing || hidden
            item.resumeWhenShown = hidden && member.playback.playing
            opened[member.id] = item; ids.append(item.id)
            items[item.id] = item
        }
        var group = group; group.members = members
        var windows = PictureGroups.windows(group, ids: ids)
        if shelf { windows = windows.map { var window = $0; if case let .shown(place) = window.mode { window.mode = .minimized(place) }; return window } }
        var removed: [UUID] = []
        if preview.state != nil { preview.state = nil }
        apply { state in removed = state.openGroup(windows, docks: group.docks, replacing: replacing).removed }
        for id in removed { if let item = items.removeValue(forKey: id) { teardown(item) } }
        let writable = writableAlbumMembers(for: Array(opened.values), in: app?.playlists ?? [])
        let shown = visible(state)
        for item in opened.values {
            connect(item, albumMember: writable[item.id] != nil); activate(item, shown: shown.contains(item.id))
        }
        let syncedIDs = group.synced.compactMap { opened[$0]?.id }
        if syncedIDs.count > 1 { for id in syncedIDs { synced.insert(id) }; setSync(syncedIDs[0], true) }
        updateStageClock()
    }

    /// Closes windows showing any of `entries` (deleted, moved or renamed files).
    func close(showing entries: Set<String>) {
        // Their files changed: readers go at once.
        for item in Array(items.values) where entries.contains(item.file.entry.id) { close(item.id, gracefully: false) }
    }

    private func teardown(_ item: MediaItem) {
        if prepared?.window == item.id { dropPrepared() }
        synced.remove(item.id); offsets[item.id] = nil; replacing.remove(item.id)
        if items[item.id] == nil { shapeWatches[item.id] = nil; aspects[item.id] = nil }
        item.stop(); revoke(item.file)
        if musicItem == nil { stopMusic() }
    }

    // MARK: Windows

    /// Runs a change of the stage and pauses what it hides, resuming what comes back.
    private func apply(animated: Bool = true, _ change: (inout StageState) -> Void) {
        let before = visible(state)
        var next = state
        change(&next)
        guard next != state else { return }
        let after = visible(next)
        if animated { withAnimation(Design.Motion.resolved(Design.Motion.move)) { state = next } } else { state = next }
        for id in before.subtracting(after) {
            guard let item = items[id] else { continue }
            item.resumeWhenShown = item.pause() || item.resumeWhenShown
            // On the shelf it shows the picture it was put away at.
            if let window = next.window(id) {
                if window.mode.minimized { item.makePoster() }
                item.releaseHiddenImage()
            } // A closing picture keeps its pixels until the native exit animation ends.
        }
        for id in after.subtracting(before) {
            guard let item = items[id] else { continue }
            activate(item, shown: true)
        }
        if after.isEmpty || next.minimized.isEmpty { live.shelfOpen = false }
        // Full screen or a picture: whether an item loops itself may have changed.
        for item in items.values { item.playback?.syncLoop() }
        // A finger's frame left over for a window that is gone or no longer afloat.
        if let drag = live.drag, next.window(drag.id)?.mode.placement == nil { live.drag = nil }
        // A throw in flight ends with its window leaving the floating pictures.
        live.endGlides { next.window($0)?.mode.floating != true }
        updateStageClock(shown: after)
    }

    /// The stage can own a checked reader, queue and cached icon without opening
    /// AV/VLC/ImageIO. A paused window still needs its first picture on reveal.
    private func activate(_ item: MediaItem, shown: Bool) {
        guard item.stageConnected else { return }
        if covers(item) { item.playback?.setCovered(true); return }
        // Uncovering a suspended decoder can itself start playback. Hidden
        // items stay suspended until their own window actually reappears.
        guard shown else { return }
        if item.needsGroupSource { openDeferredSource(item); return }
        resolveDeferredQueue(item)
        item.playback?.setCovered(false)
        item.start()
        if item.resumeWhenShown { item.resumeWhenShown = false; item.resume() }
    }

    /// Only reveal opens the backing file. A restore/lock, close, new file in
    /// the same window, or dismissal while opening cannot publish a late reader.
    private func openDeferredSource(_ item: MediaItem) {
        guard item.groupSourceTask == nil, let app else { return }
        let token = generation, origin = app.fileInteractionSession
        item.groupSourceTask = Task { [weak self, weak item] in
            guard let self, let item else { return }
            defer { item.groupSourceTask = nil }
            do {
                let file = try await app.open(item.file.entry)
                guard !Task.isCancelled, origin == app.fileInteractionSession, token == self.generation,
                      self.items[item.id] === item, self.visible(self.state).contains(item.id), !self.covers(item) else {
                    await self.release(file); return
                }
                let playback = item.playback?.stateSnapshot() ?? .fresh
                let live = MediaItem(id: item.id, file: file, state: playback, vault: self.vault, queue: item.queue, playlistID: item.playlistID)
                live.groupPoster = item.groupPoster; live.deferredQueue = item.deferredQueue; live.needsAlbumQueue = item.needsAlbumQueue
                live.queuedAdvance = item.queuedAdvance; live.viewport = item.viewport
                live.imagePaused = item.imagePaused; live.resumeWhenShown = item.resumeWhenShown
                self.replace(item, with: live)
                self.activate(live, shown: true)
            } catch {
                if !Task.isCancelled, self.items[item.id] === item, origin == app.fileInteractionSession { self.live.flash(FileJob.message(error)) }
            }
        }
    }

    /// Resolve a visible window's saved queue once, independently of other
    /// shelf items. The reference array remains intact if the lookup is cancelled.
    private func resolveDeferredQueue(_ item: MediaItem) {
        guard item.deferredQueue != nil || item.needsAlbumQueue, item.groupQueueTask == nil, let app else { return }
        let token = generation, origin = app.fileInteractionSession, refs = item.deferredQueue ?? [], request = UUID()
        item.queueRequest = request
        item.groupQueueTask = Task { [weak self, weak item] in
            guard let self, let item else { return }
            defer { if item.queueRequest == request { item.groupQueueTask = nil } }
            do {
                let album = item.playlistID.flatMap { id in app.playlists.first { $0.id == id } }
                var queue: [ExplorerEntry] = []
                if item.needsAlbumQueue, let album { queue = try await app.playlistEntries(album) }
                else if !refs.isEmpty {
                    let found = try await app.resolveGroupReferences(refs)
                    queue = refs.compactMap { found[$0] }.filter(Self.supported)
                    if let album {
                        let style = AlbumStyleIndex(album)
                        queue = queue.map { Self.presented($0, style: style) }
                    }
                }
                guard !Task.isCancelled, origin == app.fileInteractionSession, token == self.generation,
                      self.items[item.id] === item, item.queueRequest == request, item.deferredQueue != nil || item.needsAlbumQueue else { return }
                item.deferredQueue = nil; item.needsAlbumQueue = false
                item.queue = queue.isEmpty ? [item.file.entry] : queue
                // Controls consume the new lightweight queue indices, not the arrays.
                item.objectWillChange.send()
                if let intent = item.queuedAdvance {
                    item.queuedAdvance = nil; self.advance(item, direction: intent.direction, automatic: intent.automatic)
                }
            } catch {
                item.queuedAdvance = nil
                if !Task.isCancelled, origin == app.fileInteractionSession, self.items[item.id] === item { self.live.flash(FileJob.message(error)) }
            }
        }
    }

    private func visible(_ state: StageState) -> Set<UUID> {
        let mainVisible = state.expanded == nil
        var shown: Set<UUID> = []
        for window in state.windows {
            switch window.mode {
            case .main where mainVisible, .shown, .expanded: shown.insert(window.id)
            default: break
            }
        }
        return shown
    }

    /// The main player becomes a picture: at `frame` (fractions of the safe area) when given, and
    /// straight into a dock when asked.
    func toPicture(_ id: UUID, frame: StageRect? = nil, target: StageDockTarget? = nil) {
        guard state.window(id)?.mode == .main else { return }
        apply { state in
            state.toPicture(id, frame: frame)
            if let target { state.place(id, at: target) }
        }
        live.showPictureControls(id)
    }
    func expand(_ id: UUID) { apply { $0.expand(id) }; live.showControls() }
    func collapse() { apply { _ = $0.collapse() } }
    /// A picture pulled out of full screen goes back to the stage in one move: at `frame`, or into
    /// the dock place `target`.
    func collapse(_ id: UUID, to frame: StageRect, target: StageDockTarget?) {
        apply { state in
            guard state.collapse() else { return }
            if let target { state.place(id, at: target) } else { state.float(id, frame: frame) }
        }
        live.showPictureControls(id)
    }
    func minimize(_ id: UUID) { apply { $0.minimize(id) } }
    func restore(_ id: UUID) { apply { $0.restore(id) }; live.showPictureControls(id) }
    func restoreAll() { for window in state.minimized { restore(window.id) } }
    func bringToFront(_ id: UUID) { guard state.windows.last?.id != id else { return }; apply { $0.bringToFront(id) } }
    func dock(_ id: UUID, side: StageDockSide) { apply { $0.dock(id, side: side) } }
    /// A picture goes to a dock's place, or swaps with a docked picture.
    func place(_ id: UUID, at target: StageDockTarget) { apply { $0.place(id, at: target) } }
    /// Every picture of a side goes to the shelf.
    func minimizeDock(_ side: StageDockSide) { apply { $0.minimizeDock(side) } }
    /// Every picture on screen goes to the shelf.
    func minimizeAll() { apply { $0.minimizeAll() } }
    /// Floating pictures tiled over `area` (the safe area, in points), each as large as its cell allows.
    func arrange(in area: StageRect) { apply { $0.arrange(size: area, aspects: aspects) } }
    func float(_ id: UUID, frame: StageRect) { apply { $0.float(id, frame: frame) } }
    func setOpacity(_ id: UUID, _ value: Double) { apply { $0.setOpacity(id, value) } }
    func setPassThrough(_ id: UUID, _ value: Bool) {
        apply { $0.setPassThrough(id, value) }
        if value { live.flash("Touches pass through: drag the handle to move it") }
    }
    func setDock(_ side: StageDockSide, size: Double) { apply { $0.setDock(side, size: size) } }

    // MARK: Two fingers spread on a file

    /// A picture opened by spreading two fingers on a file follows them until they lift: `frame`
    /// in stage points, `place` the same as fractions of the safe area. Its window may still be
    /// opening (it then opens there).
    private enum SpreadEnd { case close, keep }
    private var spreads: [UUID: (frame: CGRect, place: StageRect, ended: SpreadEnd?)] = [:]

    /// `closing`: the fingers came back together; letting go now closes the picture, and it says so.
    func spread(_ id: UUID, frame: CGRect, place: StageRect, closing: Bool = false) {
        spreads[id] = (frame, place, nil)
        let cue = closing ? id : nil
        if live.closingPicture != cue { withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { live.closingPicture = cue } }
        guard items[id] != nil, state.window(id)?.mode.floating == true else { return }
        live.drag = StageLive.Drag(id: id, frame: frame)
    }

    /// The fingers lifted: the picture stays where they left it, or (`close`: they came back
    /// together) closes.
    func endSpread(_ id: UUID, close closing: Bool) {
        if live.closingPicture == id, !closing { withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { live.closingPicture = nil } }
        guard let spread = spreads[id] else { return }
        guard items[id] != nil else { spreads[id]?.ended = closing ? .close : .keep; return }
        spreads[id] = nil
        if closing { close(id); return }
        if live.drag?.id == id {
            float(id, frame: spread.place)
            withAnimation(Design.Motion.resolved(Design.Motion.move)) { live.drag = nil }
        }
    }

    // MARK: A file dragged over a dock

    private var dropLeaving: Task<Void, Never>?
    /// Dropped: the room is kept for the window on its way, whatever the other dock views say.
    private var dropHeld = false

    /// A file from the explorer over the dock on `side` at `point` (stage points): the dock makes
    /// room where it would go. The place comes from `layout`, the stage before the drag, and the
    /// point alone, so the room it makes never moves the answer (whichever view reports it).
    @discardableResult
    func dockDrop(at point: CGPoint, side: StageDockSide, layout: StageLayout) -> Bool {
        dropLeaving?.cancel(); dropLeaving = nil
        guard !dropHeld else { return false }
        guard app?.dockableDrag != nil,
              let position = StageLayout.dropPosition(x: Double(point.x), y: Double(point.y), side: side, state: state, layout: layout) else { leaveDrop(); return false }
        previewDrop(.dock(side, position))
        return true
    }

    /// The drag left a dock view: the room closes unless another one takes it up at once (the
    /// finger only moved from a picture to the room beside it).
    func leaveDrop() {
        guard preview.dropTarget != nil, dropLeaving == nil, !dropHeld else { return }
        dropLeaving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            self.dropLeaving = nil; self.clearDrop()
        }
    }

    func performDockDrop(at point: CGPoint, side: StageDockSide, layout: StageLayout) {
        dropLeaving?.cancel(); dropLeaving = nil
        guard let app, let entry = app.dockableDrag,
              let position = StageLayout.dropPosition(x: Double(point.x), y: Double(point.y), side: side, state: state, layout: layout) else { clearDrop(); return }
        previewDrop(.dock(side, position)); holdDrop()
        dropHeld = true
        app.openLoopingPicture(entry, dock: side, position: position)
    }

    /// Shows the dock making room at `target` for a file dragged from the explorer.
    private func previewDrop(_ target: StageDockTarget) {
        guard preview.dropTarget != target else { return }
        var next = state
        next.openPicture(StagePreview.slot)
        guard next.place(StagePreview.slot, at: target) else { clearDrop(); return }
        preview.dropTarget = target; preview.state = next
    }
    func clearDrop() {
        dropHeld = false
        guard preview.dropTarget != nil else { return }
        preview.dropTarget = nil; preview.state = nil
    }
    /// Dropped: the room stays until the file's window takes it (a moment while it opens), or
    /// goes if it never does.
    private func holdDrop() {
        let target = preview.dropTarget
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.preview.dropTarget == target else { return }
            self.clearDrop()
        }
    }

    // MARK: Playback across windows

    func pauseAll() { items.values.forEach { $0.pause(); $0.resumeWhenShown = false } }
    /// Only this window makes sound.
    func solo(_ id: UUID) {
        for item in items.values where item.id != id { item.playback?.mute() }
        items[id]?.playback?.unmute()
    }
    func enteredBackground() { items.values.forEach { $0.playback?.enteredBackground() } }

    /// Privacy cover: the private library's media (or everything) stops while the app is hidden.
    func setCovered(_ value: Bool, everything: Bool = false) {
        cover = value ? (everything ? .everything : .privateMedia) : nil
        let shown = visible(state)
        for item in items.values {
            if covers(item), item.kind == .image {
                item.resumeWhenShown = item.pause() || item.resumeWhenShown
                item.releaseHiddenImage()
            }
            activate(item, shown: shown.contains(item.id))
        }
        if value { music?.pause() }
        updateStageClock(shown: shown)
    }
    private func covers(_ item: MediaItem) -> Bool {
        switch cover { case nil: return false; case .everything?: return true; case .privateMedia?: return item.privateMedia }
    }

    func setSync(_ id: UUID, _ value: Bool) {
        if value { synced.insert(id) } else { synced.remove(id) }
        offsets = [:]
        guard synced.count > 1, let reference = items[id]?.playback ?? synced.lazy.compactMap({ self.items[$0]?.playback }).first else {
            if value { live.flash("Sync another window to play them together") }
            return
        }
        let origin = reference.timelinePosition()
        for member in synced { if let playback = items[member]?.playback { offsets[member] = playback.timelinePosition() - origin } }
        if value { live.flash("Synced: play, pause, seek and speed move together") }
    }

    private func mirror(_ intent: PlaybackIntent, from source: MediaItem) {
        guard synced.count > 1, synced.contains(source.id), let base = offsets[source.id] else { return }
        let shown = visible(state)
        for id in synced where id != source.id {
            guard let item = items[id], let playback = item.playback, let offset = offsets[id] else { continue }
            switch intent {
            case .play:
                if shown.contains(id), !covers(item) { playback.play(user: false) } else { item.resumeWhenShown = true }
            case .pause: item.resumeWhenShown = false; playback.pause(user: false)
            case let .seek(time):
                let target = time - base + offset
                if !playback.setDeferredStageSeek(to: target) { playback.go(to: target, user: false) }
            case let .rate(rate): playback.setRate(rate, user: false)
            case let .step(direction):
                if !shown.contains(id) || covers(item) {
                    if let sourcePlayer = source.playback {
                        let time = max(0, sourcePlayer.timelinePosition() - base + offset)
                        if !playback.setDeferredStageSeek(to: time) { playback.go(to: time, user: false) }
                    }
                } else { playback.step(direction, user: false) }
            }
        }
    }

    private func correctDrift() {
        guard synced.count > 1,
              let reference = synced.first(where: { items[$0]?.playback?.canMeasureDrift == true }),
              let source = items[reference]?.playback, let base = offsets[reference] else { return }
        // Compare the same instant. Quarter-second UI samples from different
        // panes can look half a second apart at 2× even when perfectly synced.
        let origin = source.timelinePosition() - base
        for id in synced where id != reference {
            guard let playback = items[id]?.playback, playback.canMeasureDrift, let offset = offsets[id] else { continue }
            let target = origin + offset
            if target >= 0, target < playback.duration, abs(playback.timelinePosition() - target) > 0.25 {
                playback.go(to: target, user: false)
            }
        }
    }

    // MARK: Sleep timer

    func setSleep(_ value: SleepTimer?) {
        sleep = value
        if case let .minutes(minutes)? = value { sleepDeadline = Date().addingTimeInterval(Double(minutes) * 60) } else { sleepDeadline = nil }
        updateStageClock()
        if let value { live.flash("Sleep timer: " + value.title) }
    }
    private func fireSleep() {
        sleep = nil; sleepDeadline = nil
        pauseAll(); music?.pause()
        updateStageClock()
        live.flash("Sleep timer ended")
    }

    // MARK: Queue

    func advance(_ item: MediaItem, direction: Int, automatic: Bool) {
        guard items[item.id] === item, !replacing.contains(item.id), let app else { return }
        if automatic, sleep == .endOfItem, item.id == fullItem?.id { fireSleep(); return }
        if item.deferredQueue != nil || item.needsAlbumQueue {
            item.queuedAdvance = (direction, automatic); resolveDeferredQueue(item); return
        }
        let (queue, mode, shuffle) = queueContext(for: item)
        guard let index = queuePosition(for: item) else {
            // The current shortcut may have been removed while it was playing.
            if let next = direction >= 0 ? queue.first : queue.last { load(next, into: item, mode: mode, shuffle: shuffle, app: app) }
            else { item.imagePaused = true; if automatic, item.playback != nil { close(item.id) } }
            return
        }
        // A preloaded next item continues without a gap.
        if automatic, direction == 1, let prepared, prepared.window == item.id, mode != .one,
           playlist(of: item) != nil || item.playback?.playNext != false,
           queue.contains(where: { $0.id == prepared.entry.id }) {
            self.prepared = nil
            replace(item, with: prepared.item)
            prepared.item.playback?.play(user: false)
            return
        }
        let full = item.id == fullItem?.id
        // Play Next off: the item plays again when repeating, else stops (a picture never stops).
        if automatic, let playback = item.playback, playlist(of: item) == nil, !playback.playNext {
            if loopsItself(item) { playback.replay() } else { close(item.id) }
            return
        }
        // Pictures never stop: past the end of their queue they start it again.
        let picture = automatic && !full && item.playback != nil
        guard let next = PlaybackNavigator.next(current: index, count: queue.count, direction: direction, automatic: automatic, repeatMode: picture && mode == .off ? .all : mode, shuffle: shuffle, entropy: UInt64.random(in: .min ... .max)) else {
            // Nothing left to play and no repeat: a full-screen player closes (a picture opened
            // full screen closes too).
            if automatic, item.playback != nil, full { close(item.id); return }
            item.imagePaused = true; return
        }
        if next == index { item.playback?.replay(); return }
        load(queue[next], into: item, mode: mode, shuffle: shuffle, app: app)
    }

    /// Plays `entry` from the queue in `item`'s window now.
    func jump(_ item: MediaItem, to entry: ExplorerEntry) {
        guard items[item.id] === item, !replacing.contains(item.id), entry.id != item.file.entry.id, (entry.vaultID != nil) == item.privateMedia, let app else { return }
        let (_, mode, shuffle) = queueContext(for: item)
        load(entry, into: item, mode: mode, shuffle: shuffle, app: app)
    }

    /// A file that took the place of the one in window `id` (an edited recording written out as a
    /// full video) plays on there from `seconds`, as it was set up.
    func reopen(_ id: UUID, with entry: ExplorerEntry, at seconds: Double, playing: Bool) async {
        guard let item = items[id], let app, let file = try? await app.open(entry) else { return }
        guard items[id] === item, !replacing.contains(id) else { await release(file); return }
        var state = item.playback?.stateSnapshot() ?? PreviewWorkspace()
        state.seconds = seconds; state.wasPlaying = playing; state.usingVLC = false
        let queue = item.queue.map { $0.id == item.file.entry.id ? entry : $0 }
        let replacement = MediaItem(id: id, file: file, state: state, vault: vault, queue: queue, playlistID: item.playlistID)
        replacement.viewport = item.viewport
        replace(item, with: replacement)
        activate(replacement, shown: visible(self.state).contains(replacement.id))
    }

    private func load(_ entry: ExplorerEntry, into item: MediaItem, mode: PlaybackRepeat, shuffle: Bool, app: AppModel) {
        dropPrepared()
        let token = generation; replacing.insert(item.id)
        Task { [weak self] in
            guard let self else { return }
            defer { self.replacing.remove(item.id) }
            do {
                let file = try await app.open(entry)
                guard self.generation == token, self.items[item.id] === item else { await self.release(file); return }
                let replacement = MediaItem(id: item.id, file: file, state: self.nextState(after: item.playback, mode: mode, shuffle: shuffle, play: true), vault: self.vault, queue: item.queue, playlistID: item.playlistID)
                self.replace(item, with: replacement)
                self.activate(replacement, shown: self.visible(self.state).contains(replacement.id))
            } catch { if self.generation == token { self.live.flash(error.localizedDescription) } }
        }
    }

    /// Whether `item` plays again from its own start when it ends: repeat one, repeating with Play
    /// Next off, or a picture with nothing else to play. Such items loop without a pause.
    func loopsItself(_ item: MediaItem) -> Bool {
        guard items[item.id] === item, !(sleep == .endOfItem && item.id == fullItem?.id) else { return false }
        let list = playlist(of: item)
        let mode = repeatMode(for: item, list: list)
        if mode == .one { return true }
        let full = item.id == fullItem?.id
        if list == nil, item.playback?.playNext == false { return mode != .off || !full }
        guard !full else { return false }
        return !item.needsAlbumQueue && (item.deferredQueue?.count ?? item.eligibleQueue(album: list != nil).count) <= 1
    }

    private func repeatMode(for item: MediaItem, list: FileAlbum?) -> PlaybackRepeat {
        list.map { $0.mode == .repeatOne ? .one : ($0.mode == .once ? .off : .all) } ?? item.playback?.repeatMode ?? .off
    }

    /// The queue an item plays through, its repeat mode and shuffle.
    func queueContext(for item: MediaItem) -> ([ExplorerEntry], PlaybackRepeat, Bool) {
        let list = app?.playlists.first { $0.id == item.playlistID }
        let mode = repeatMode(for: item, list: list)
        let shuffle = list.map { $0.mode == .shuffle } ?? item.playback?.shuffle ?? false
        let queue = item.eligibleQueue(album: list != nil)
        return (queue, mode, shuffle)
    }

    func queuePosition(for item: MediaItem) -> Int? { item.queuePosition(album: playlist(of: item) != nil) }

    func playlist(of item: MediaItem) -> FileAlbum? { app?.playlists.first { $0.id == item.playlistID } }

    /// Saved playlists changed: windows playing one follow its mode and contents.
    func playlistsChanged(_ lists: [FileAlbum], changed: Set<UUID>? = nil) {
        let active = Set(items.values.compactMap(\.playlistID))
        pendingAlbumQueues.formIntersection(active)
        let relevant = changed.map { active.intersection($0) } ?? active
        guard !relevant.isEmpty else { return }
        pendingAlbumQueues.formUnion(relevant)
        albumQueueTask?.cancel(); albumQueueRevision = UUID()
        dropPrepared()
        let index = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0) })
        var wanted = Set<UUID>()
        let affected = items.values.filter { $0.playlistID.map(pendingAlbumQueues.contains) == true }
        let writable = writableAlbumMembers(for: affected, in: lists.filter { pendingAlbumQueues.contains($0.id) })
        for item in affected {
            guard let id = item.playlistID else { continue }
            // Membership can disappear while the current window stays open. A/B can still
            // be rehearsed in memory, but there is no album entry left on which to pin it.
            if let playback = item.playback {
                let wasWritable = playback.canPersistLoop
                playback.canPersistLoop = writable[item.id] != nil
                if !playback.canPersistLoop { playback.configurePersistentLoop(nil) }
                else if !wasWritable, let ref = writable[item.id] { playback.configurePersistentLoop(index[id]?.style(for: ref)?.alwaysLoop) }
            }
            guard let list = index[id] else { pendingAlbumQueues.remove(id); continue }
            if item.needsGroupSource {
                item.queueRequest = UUID(); item.groupQueueTask?.cancel(); item.groupQueueTask = nil
                item.deferredQueue = nil; item.needsAlbumQueue = true
            } else { wanted.insert(id) }
            if let playback = item.playback {
                playback.repeatMode = list.mode == .repeatOne ? .one : (list.mode == .once ? .off : .all)
                playback.shuffle = list.mode == .shuffle
            }
        }
        pendingAlbumQueues.formIntersection(wanted)
        guard !wanted.isEmpty else { return }
        let revision = albumQueueRevision
        albumQueueTask = Task { [weak self] in
            guard let self, let app = self.app else { return }
            for id in wanted {
                guard !Task.isCancelled, self.albumQueueRevision == revision, let list = index[id] else { return }
                guard let queue = try? await app.playlistEntries(list) else { continue }
                guard !Task.isCancelled, self.albumQueueRevision == revision else { return }
                self.pendingAlbumQueues.remove(id)
                for item in self.items.values where item.playlistID == id && !item.needsGroupSource {
                    item.queueRequest = UUID(); item.groupQueueTask?.cancel(); item.groupQueueTask = nil; item.deferredQueue = nil; item.needsAlbumQueue = false; item.queue = queue
                }
            }
        }
    }

    private func nextState(after playback: PlaybackController?, mode: PlaybackRepeat, shuffle: Bool, play: Bool) -> PreviewWorkspace {
        var state = playback?.stateSnapshot() ?? PreviewWorkspace(); state.seconds = 0; state.wasPlaying = play; state.repeatMode = mode; state.shuffle = shuffle
        // An A–B loop belongs to the file it was set on.
        state.loop = nil
        let muted = state.edits.muted; state.edits = VideoEdits(); state.edits.muted = muted
        return state
    }

    private func replace(_ item: MediaItem, with replacement: MediaItem) {
        replacement.fill = item.fill
        item.stop(); revoke(item.file)
        if let offset = offsets[item.id] { offsets[replacement.id] = offset }
        items[item.id] = replacement
        connect(replacement)
        if !visible(state).contains(item.id) { replacement.resumeWhenShown = replacement.pause() || item.resumeWhenShown }
    }

    /// Opens the next audio item a few seconds before the current one ends, paused at its
    /// start, so the queue continues without a gap. Only one item is ever preloaded.
    private func prepareNextIfNeeded() {
        guard !preparing, prepared == nil, let app,
              let item = items.values.first(where: { $0.kind == .audio && $0.playback?.playing == true }), let playback = item.playback,
              playback.loop?.complete != true, playback.playNext || playlist(of: item) != nil,
              playback.duration > 8, playback.duration - playback.seconds < 6, !(sleep == .endOfItem && item.id == fullItem?.id) else { return }
        let (queue, mode, shuffle) = queueContext(for: item)
        guard mode != .one, let index = queuePosition(for: item),
              let next = PlaybackNavigator.next(current: index, count: queue.count, direction: 1, automatic: true, repeatMode: mode, shuffle: shuffle, entropy: UInt64.random(in: .min ... .max)),
              next != index, queue[next].kind == .audio else { return }
        preparing = true
        let token = generation, queueRevision = albumQueueRevision, entry = queue[next]
        Task { [weak self] in
            guard let self else { return }
            defer { self.preparing = false }
            guard let file = try? await app.open(entry) else { return }
            guard self.generation == token, self.albumQueueRevision == queueRevision, self.items[item.id] === item else { await self.release(file); return }
            let candidate = MediaItem(id: item.id, file: file, state: self.nextState(after: playback, mode: mode, shuffle: shuffle, play: false), vault: self.vault, queue: item.queue, playlistID: item.playlistID)
            candidate.playback?.preparedOnly = true
            self.prepared = (item.id, entry, candidate)
            candidate.start()
        }
    }

    private func dropPrepared() {
        guard let prepared else { return }
        self.prepared = nil
        prepared.item.stop(); revoke(prepared.item.file)
    }

    /// Follows the shape of a window's media: its own size once known, from the video or the photo.
    private func watchShape(_ item: MediaItem) {
        let id = item.id
        let sizes: AnyPublisher<CGSize, Never> = item.playback.map { $0.$videoSize.eraseToAnyPublisher() } ?? item.$imageSize.eraseToAnyPublisher()
        shapeWatches[id] = sizes.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let item, self.items[id] === item else { return }
                self.updateAspect(id, item.aspect)
            }
        }
        updateAspect(id, item.aspect)
    }
    private func updateAspect(_ id: UUID, _ value: Double?) {
        guard let value else { return }
        if let known = aspects[id], abs(known - value) < 0.0005 { return }
        aspects[id] = value
    }

    private func albumSource(_ entry: ExplorerEntry, in album: FileAlbum) -> PlaylistReference? {
        guard let exact = Self.reference(entry) else { return nil }
        var fallback: PlaylistReference?
        for reference in album.entries {
            if reference == exact { return reference }
            if let path = exact.path, reference.path == path, reference.identity == nil { fallback = reference }
        }
        return fallback
    }

    /// Only active windows are indexed. Compute permissions for a whole group in one
    /// pass per relevant album, rather than scanning a 500k-item album per window.
    private func writableAlbumMembers(for windows: [MediaItem], in albums: [FileAlbum]) -> [UUID: PlaylistReference] {
        guard let app else { return [:] }
        let requests = Dictionary(grouping: windows.compactMap { item -> (album: UUID, window: UUID, ref: PlaylistReference)? in
            guard item.playback != nil, item.privateMedia == app.inVault, let album = item.playlistID, let ref = Self.reference(item.file.entry) else { return nil }
            return (album, item.id, ref)
        }, by: { $0.album })
        guard !requests.isEmpty else { return [:] }
        var result: [UUID: PlaylistReference] = [:]
        for album in albums where !album.smart {
            guard let requested = requests[album.id] else { continue }
            let exact = Set(requested.map { $0.ref }), paths = Set(exact.compactMap(\.path))
            var found = Set<PlaylistReference>(), legacy: [String: PlaylistReference] = [:]
            for entry in album.entries {
                if exact.contains(entry) { found.insert(entry); if found.count == exact.count { break } }
                if entry.identity == nil, let path = entry.path, paths.contains(path) { legacy[path] = entry }
            }
            for item in requested {
                result[item.window] = found.contains(item.ref) ? item.ref : item.ref.path.flatMap { legacy[$0] }
            }
        }
        return result
    }

    /// System PiP is asking for its *original* player surface, not any visible
    /// window. Restore/expand in one native transition. Never dismiss a form,
    /// reopen locked media, or substitute a new item in the same window slot.
    private func restoreSystemPicture(_ item: MediaItem, session: FileInteractionSession) -> Bool {
        guard let app, app.fileInteractionSession == session, !item.stopped,
              items[item.id] === item, state.window(item.id) != nil, !covers(item),
              !item.privateMedia || app.inVault, !app.unlockPrompt, !app.restoringWorkspace,
              !live.modalOpen, !app.albumBrowserModal, !app.paletteShown, !app.importingPhotos,
              app.sheet == nil, app.prompt == nil, app.confirmation == nil, app.notice == nil,
              app.playlistCandidate == nil, app.descriptionCandidate == nil, app.thumbnailCandidate == nil else { return false }
        apply { next in
            if let other = next.expanded, other.id != item.id { next.collapse() }
            if next.window(item.id)?.mode.minimized == true { next.restore(item.id) }
            if let mode = next.window(item.id)?.mode, mode != .main && !mode.expanded { next.expand(item.id) }
        }
        guard fullItem === item else { return false }
        live.shelfOpen = false; live.showControls()
        return true
    }

    private func connect(_ item: MediaItem, albumMember: Bool? = nil) {
        item.stageConnected = true
        watchShape(item)
        guard let playback = item.playback else { return }
        if let session = app?.fileInteractionSession {
            playback.restorePictureInterface = { [weak self, weak item] in
                guard let self, let item else { return false }
                return self.restoreSystemPicture(item, session: session)
            }
        }
        playback.setGlobalMute(MediaSession.shared.globalMute)
        if let id = item.playlistID {
            if let albumMember { playback.canPersistLoop = albumMember }
            else if let app, app.inVault == item.privateMedia, let album = app.playlists.first(where: { $0.id == id && !$0.smart }) {
                playback.canPersistLoop = albumSource(item.file.entry, in: album) != nil
            } else { playback.canPersistLoop = false }
        } else { playback.canPersistLoop = !item.file.entry.albumBound }
        if !playback.canPersistLoop { playback.configurePersistentLoop(nil) }
        playback.persistLoop = { [weak self, weak item] value in
            guard let self, let app = self.app, let item, !item.stopped else { return }
            if let id = item.playlistID {
                guard app.inVault == item.privateMedia, let album = app.playlists.first(where: { $0.id == id && !$0.smart }),
                      let source = self.albumSource(item.file.entry, in: album) else { return }
                app.changeAlbum(id) {
                    var style = $0.style(for: source) ?? AlbumShortcutStyle(source: source)
                    style.alwaysLoop = value; $0.setStyle(style)
                }
            } else {
                guard !item.file.entry.albumBound else { return }
                app.updateAnnotation(item.file.entry, patch: .alwaysLoop(value))
            }
            // Queue records are value snapshots. Keep every affected queue
            // current at the instant the user saves or clears a loop, rather
            // than reverting it on the next/previous action before disk refresh.
            for window in self.items.values where window.playlistID == item.playlistID && window.privateMedia == item.privateMedia {
                window.queue = window.queue.map { entry in
                    guard entry.id == item.file.entry.id else { return entry }
                    var next = entry
                    if item.playlistID != nil { next.albumAlwaysLoop = value }
                    else { next.annotation = ItemAnnotationPatch.alwaysLoop(value).applying(to: next.annotation) }
                    return next
                }
                if window !== item, window.file.entry.id == item.file.entry.id { window.playback?.configurePersistentLoop(value) }
            }
            self.dropPrepared()
        }
        playback.loopsItself = { [weak self, weak item] in
            guard let self, let item else { return false }
            return self.loopsItself(item)
        }
        playback.syncLoop()
        playback.ended = { [weak self, weak item] in
            guard let self, let item else { return }
            self.advance(item, direction: 1, automatic: true)
        }
        playback.navigate = { [weak self, weak item] direction in
            guard let self, let item else { return }
            self.advance(item, direction: direction, automatic: false)
        }
        playback.intent = { [weak self, weak item] intent in
            guard let self, let item else { return }
            self.mirror(intent, from: item)
        }
    }

    // MARK: Ticker: slideshows, their music, the sleep timer, sync and preloading

    /// A hidden group has nothing to animate, synchronize, preload or advance.
    /// Stop its one-second wakeups entirely, except for an explicitly armed sleep deadline.
    private func updateStageClock(shown: Set<UUID>? = nil) {
        let active = !items.isEmpty && (sleepDeadline != nil || (shown ?? visible(state)).contains { id in
            guard let item = items[id] else { return false }; return !covers(item)
        })
        guard active else { if ticker != nil { stopTicker() }; return }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                self.tick()
            }
        }
    }
    private func stopTicker() { ticker?.cancel(); ticker = nil; stopMusic() }

    private func tick() {
        if let deadline = sleepDeadline, Date() >= deadline { fireSleep() }
        let shown = visible(state)
        for item in items.values where shown.contains(item.id) && !covers(item) {
            guard item.kind == .image, !item.imagePaused, let list = playlist(of: item) else { continue }
            item.slideElapsed += 1
            if item.slideElapsed >= list.slides { item.slideElapsed = 0; advance(item, direction: 1, automatic: true) }
        }
        updateMusic()
        correctDrift()
        prepareNextIfNeeded()
    }

    /// The slideshow whose playlist music plays: the full-screen one first, then the frontmost.
    private var musicItem: MediaItem? {
        let shown = visible(state)
        let candidates = ([fullItem].compactMap { $0 } + state.windows.reversed().compactMap { items[$0.id] })
        return candidates.first { shown.contains($0.id) && $0.kind == .image && playlist(of: $0)?.music != nil }
    }

    func slideTransition(for item: MediaItem) -> SlideshowTransition { playlist(of: item)?.transition ?? .plain }

    /// Background music while a playlist shows photos: loops, pauses with the photos.
    private func updateMusic() {
        guard let item = musicItem, let list = playlist(of: item), let reference = list.music else { stopMusic(); return }
        let playing = !item.imagePaused && !covers(item)
        if musicFor != reference {
            stopMusic()
            guard playing, let app else { return }
            let request = UUID(), origin = app.fileInteractionSession
            musicFor = reference; musicRequest = request
            Task { [weak self] in
                guard let self else { return }
                // Resolve the stored identity, not just the public pathname. A
                // different file placed at the old path is not this soundtrack.
                guard let entry = await app.pictureGroupEntry(reference), [.audio, .video].contains(entry.kind),
                      self.musicRequest == request, origin == app.fileInteractionSession,
                      let file = try? await app.open(entry) else { return }
                guard self.musicRequest == request, self.musicFor == reference, origin == app.fileInteractionSession else { await self.release(file); return }
                let asset: AVURLAsset
                if let url = file.url { asset = AVURLAsset(url: url) }
                else if let reader = file.reader, let loader = EncryptedAssetLoader(reader: reader, name: entry.name, sourceID: file.id) {
                    self.musicLoader = loader; self.musicReader = reader; asset = loader.asset
                } else { await self.release(file); return }
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player.actionAtItemEnd = .none; player.isMuted = MediaSession.shared.globalMute
                self.musicLoop = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self, weak player] _ in
                    MainActor.assumeIsolated {
                        guard let self, let player, self.music === player, self.musicRequest == request,
                              let shown = self.musicItem, !shown.imagePaused, !self.covers(shown),
                              self.playlist(of: shown)?.music == reference else { return }
                        player.seek(to: .zero); player.play()
                    }
                }
                self.music = player
                self.updateMusic()
            }
        }
        guard let music else { return }
        music.isMuted = MediaSession.shared.globalMute
        if playing {
            if music.timeControlStatus == .paused {
                // Photos alone start no player, so the music claims the audio session itself.
                Task { try? await PlaybackAudioSession.shared.activate(mixing: MediaSession.shared.globalMute) }
                music.play()
            }
        } else if music.timeControlStatus != .paused { music.pause() }
    }

    private func stopMusic() {
        musicRequest = nil
        music?.pause(); music?.replaceCurrentItem(with: nil); music = nil; musicLoader = nil; musicFor = nil
        if let musicLoop { NotificationCenter.default.removeObserver(musicLoop) }; musicLoop = nil
        if let reader = musicReader { reader.revoke(); Task { await vault.release(reader) } }
        musicReader = nil
    }

    private func revoke(_ file: OpenFile) { if let reader = file.reader { reader.revoke(); Task { await vault.release(reader) } } }
    private func release(_ file: OpenFile) async { if let reader = file.reader { await vault.release(reader) } }
}
