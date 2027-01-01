import SwiftUI
import Combine
import FileManagerCore

/// Every file open in a window of its own, media and documents (`StageDocument`): one opened normally (full screen, under the pictures),
/// any number of pictures that float, dock beside the app or wait on the shelf, and at most one
/// picture opened full screen over everything. Decoders and readers live here, independent of
/// SwiftUI layout and rotation; `state` (pure, host-checked) says where each window is.
///
/// One file per topic: `StageDocument` what is not media, `+Windows` moving them about, `+Libraries` changing between the libraries,
/// `+Groups` picture groups, `+Queue` what plays next, `+Wiring` connecting players, `+Linked`
/// playing together, `+Clock` slideshows and the sleep timer, `+Drops` spreads and drops on docks.
/// Members without `private` are shared by these files.
@MainActor final class MediaStage: ObservableObject {
    @Published var state = StageState() { didSet { noteFront() } }
    @Published var items: [UUID: MediaItem] = [:]
    @Published var documents: [UUID: StageDocument] = [:] { didSet { noteFront() } }
    /// A closing animation may hold a private decoded picture/movie briefly.
    /// Keep it reachable until teardown, including a lock during the fade.
    private var retiring: [ObjectIdentifier: MediaItem] = [:]
    @Published var sleep: SleepTimer?
    /// A queued replacement may reuse its window UUID. Never attach the old timer
    /// to that different item or keep private media/readers alive for the timer.
    struct SleepTarget { weak var item: MediaItem? }
    var sleepTargets: [SleepTarget] = []
    weak var sleepEndItem: MediaItem?
    @Published var sleepDeadline: Date?
    /// Windows that play, pause, seek and change speed together, keeping their offsets.
    @Published var synced: Set<UUID> = []
    /// Width ÷ height of every window's media, for the layout. Published when a size becomes known
    /// (the next item of a queue may have another shape), so the window takes the new shape at once.
    @Published private(set) var aspects: [UUID: Double] = [:]
    /// The app shows through while the full-screen player is pulled down.
    @Published var revealing = false
    let live = StageLive()
    let preview = StagePreview()
    private(set) weak var app: AppModel?
    let vault: VaultStore

    enum Cover { case privateMedia, everything }
    var cover: Cover?
    /// The other library's windows while this one is open: off the stage and paused.
    var away: (windows: [StageWindow], items: [UUID: MediaItem], documents: [UUID: StageDocument])?
    private var shapeWatches: [UUID: AnyCancellable] = [:]
    private var layoutCache = StageLayoutCache()
    /// The stage's size and the part free of the system's bars, as measured last.
    var space: (full: StageRect, safe: StageRect)?
    /// A screen closes for a picture that takes its place: `snap` says where everything goes.
    var arranging = false

    // Queue
    var replacing: Set<UUID> = []
    var prepared: (window: UUID, entry: ExplorerEntry, item: MediaItem)?
    var preparing = false
    /// Readers being acquired for a queued/reopened item. Retiring just that source invalidates
    /// the suspended open without canceling unrelated windows or retaining their readers.
    var queueReads: [UUID: ExplorerEntry] = [:]
    func beginQueueRead(_ entry: ExplorerEntry) -> UUID { let ticket = UUID(); queueReads[ticket] = entry; return ticket }
    /// What each window goes on to by itself, chosen once (see `upcoming`).
    var plans: [UUID: Plan] = [:]
    /// What played before in a shuffled window, for Previous.
    var history: [UUID: [ExplorerEntry]] = [:]
    var albumQueueRevision = UUID()
    var pendingAlbumQueues = Set<UUID>()
    var albumQueueTask: Task<Void, Never>?
    /// Queues being brought to the new places of their files.
    var following: Task<Void, Never>?

    // Linked windows, the clock and the sleep timer
    var offsets: [UUID: Double] = [:]
    var ticker: Task<Void, Never>?
    var sleepTask: Task<Void, Never>?
    /// Something wakes the app from time to time.
    var maintenanceClockActive: Bool { ticker != nil || sleepTask != nil }
    let music: SlideshowMusic

    // Spreads and drops
    var spreads: [UUID: Spread] = [:]
    var dropLeaving: Task<Void, Never>?
    /// Dropped: the room is kept for the window on its way, whatever the other dock views say.
    var dropHeld = false
    /// Where a file being dragged would go now.
    var dropPlan: SnapPlan?
    var dropWaiting: Task<Void, Never>?
    /// The view the dragged file is over; nil for the list of files.
    var dropOver: ObjectIdentifier?

    init(app: AppModel) {
        self.app = app; vault = app.vault; music = SlideshowMusic(app: app)
        live.canHide = { [weak self] in
            guard let item = self?.fullItem else { return false }
            // Music has no picture its controls could be in the way of; a single still photo
            // isn't playing either. Both can still be hidden or revealed with a deliberate tap.
            return item.kind != .audio && item.pausable && item.running
        }
        // A thrown picture at rest: the stage takes its place (where it already shows, so nothing moves).
        live.landed = { [weak self] id, frame in
            guard let self, self.state.window(id)?.mode.floating == true else { return }
            withAnimation(nil) { self.apply(animated: false) { $0.float(id, frame: frame) } }
        }
    }

    func layout(_ state: StageState, full: StageRect, safe: StageRect, preview: Bool = false) -> StageLayout {
        // Only a dock between the two screens asks how they share the room.
        let shown = preview ? self.preview.screens : nil
        let split = state.docked(.middle).isEmpty ? nil : (shown == nil ? standing : shown?.split).map { split in
            var split = ScreenSplit(leading: split.leading, share: split.share)
            if preview, let held = self.preview.held {
                let room = StageLayout.make(state, bounds: full, safe: safe, minimum: 140).room(in: safe)
                split.setShare(split.holding(held.screen, at: held.width, in: room), in: room)
            }
            return split
        }
        return layoutCache.layout(state, bounds: full, safe: safe, aspects: aspects, minimum: 140, split: split, preview: preview)
    }

    static func supported(_ entry: ExplorerEntry) -> Bool { [.video, .audio, .image].contains(entry.kind) }

    /// The item drawn full screen on top: a picture opened full screen, else the main one.
    var fullItem: MediaItem? { (state.expanded ?? state.main).flatMap { items[$0.id] } }
    var isEmpty: Bool { items.isEmpty }
    func item(_ id: UUID) -> MediaItem? { items[id] }
    /// Windows with sound or a moving picture.
    var playerCount: Int { items.values.reduce(0) { $0 + ($1.playback == nil ? 0 : 1) } }

    // MARK: Opening and closing

    /// Shows `file` full screen (or as a picture). The stage owns the file's reader from here on.
    /// `id` names the window (a spread of two fingers follows it from before it opens); `plan` says
    /// where a picture goes at once.
    @discardableResult
    func open(_ file: OpenFile, queue: [ExplorerEntry] = [], playlist: UUID? = nil, state playbackState: PreviewWorkspace = .fresh, asPicture: Bool = false,
              plan: SnapPlan? = nil, id: UUID? = nil) -> Bool {
        guard Self.supported(file), let app, id.map({ items[$0] == nil }) ?? true else { revoke(file); return false }
        if file.kind != .image { MediaSession.shared.playAsked() }
        var frame: StageRect?, following: CGRect?
        if let id, let spread = spreads[id] {
            // Fingers closed again before the file opened: it never shows.
            if spread.ended == .close { spreads[id] = nil; revoke(file); return false }
            frame = spread.place
            if spread.ended == nil { following = spread.frame } else { spreads[id] = nil }
        }
        var playbackState = playbackState
        // A picture opened beside audible media starts quiet; its speaker button gives it sound.
        if asPicture, app.center.openWindows.contains(where: { $0.stage.heard }) { playbackState.edits.muted = true }
        // A player opened in this window takes the sound from the other windows; their speaker buttons give it back.
        else if !asPicture, file.kind != .image { for window in app.center.openWindows where window !== app { window.stage.quiet() } }
        let item = MediaItem(id: id ?? UUID(), file: file, state: playbackState, vault: vault, queue: queue.isEmpty ? [file.entry] : queue, playlistID: playlist)
        if !asPicture {
            // It grows out of what was tapped; a document that opens next must not.
            item.origin = app.openedFrom; app.openedFrom = nil
        }
        items[item.id] = item
        if asPicture {
            if let plan { snap(item.id, plan) { $0.openPicture(item.id, frame: frame) } } else { apply { $0.openPicture(item.id, frame: frame) } }
            if let following { live.drag = StageLive.Drag(id: item.id, frame: following) }
            // A file dropped on a dock has taken the place its preview showed.
            if plan != nil { clearDrop() }
        } else {
            var replaced: UUID?
            apply { shelveDocument(in: &$0); replaced = $0.openMain(item.id) }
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
        guard let item = items[id] else { closeDocument(id); return }
        // A live preview from a gesture on this window would outlive it.
        if preview.state?.window(id) != nil { preview.clear() }
        if live.closingPicture == id { live.closingPicture = nil }
        apply { $0.close(id) }
        items[id] = nil
        if gracefully {
            item.pause(); item.resumeWhenShown = false
            let key = ObjectIdentifier(item)
            retiring[key] = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak item] in
                MainActor.assumeIsolated {
                    guard let item else { return }
                    if let self { self.finishRetiring(key) } else { item.stop() }
                }
            }
        } else { teardown(item) }
        if items.isEmpty {
            stopTicker(); live.shelfOpen = false; revealing = false
            // What is opened after everything was closed is not what the timer was set for.
            if away == nil, sleep != nil { setSleep(nil) }
        }
    }

    private func finishRetiring(_ key: ObjectIdentifier) {
        guard let item = retiring.removeValue(forKey: key) else { return }
        teardown(item)
    }
    func finishRetiring(where matches: (ExplorerEntry) -> Bool = { _ in true }) {
        let keys = retiring.compactMap { matches($0.value.file.entry) ? $0.key : nil }
        for key in keys { finishRetiring(key) }
    }

    /// Something plays with sound.
    var heard: Bool { items.values.contains { $0.playback?.playing == true && $0.playback?.audible == true } }
    func quiet() { for item in items.values where item.playback?.playing == true { item.playback?.mute() } }

    func closeAll() {
        spreads = [:]
        for id in Array(items.keys) + Array(documents.keys) { close(id, gracefully: false) }
        if let away { self.away = nil; away.items.values.forEach(teardown) }
        finishRetiring()
    }

    /// Only data a real open/preparing window can already read; no inventory scan to find
    /// deep descendants of a private folder that has just been retired.
    var openPrivateSourceIDs: Set<UUID> {
        var ids = Set(items.values.compactMap { $0.file.entry.vaultID })
        if let away { ids.formUnion(away.items.values.compactMap { $0.file.entry.vaultID }) }
        ids.formUnion(everyDocument.compactMap { $0.file.entry.vaultID })
        ids.formUnion(retiring.values.compactMap { $0.file.entry.vaultID })
        if let id = prepared?.entry.vaultID { ids.insert(id) }
        ids.formUnion(queueReads.values.compactMap(\.vaultID))
        return ids
    }

    /// Retire active, parked and preloaded readers of media. A parked public window must not open
    /// its old file again when returning from the private library. Match the source, not the
    /// window UUID or album display name.
    func close(matching retired: (ExplorerEntry) -> Bool) {
        for (ticket, entry) in queueReads where retired(entry) { queueReads.removeValue(forKey: ticket) }
        if let prepared, retired(prepared.entry) { dropPrepared() }
        for item in Array(items.values) where retired(item.file.entry) { close(item.id, gracefully: false) }
        finishRetiring(where: retired)
        guard var parked = away else { return }
        let removed = parked.items.values.filter { retired($0.file.entry) }
        guard !removed.isEmpty else { return }
        let gone = Set(removed.map(\.id))
        for id in gone { parked.items.removeValue(forKey: id) }
        parked.windows.removeAll { gone.contains($0.id) }
        away = parked
        for item in removed { teardown(item) }
    }

    func teardown(_ item: MediaItem) {
        if sleepEndItem === item { setSleep(nil) }
        if prepared?.window == item.id, items[item.id] == nil || items[item.id] === item { dropPrepared() }
        if items[item.id] == nil {
            synced.remove(item.id); offsets[item.id] = nil; replacing.remove(item.id)
            plans[item.id] = nil; history[item.id] = nil; shapeWatches[item.id] = nil; aspects[item.id] = nil
        }
        item.stop(); revoke(item.file)
        if musicItem == nil { music.stop() }
    }

    /// Another file takes the place of the one in a window.
    func replace(_ item: MediaItem, with replacement: MediaItem) {
        if sleepEndItem === item { setSleep(nil) }
        replacement.fill = item.fill
        item.stop(); revoke(item.file)
        plans[item.id] = nil
        items[item.id] = replacement
        connect(replacement)
        if !visible(state).contains(item.id) { replacement.resumeWhenShown = replacement.pause() || item.resumeWhenShown }
    }

    func revoke(_ file: OpenFile) { if let reader = file.reader { reader.revoke(); Task { await vault.release(reader) } } }
    func release(_ file: OpenFile) async { if let reader = file.reader { await vault.release(reader) } }

    // MARK: What shows

    /// Runs a change of the stage and pauses what it hides, resuming what comes back.
    func apply(animated: Bool = true, _ change: (inout StageState) -> Void) {
        let before = visible(state)
        var next = state
        change(&next)
        guard next != state else { return }
        let after = visible(next)
        if animated { Design.Motion.run { state = next } } else { state = next }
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
        fullItem?.sharpen()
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
    func activate(_ item: MediaItem, shown: Bool) {
        guard item.stageConnected else { return }
        if covers(item) { item.playback?.setCovered(true); return }
        // Uncovering a suspended decoder can itself start playback. Hidden
        // items stay suspended until their own window actually reappears.
        guard shown else { return }
        if item.needsGroupSource { openDeferredSource(item); return }
        resolveDeferredQueue(item)
        item.playback?.setCovered(false)
        if item.id == fullItem?.id { item.sharpen() }
        item.start()
        if item.resumeWhenShown { item.resumeWhenShown = false; item.resume() }
    }

    func visible(_ state: StageState) -> Set<UUID> {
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
        if value { music.pause() }
        updateStageClock(shown: shown)
    }
    func covers(_ item: MediaItem) -> Bool {
        switch cover { case nil: return false; case .everything?: return true; case .privateMedia?: return item.privateMedia }
    }
    func enteredBackground() { items.values.forEach { $0.playback?.enteredBackground() } }

    // MARK: Shapes

    /// Follows the shape of a window's media: its own size once known, from the video or the photo.
    func watchShape(_ item: MediaItem) {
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
}
