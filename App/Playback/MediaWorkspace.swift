import SwiftUI
import AVFoundation
import FileManagerCore

struct MediaPaneSnapshot: Codable {
    var id: UUID
    var source: UUID
    var playback: PreviewWorkspace
    var viewport: MediaViewport
    var overlay: MediaOverlay
    var imagePaused: Bool
}
struct MediaWorkspaceSnapshot: Codable {
    var panes: [MediaPaneSnapshot]
    var selected: UUID
    var arrangement: MediaArrangement
    var browserVisible: Bool
    var browserShare: Double
    var playlistID: UUID? = nil
    var linked: Bool? = nil
}

@MainActor final class MediaPane: ObservableObject, Identifiable {
    let id: UUID
    let file: OpenFile
    let playback: PlaybackController?
    let ownsReader: Bool
    @Published var viewport = MediaViewport()
    @Published var overlay = MediaOverlay()
    @Published var imagePaused = false
    /// Aspect fill instead of fit.
    @Published var fill = false
    @Published private(set) var image: UIImage?
    @Published private(set) var gif: Data?
    @Published private(set) var imageSize = CGSize.zero
    @Published private(set) var error: String?
    private var task: Task<Void, Never>?
    private var stopped = false
    init(file: OpenFile, state: PreviewWorkspace, vault: VaultStore, ownsReader: Bool, saved: MediaPaneSnapshot? = nil) {
        id = saved?.id ?? UUID(); self.file = file; self.ownsReader = ownsReader
        playback = [.video, .audio].contains(file.entry.kind) ? PlaybackController(file: file, state: state, vault: vault) : nil
        if let saved { viewport = saved.viewport.bounded; overlay = saved.overlay.bounded; imagePaused = saved.imagePaused }
    }
    func start() {
        guard task == nil, !stopped else { return }
        task = Task { [weak self] in
            guard let self else { return }
            if let playback { await playback.start(); return }
            do {
                let data = try await BackgroundWork.run { [file] in try file.data(limit: DeviceBudget.imageBytes) }
                try Task.checkCancellation(); guard !stopped else { return }
                let animated = (file.entry.name as NSString).pathExtension.lowercased() == "gif"
                let decoded = await ThumbnailWorker.shared.image(data: data, dimension: animated ? 2048 : 4096)
                try Task.checkCancellation(); guard !stopped else { return }
                guard let decoded else { throw FMError.invalidData }
                imageSize = decoded.size
                if animated { gif = data } else { image = decoded }
            } catch is CancellationError {} catch { if !stopped { self.error = error.localizedDescription } }
        }
    }
    func stop() {
        guard !stopped else { return }; stopped = true
        task?.cancel(); task = nil; playback?.stop(); image = nil; gif = nil
    }
    func snapshot() -> MediaPaneSnapshot? {
        guard let source = file.entry.vaultID else { return nil }
        return MediaPaneSnapshot(id: id, source: source, playback: playback?.stateSnapshot() ?? PreviewWorkspace(), viewport: viewport.bounded, overlay: overlay.bounded, imagePaused: imagePaused)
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

/// Owns decoders and leases independently of SwiftUI layout and orientation.
@MainActor final class MediaWorkspaceController: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var panes: [MediaPane]
    @Published var selectedID: UUID
    @Published var arrangement = MediaArrangement.adaptive
    @Published var browserVisible = false
    @Published var browserShare = 0.5
    @Published private(set) var covered = false
    @Published private(set) var adding = false
    @Published private(set) var restoring = false
    @Published private(set) var library: [ExplorerEntry] = []
    @Published private(set) var libraryRevision = UUID()
    @Published private(set) var loadingLibrary = false
    @Published var error: String?
    /// Linked panes play, pause, seek and change speed together, keeping their offsets.
    @Published private(set) var linked = false
    /// Full screen: no navigation bar, controls float over the media and hide by themselves.
    @Published var immersive = false { didSet { if immersive != oldValue { showControls() } } }
    @Published private(set) var controlsVisible = true
    @Published private(set) var sleep: SleepTimer?
    @Published private(set) var sleepDeadline: Date?
    /// A short message over the stage ("Sleep timer ended", "Panes linked").
    @Published var banner: String?
    /// A sheet from the controls is open (editor, clip editor): plain-key shortcuts pause.
    @Published var modalOpen = false
    private weak var app: AppModel?
    private let vault: VaultStore
    private var saved: MediaWorkspaceSnapshot?
    private var started = false
    private(set) var closed = false
    private var replacing: Set<UUID> = []
    private var generation = UUID()
    private var ticker: Task<Void, Never>?
    private var slideElapsed: [UUID: Double] = [:]
    private var offsets: [UUID: Double] = [:]
    private var hideTask: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?
    private var music: AVPlayer?
    private var musicLoader: EncryptedAssetLoader?
    private var musicReader: CryptoReader?
    private var musicFor: PlaylistReference?
    private var musicLoop: NSObjectProtocol?
    private var prepared: (source: UUID, entry: ExplorerEntry, pane: MediaPane)?
    private var preparing = false
    let privateMode: Bool
    var selected: MediaPane? { panes.first { $0.id == selectedID } ?? panes.first }
    var canAdd: Bool { panes.count < MediaGeometry.paneLimit && !adding && !restoring && !closed }
    init(app: AppModel, file: OpenFile, state: PreviewWorkspace, saved: MediaWorkspaceSnapshot? = nil) {
        self.app = app; vault = app.vault; privateMode = file.entry.vaultID != nil
        let validSaved: MediaWorkspaceSnapshot? = saved.flatMap { snapshot in
            (1...MediaGeometry.paneLimit).contains(snapshot.panes.count) && Set(snapshot.panes.map(\.id)).count == snapshot.panes.count && snapshot.panes.first?.source == file.entry.vaultID ? snapshot : nil
        }
        self.saved = validSaved
        let firstSaved = validSaved?.panes.first
        let pane = MediaPane(file: file, state: firstSaved?.playback ?? state, vault: app.vault, ownsReader: true, saved: firstSaved)
        panes = [pane]; selectedID = pane.id
        if let saved = validSaved {
            arrangement = saved.arrangement; browserVisible = saved.browserVisible
            browserShare = MediaGeometry.bound(saved.browserShare, 0.3...0.7, fallback: 0.5)
            app.activePlaylistID = saved.playlistID
        }
        covered = app.obscured
        connect(pane)
    }

    // MARK: Lifecycle

    func start() async {
        guard !started, !closed else { return }; started = true
        if let saved {
            restoring = true
            // Retain the complete checkpoint if a second lock interrupts restoration.
            defer { restoring = false; self.saved = nil }
            for state in saved.panes.dropFirst() {
                guard !closed, let app else { return }
                do {
                    let item = try await vault.item(state.source)
                    let file = try await app.open(AppModel.entry(item))
                    guard !closed, !Task.isCancelled else { await release(file); return }
                    guard Self.supported(file.entry) else { await release(file); continue }
                    let pane = MediaPane(file: file, state: state.playback, vault: vault, ownsReader: true, saved: state)
                    panes.append(pane); connect(pane)
                } catch { if !closed { self.error = "Some media could not be resumed. The remaining panes are available." } }
            }
            if panes.contains(where: { $0.id == saved.selected }) { selectedID = saved.selected }
            if saved.linked == true, panes.count > 1 { setLinked(true) }
        }
        guard !closed, !Task.isCancelled else { return }
        for pane in panes { pane.playback?.setCovered(covered); pane.start() }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !self.closed else { return }
                self.tick()
            }
        }
    }

    func stop() {
        guard !closed else { return }; closed = true; generation = UUID(); saved = nil
        ticker?.cancel(); ticker = nil; slideElapsed = [:]; hideTask?.cancel(); bannerTask?.cancel()
        stopMusic(); dropPrepared()
        for pane in panes { pane.stop(); if pane.ownsReader { revoke(pane.file) } }
        panes = []; library = []; error = nil; loadingLibrary = false; adding = false; sleep = nil; sleepDeadline = nil
    }

    /// Once a second: slideshow, slideshow music, sleep timer, linked drift and preloading.
    private func tick() {
        guard !covered else { return }
        slideshowTick()
        if let deadline = sleepDeadline, Date() >= deadline { fireSleep() }
        if linked { correctDrift() }
        prepareNextIfNeeded()
    }

    static func supported(_ entry: ExplorerEntry) -> Bool { [.video, .audio, .image].contains(entry.kind) }

    // MARK: Library and panes

    func loadLibrary() async {
        guard !closed, !loadingLibrary, let app else { return }; loadingLibrary = true
        let token = generation
        defer { if token == generation { loadingLibrary = false } }
        do {
            let entries: [ExplorerEntry]
            if privateMode {
                let items = try await vault.allFiles()
                entries = items.filter { [.video, .audio, .image].contains($0.kind) }.map { AppModel.entry($0) }
            } else {
                let items = try await app.publicStore.allFiles()
                entries = items.filter { [.video, .audio, .image].contains($0.kind) }.map { AppModel.entry($0) }
            }
            let loaded = try await BackgroundWork.run { entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
            try Task.checkCancellation(); guard !closed, token == generation else { return }; library = loaded; libraryRevision = UUID()
        } catch is CancellationError {} catch { if !closed, token == generation { self.error = error.localizedDescription } }
    }
    func add(_ entry: ExplorerEntry) async {
        guard canAdd, Self.supported(entry), (entry.vaultID != nil) == privateMode, let app else { return }
        adding = true; let token = generation
        defer { if token == generation { adding = false } }
        do {
            let file = try await app.open(entry)
            guard !closed, token == generation, !Task.isCancelled, panes.count < MediaGeometry.paneLimit else { await release(file); return }
            var state = PreviewWorkspace(); state.edits.muted = true
            let pane = MediaPane(file: file, state: state, vault: vault, ownsReader: true)
            pane.overlay.y = panes.count == 1 ? 1 : 0
            panes.append(pane); selectedID = pane.id; connect(pane); pane.playback?.setCovered(covered); pane.start()
            if linked { offsets[pane.id] = 0 }
        } catch { if !closed, token == generation { self.error = error.localizedDescription } }
    }
    func remove(_ pane: MediaPane) {
        guard !closed, panes.count > 1, panes.contains(where: { $0 === pane }) else { return }
        pane.stop(); if pane.ownsReader { revoke(pane.file) }; panes.removeAll { $0.id == pane.id }
        offsets[pane.id] = nil
        if selectedID == pane.id { selectedID = panes[0].id }
        if panes.count < 2 { linked = false }
    }
    func makeBackground(_ pane: MediaPane) {
        guard !closed, let index = panes.firstIndex(where: { $0.id == pane.id }), index != 0 else { return }
        panes.swapAt(0, index)
    }
    func listen(to pane: MediaPane) {
        for item in panes { if let playback = item.playback { playback.edits.muted = item.id != pane.id; playback.applyEdits() } }
    }
    func setGlobalMute(_ value: Bool) { MediaSession.shared.globalMute = value }
    func playAll() { guard !closed, !covered else { return }; panes.forEach { $0.playback?.play(user: false); $0.imagePaused = false } }
    func pauseAll() { panes.forEach { $0.playback?.pause(user: false); $0.imagePaused = true } }
    func setCovered(_ value: Bool) {
        covered = value; panes.forEach { $0.playback?.setCovered(value) }
        if value { music?.pause() }
    }
    func enteredBackground() { panes.forEach { $0.playback?.enteredBackground() } }

    func snapshot() -> MediaWorkspaceSnapshot? {
        guard !closed, privateMode else { return nil }
        if let saved { return saved }
        let states = panes.compactMap { $0.snapshot() }
        guard states.count == panes.count else { return nil }
        return MediaWorkspaceSnapshot(panes: states, selected: selectedID, arrangement: arrangement, browserVisible: browserVisible,
                                      browserShare: MediaGeometry.bound(browserShare, 0.3...0.7, fallback: 0.5), playlistID: app?.activePlaylistID, linked: linked)
    }

    // MARK: Controls visibility

    /// Shows the controls; in full screen they hide again after three seconds of playback.
    func showControls() {
        controlsVisible = true
        hideTask?.cancel()
        guard immersive else { return }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.immersive else { return }
            if self.selected?.playback?.playing == true || self.selected?.playback == nil && self.selected?.imagePaused == false { withAnimation(.easeOut(duration: 0.25)) { self.controlsVisible = false } }
        }
    }
    func toggleControls() {
        if controlsVisible && immersive { hideTask?.cancel(); withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false } } else { showControls() }
    }

    func flash(_ text: String) {
        banner = text
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in try? await Task.sleep(for: .seconds(2.5)); if !Task.isCancelled { self?.banner = nil } }
    }

    // MARK: Linked playback

    func setLinked(_ value: Bool) {
        guard !closed else { return }
        linked = value && panes.filter({ $0.playback != nil }).count > 1
        offsets = [:]
        guard linked, let reference = selected?.playback else { return }
        for pane in panes { if let playback = pane.playback { offsets[pane.id] = playback.seconds - reference.seconds } }
        flash("Panes linked: play, pause, seek and speed move together")
    }

    private func mirror(_ intent: PlaybackIntent, from source: MediaPane) {
        guard linked, !closed, let base = offsets[source.id] else { return }
        for pane in panes where pane !== source {
            guard let playback = pane.playback, let offset = offsets[pane.id] else { continue }
            switch intent {
            case .play: playback.play(user: false)
            case .pause: playback.pause(user: false)
            case let .seek(time): playback.go(to: time - base + offset, user: false)
            case let .rate(rate): playback.setRate(rate, user: false)
            case let .step(direction): playback.step(direction, user: false)
            }
        }
    }

    private func correctDrift() {
        guard let reference = selected, let source = reference.playback, source.playing, !source.scrubbing, let base = offsets[reference.id] else { return }
        for pane in panes where pane !== reference {
            guard let playback = pane.playback, playback.playing, !playback.scrubbing, let offset = offsets[pane.id], playback.duration > 0 else { continue }
            let target = source.seconds - base + offset
            if target >= 0, target <= playback.duration, abs(playback.seconds - target) > 0.25 { playback.go(to: target, user: false) }
        }
    }

    // MARK: Sleep timer

    func setSleep(_ value: SleepTimer?) {
        sleep = value
        if case let .minutes(minutes)? = value { sleepDeadline = Date().addingTimeInterval(Double(minutes) * 60) } else { sleepDeadline = nil }
        if let value { flash("Sleep timer: " + value.title) }
    }
    private func fireSleep() {
        sleep = nil; sleepDeadline = nil
        pauseAll(); music?.pause()
        flash("Sleep timer ended")
    }

    // MARK: Queue

    func advance(_ pane: MediaPane, direction: Int, automatic: Bool) {
        guard !closed, !replacing.contains(pane.id), let app else { return }
        if automatic, sleep == .endOfItem { fireSleep(); return }
        let playback = pane.playback
        let (queue, mode, shuffle) = queueContext(for: pane)
        guard let index = queue.firstIndex(where: { $0.id == pane.file.entry.id }) else { pane.imagePaused = true; return }
        // A preloaded next item continues without a gap.
        if automatic, direction == 1, let prepared, prepared.source == pane.id, mode != .one,
           let slot = panes.firstIndex(where: { $0 === pane }) {
            self.prepared = nil
            swap(pane, with: prepared.pane, at: slot)
            prepared.pane.playback?.play(user: false)
            return
        }
        guard let next = PlaybackNavigator.next(current: index, count: queue.count, direction: direction, automatic: automatic, repeatMode: mode, shuffle: shuffle, entropy: UInt64.random(in: .min ... .max)) else { pane.imagePaused = true; return }
        if next == index { playback?.replay(); return }
        dropPrepared()
        let token = generation; replacing.insert(pane.id)
        Task { [weak self] in
            guard let self else { return }
            defer { replacing.remove(pane.id) }
            do {
                let file = try await app.open(queue[next])
                guard !closed, generation == token, let slot = panes.firstIndex(where: { $0 === pane }) else { await release(file); return }
                let replacement = MediaPane(file: file, state: nextState(after: playback, mode: mode, shuffle: shuffle, play: true), vault: vault, ownsReader: true)
                swap(pane, with: replacement, at: slot)
                replacement.playback?.setCovered(covered); replacement.start()
            } catch { if !closed, generation == token { self.error = error.localizedDescription } }
        }
    }

    /// The queue a pane plays through, for the Up Next list.
    func queue(for pane: MediaPane) -> [ExplorerEntry] { queueContext(for: pane).0 }

    /// Plays `entry` from the queue in `pane` now.
    func jump(_ pane: MediaPane, to entry: ExplorerEntry) {
        guard !closed, !replacing.contains(pane.id), entry.id != pane.file.entry.id, let app, (entry.vaultID != nil) == privateMode else { return }
        let playback = pane.playback, (_, mode, shuffle) = queueContext(for: pane)
        dropPrepared()
        let token = generation; replacing.insert(pane.id)
        Task { [weak self] in
            guard let self else { return }
            defer { replacing.remove(pane.id) }
            do {
                let file = try await app.open(entry)
                guard !closed, generation == token, let slot = panes.firstIndex(where: { $0 === pane }) else { await release(file); return }
                let replacement = MediaPane(file: file, state: nextState(after: playback, mode: mode, shuffle: shuffle, play: true), vault: vault, ownsReader: true)
                swap(pane, with: replacement, at: slot)
                replacement.playback?.setCovered(covered); replacement.start()
            } catch { if !closed, generation == token { self.error = error.localizedDescription } }
        }
    }

    private func queueContext(for pane: MediaPane) -> ([ExplorerEntry], PlaybackRepeat, Bool) {
        guard let app else { return ([], .off, false) }
        let list = app.playlists.first { $0.id == app.activePlaylistID }
        let mode: PlaybackRepeat = list.map { $0.mode == .repeatOne ? .one : ($0.mode == .once ? .off : .all) } ?? pane.playback?.repeatMode ?? .off
        let shuffle = list.map { $0.mode == .shuffle } ?? pane.playback?.shuffle ?? false
        let queue = (list == nil ? (app.playbackQueue.isEmpty ? library : app.playbackQueue) : app.playbackQueue)
            .filter { (list != nil || $0.kind == pane.file.entry.kind) && ($0.vaultID != nil) == privateMode }
        return (queue, mode, shuffle)
    }

    private func nextState(after playback: PlaybackController?, mode: PlaybackRepeat, shuffle: Bool, play: Bool) -> PreviewWorkspace {
        var state = playback?.stateSnapshot() ?? PreviewWorkspace(); state.seconds = 0; state.wasPlaying = play; state.repeatMode = mode; state.shuffle = shuffle
        let muted = state.edits.muted; state.edits = VideoEdits(); state.edits.muted = muted
        return state
    }

    private func swap(_ pane: MediaPane, with replacement: MediaPane, at slot: Int) {
        replacement.overlay = pane.overlay; replacement.fill = pane.fill
        pane.stop(); if pane.ownsReader { revoke(pane.file) }
        slideElapsed[pane.id] = nil
        if let offset = offsets.removeValue(forKey: pane.id) { offsets[replacement.id] = offset }
        panes[slot] = replacement; if selectedID == pane.id { selectedID = replacement.id }
        connect(replacement)
    }

    /// Opens the next audio item a few seconds before the current one ends, paused at its
    /// start, so the queue continues without a gap. Only one item is ever preloaded.
    private func prepareNextIfNeeded() {
        guard !preparing, prepared == nil, panes.count == 1, let pane = panes.first, let playback = pane.playback, playback.playing,
              pane.file.entry.kind == .audio, playback.duration > 8, playback.duration - playback.seconds < 6, sleep != .endOfItem, let app else { return }
        let (queue, mode, shuffle) = queueContext(for: pane)
        guard mode != .one, let index = queue.firstIndex(where: { $0.id == pane.file.entry.id }),
              let next = PlaybackNavigator.next(current: index, count: queue.count, direction: 1, automatic: true, repeatMode: mode, shuffle: shuffle, entropy: UInt64.random(in: .min ... .max)),
              next != index, queue[next].kind == .audio else { return }
        preparing = true
        let token = generation, entry = queue[next]
        Task { [weak self] in
            guard let self else { return }
            defer { self.preparing = false }
            guard let file = try? await app.open(entry) else { return }
            guard !closed, generation == token, panes.first === pane else { await release(file); return }
            let candidate = MediaPane(file: file, state: nextState(after: playback, mode: mode, shuffle: shuffle, play: false), vault: vault, ownsReader: true)
            candidate.playback?.preparedOnly = true
            prepared = (pane.id, entry, candidate)
            candidate.start()
        }
    }

    private func dropPrepared() {
        guard let prepared else { return }
        self.prepared = nil
        prepared.pane.stop(); if prepared.pane.ownsReader { revoke(prepared.pane.file) }
    }

    private func connect(_ pane: MediaPane) {
        guard let playback = pane.playback else { return }
        playback.setGlobalMute(MediaSession.shared.globalMute)
        playback.ended = { [weak self, weak pane, weak playback] in
            guard let self, let pane, let playback, !self.closed else { return }
            if self.panes.count == 1 || self.app?.activePlaylistID != nil { self.advance(pane, direction: 1, automatic: true) }
            else if playback.repeatMode == .one { playback.replay() }
        }
        playback.navigate = { [weak self, weak pane] direction in
            guard let self, let pane else { return }
            self.advance(pane, direction: direction, automatic: false)
        }
        playback.intent = { [weak self, weak pane] intent in
            guard let self, let pane else { return }
            self.mirror(intent, from: pane)
        }
    }

    // MARK: Slideshow

    private func slideshowTick() {
        guard let app, let id = app.activePlaylistID, let list = app.playlists.first(where: { $0.id == id }), let pane = selected else { stopMusic(); return }
        let showingPhotos = pane.file.entry.kind == .image && !pane.imagePaused
        updateMusic(list.music, playing: showingPhotos)
        guard showingPhotos else { return }
        slideElapsed[pane.id, default: 0] += 1
        if slideElapsed[pane.id, default: 0] >= list.slides { slideElapsed[pane.id] = 0; advance(pane, direction: 1, automatic: true) }
    }

    var slideTransition: SlideshowTransition {
        guard let app, let id = app.activePlaylistID else { return .plain }
        return app.playlists.first { $0.id == id }?.transition ?? .plain
    }

    /// Background music while a playlist shows photos: loops, pauses with the photos.
    private func updateMusic(_ reference: PlaylistReference?, playing: Bool) {
        guard let reference else { stopMusic(); return }
        if musicFor != reference {
            stopMusic(); musicFor = reference
            let token = generation
            Task { [weak self] in
                guard let self, let app = self.app else { return }
                let entry: ExplorerEntry?
                if let item = reference.item { entry = (try? await self.vault.item(item)).map { AppModel.entry($0) } }
                else if let path = reference.path { entry = ExplorerEntry(id: path, name: (path as NSString).lastPathComponent, kind: .audio, size: 0, modified: .distantPast, publicPath: path) }
                else { entry = nil }
                guard let entry, let file = try? await app.open(entry) else { return }
                guard !self.closed, self.generation == token, self.musicFor == reference else { await self.release(file); return }
                let asset: AVURLAsset
                if let url = file.url { asset = AVURLAsset(url: url) }
                else if let reader = file.reader { let loader = EncryptedAssetLoader(reader: reader, name: entry.name); self.musicLoader = loader; self.musicReader = reader; asset = loader.asset }
                else { return }
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player.actionAtItemEnd = .none; player.isMuted = MediaSession.shared.globalMute
                self.musicLoop = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak player] _ in
                    MainActor.assumeIsolated { player?.seek(to: .zero); player?.play() }
                }
                self.music = player
            }
        }
        guard let music else { return }
        music.isMuted = MediaSession.shared.globalMute
        if playing && !covered {
            if music.timeControlStatus == .paused {
                // Photos alone start no player, so the music claims the audio session itself.
                Task { try? await PlaybackAudioSession.shared.activate(mixing: MediaSession.shared.globalMute) }
                music.play()
            }
        } else if music.timeControlStatus != .paused { music.pause() }
    }

    private func stopMusic() {
        music?.pause(); music?.replaceCurrentItem(with: nil); music = nil; musicLoader = nil; musicFor = nil
        if let musicLoop { NotificationCenter.default.removeObserver(musicLoop) }; musicLoop = nil
        if let reader = musicReader { reader.revoke(); Task { await vault.release(reader) } }
        musicReader = nil
    }

    private func revoke(_ file: OpenFile) { if let reader = file.reader { reader.revoke(); Task { await vault.release(reader) } } }
    private func release(_ file: OpenFile) async { if let reader = file.reader { await vault.release(reader) } }
}
