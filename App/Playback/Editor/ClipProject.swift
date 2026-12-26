import SwiftUI
import AVFoundation
import FileManagerCore

/// A Clip Studio project: clips in order, how they are joined, and a preview of the result that is built
/// again a moment after every change. In memory only; the clips' files are only read.
@MainActor final class ClipProject: ObservableObject {
    struct Clip: Identifiable {
        let id = UUID()
        let entry: ExplorerEntry
        let asset: AVURLAsset
        let duration: Double
        var start: Double
        var end: Double
        var speed = 1.0
        var muted = false
        var thumbnails: [UIImage] = []
        var lease: ClipSourceLease? = nil
        var length: Double { (end - start) / speed }
        var span: TrimSpan { TrimSpan(start: start, end: end, duration: duration) }
    }
    static let limit = 100
    @Published var clips: [Clip] = []
    @Published private(set) var soundtrack: (entry: ExplorerEntry, asset: AVURLAsset, lease: ClipSourceLease?)?
    @Published var style = ClipStyle() { didSet { if style != oldValue { touched() } } }
    @Published private(set) var player: AVPlayer?
    @Published private(set) var building = false
    @Published private(set) var playing = false
    /// The preview goes round and round, without a gap.
    @Published var looping = true { didSet { if looping != oldValue { requeue() } } }
    @Published var problem: String?
    /// The result's frame size at full quality and frame rate, for the export estimate.
    @Published private(set) var renderSize = CGSize.zero
    @Published private(set) var frameRate = 30.0
    /// The result's length: clips back to back, less the cross-fades.
    @Published private(set) var total = 0.0
    /// While an end of a clip is dragged, that clip's own video under the finger.
    @Published private(set) var peek: AVPlayer?
    /// How often the project was changed by hand (what an export saves is one of these states).
    @Published private(set) var changes = 0
    let clock = PlaybackClock()
    let privateLibrary: Bool
    private weak var model: AppModel?
    /// AVComposition points to source URLs, not the resource-loader delegates.
    private var previewLeases: [ClipSourceLease] = []
    private var rebuild: Task<Void, Never>?
    private var observer: Any?
    private var ending: NSObjectProtocol?
    private var looper: AVPlayerLooper?
    /// The preview as it was last built; what plays are copies of it.
    private var template: AVPlayerItem?
    private let seeks = SeekDriver()
    private let peekSeeks = SeekDriver()
    private var peekClip: UUID?
    private var stopped = false
    private var soundtrackRequest = UUID()

    init(model: AppModel, privateLibrary: Bool) {
        self.model = model; self.privateLibrary = privateLibrary
        peekSeeks.tolerance = { [weak self] _ in
            guard let seeks = self?.peekSeeks, seeks.dragging else { return (0, 0) }
            return (seeks.queue.slack(duration: 60), 0)
        }
    }

    // MARK: Files

    /// The source realm is fixed by the project, not by whichever library the
    /// browser happens to show behind it (a public folder also opens from a vault).
    func accepts(_ entry: ExplorerEntry, kind: FileKind) -> Bool {
        !stopped && !entry.inTrash && entry.kind == kind && (entry.vaultID != nil) == privateLibrary
    }
    private func source(_ entry: ExplorerEntry, kind: FileKind) async throws -> EditorSource? {
        guard let model else { return nil }
        return try await EditorSource.open(entry, in: model) { accepts(entry, kind: kind) }
    }

    func add(_ entry: ExplorerEntry) async {
        guard accepts(entry, kind: .video), clips.count < Self.limit else { return }
        do {
            guard let opened = try await source(entry, kind: .video) else { return }
            let asset = opened.asset
            guard try await asset.load(.isPlayable), !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
                throw FMError.unsupported("“\(entry.name)” uses a format Apple’s editor cannot cut. Play it with VLC instead.")
            }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > TrimSpan.least, !stopped, !Task.isCancelled, opened.session == model?.presentationID, clips.count < Self.limit else { return }
            clips.append(Clip(entry: entry, asset: asset, duration: duration, start: 0, end: duration, lease: opened.lease)); schedule()
            let file = OpenFile(entry: entry)
            await Filmstrip.make(file, asset: asset, duration: duration, count: 8, side: 120) { _, image in
                // Its parts too, if it was split or copied meanwhile.
                for index in clips.indices where clips[index].asset === asset { clips[index].thumbnails.append(image) }
            }
        } catch { if !stopped, !Task.isCancelled { problem = FileJob.message(error) } }
    }

    func setSoundtrack(_ entry: ExplorerEntry?) async {
        guard !stopped, entry.map({ accepts($0, kind: .audio) }) ?? true else { return }
        let request = UUID(); soundtrackRequest = request
        guard let entry else { if soundtrack != nil { soundtrack = nil; touched() }; return }
        do {
            guard let opened = try await source(entry, kind: .audio) else { return }
            guard !(try await opened.asset.loadTracks(withMediaType: .audio)).isEmpty else {
                throw FMError.unsupported("This file has no usable audio track.")
            }
            guard !stopped, !Task.isCancelled, opened.session == model?.presentationID, request == soundtrackRequest else { return }
            soundtrack = (entry, opened.asset, opened.lease); touched()
        } catch { if !stopped, !Task.isCancelled, request == soundtrackRequest { problem = FileJob.message(error) } }
    }

    // MARK: Editing

    /// Something was changed by hand.
    func touched() { changes += 1; schedule() }

    /// The clip under the playhead and the source time there.
    private func clipAtPlayhead() -> (index: Int, at: Double)? {
        var offset = 0.0
        for (index, clip) in clips.enumerated() {
            let overlap = index > 0 ? min(style.transition, clips[index - 1].length / 2, clip.length / 2) : 0
            offset -= overlap
            if clock.seconds < offset + clip.length || index == clips.count - 1 {
                return (index, min(clip.end, max(clip.start, clip.start + (clock.seconds - offset) * clip.speed)))
            }
            offset += clip.length
        }
        return nil
    }

    /// Splits the clip under the playhead into two at the playhead.
    func splitAtPlayhead() {
        guard clips.count < Self.limit, let found = clipAtPlayhead() else { return }
        let index = found.index, at = found.at, clip = clips[index]
        guard at - clip.start >= TrimSpan.least, clip.end - at >= TrimSpan.least else { return }
        var second = copy(of: clip)
        second.start = at
        clips[index].end = at
        clips.insert(second, at: index + 1); touched()
    }

    /// Sets the clip's In (or Out) to the playhead.
    func trimAtPlayhead(start: Bool) {
        guard let found = clipAtPlayhead() else { return }
        cut(clips[found.index].id, start ? clips[found.index].span.startingAt(found.at) : clips[found.index].span.endingAt(found.at))
    }
    func cut(_ id: UUID, _ span: TrimSpan, ended: Bool = true) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[index].start = span.start; clips[index].end = span.end
        if ended { touched() }
    }

    func duplicate(_ id: UUID) {
        guard let index = clips.firstIndex(where: { $0.id == id }), clips.count < Self.limit else { return }
        clips.insert(copy(of: clips[index]), at: index + 1); touched()
    }
    func remove(_ id: UUID) { clips.removeAll { $0.id == id }; touched() }
    private func copy(of clip: Clip) -> Clip {
        var copy = Clip(entry: clip.entry, asset: clip.asset, duration: clip.duration, start: clip.start, end: clip.end, lease: clip.lease)
        copy.speed = clip.speed; copy.muted = clip.muted; copy.thumbnails = clip.thumbnails
        return copy
    }

    /// An end of a clip under the finger: its own video, at exactly that place, instead of the result.
    func peek(_ id: UUID, at seconds: Double, ended: Bool) {
        guard let clip = clips.first(where: { $0.id == id }), !stopped else { return }
        if playing { toggle() }
        if peekClip != id || peek == nil {
            endPeek()
            let player = AVPlayer(playerItem: AVPlayerItem(asset: clip.asset)); player.isMuted = true
            peekClip = id; peek = player
        }
        peekSeeks.dragging = !ended
        if let peek { peekSeeks.seek(peek, to: min(seconds, max(0, clip.duration - 0.02))) }
        // The result that shows the cut takes a moment to build: the picture stays until then.
        if ended, !building { endPeek() }
    }
    private func endPeek() {
        guard let last = peek else { return }
        peekSeeks.cancel(); last.replaceCurrentItem(with: nil); peek = nil; peekClip = nil
    }

    // MARK: Preview

    private var specs: [ClipSpec] { clips.map { ClipSpec(asset: $0.asset, start: $0.start, end: $0.end, speed: $0.speed, muted: $0.muted) } }

    private var sourceLeases: [ClipSourceLease] {
        guard privateLibrary else { return [] }
        var seen = Set<ObjectIdentifier>()
        return (clips.map(\.lease) + [soundtrack?.lease]).compactMap { $0 }.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    private func clearPreview() {
        if let observer, let player { player.removeTimeObserver(observer) }
        if let ending { NotificationCenter.default.removeObserver(ending) }
        observer = nil; ending = nil; template = nil
        looper?.disableLooping(); looper = nil; seeks.cancel(); endPeek()
        player?.pause(); (player as? AVQueuePlayer)?.removeAllItems(); player = nil
        previewLeases = []
        if playing { playing = false }
        if total != 0 { total = 0 }
        if clock.seconds != 0 { clock.seconds = 0 }
        if renderSize != .zero { renderSize = .zero }
        if frameRate != 30 { frameRate = 30 }
    }

    func schedule() {
        rebuild?.cancel(); rebuild = nil
        guard !stopped, !clips.isEmpty else {
            clearPreview(); building = false; problem = nil; return
        }
        building = true
        let specs = self.specs, music = soundtrack?.asset, style = self.style, leases = sourceLeases
        rebuild = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled, !self.stopped else { return }
            defer { if !Task.isCancelled, !self.stopped { self.building = false; self.endPeek() } }
            do {
                let result = try await VideoRendering.sequence(specs, soundtrack: music, style: style, maxSide: 1280)
                try Task.checkCancellation()
                guard !self.stopped else { return }
                let item = AVPlayerItem(asset: result.composition)
                item.videoComposition = result.video; item.audioMix = result.mix; item.audioTimePitchAlgorithm = .spectral
                self.total = result.duration.seconds
                self.renderSize = result.fullSize; self.frameRate = 1 / max(0.001, result.video.frameDuration.seconds)
                self.template = item; self.previewLeases = leases
                if self.player == nil { let player = AVQueuePlayer(); self.player = player; self.observe(player) }
                self.requeue()
                self.problem = nil
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, !self.stopped else { return }
                self.clearPreview(); self.problem = FileJob.message(error)
            }
        }
    }

    /// The player takes the preview as it was last built, where the playhead is: once, or over and over
    /// (its copies follow each other without a gap).
    private func requeue() {
        guard let player = player as? AVQueuePlayer, let template else { return }
        let keep = min(clock.seconds, max(0, total - 0.02))
        looper?.disableLooping(); looper = nil
        player.pause(); player.removeAllItems()
        player.actionAtItemEnd = looping ? .advance : .pause
        if looping { looper = AVPlayerLooper(player: player, templateItem: template) }
        else if let item = template.copy() as? AVPlayerItem { player.insert(item, after: nil) }
        clock.seconds = keep
        if keep > 0 { seeks.seek(player, to: keep) }
        if playing { player.play() }
    }

    private func observe(_ player: AVPlayer) {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self, weak player] time in
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player, self.playing, !self.seeks.busy, player.currentItem != nil, time.seconds.isFinite, self.total > 0 else { return }
                self.clock.seconds = min(self.total, max(0, time.seconds))
            }
        }
        ending = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = (note.object as? AVPlayerItem).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
                guard let self, !self.looping, self.playing, let current = self.player?.currentItem, ObjectIdentifier(current) == item else { return }
                self.playing = false; self.clock.seconds = self.total
            }
        }
    }

    func toggle() {
        guard !stopped, let player, total > 0 else { return }
        if playing { player.pause(); playing = false }
        else { endPeek(); if clock.seconds >= total - 0.05 { seek(0) }; player.play(); playing = true }
    }
    func seek(_ time: Double, dragging: Bool = false) {
        endPeek()
        clock.seconds = min(total, max(0, time))
        seeks.dragging = dragging
        if let player, player.currentItem != nil { seeks.seek(player, to: min(clock.seconds, max(0, total - 0.02))) }
    }

    // MARK: Export

    /// Capture the edit, soundtrack and source leases synchronously at the tap. A busy job
    /// queue may not start the encoder until *after* the editor changed or closed.
    func prepareExport(_ choice: ExportChoice) -> @MainActor () async throws -> MediaEncoder.Job {
        let clips = specs, music = soundtrack?.asset, style = self.style, leases = sourceLeases
        let available = !stopped && !clips.isEmpty
        return {
            guard available else { throw CancellationError() }
            try Task.checkCancellation()
            let side = choice.format == .gif ? choice.gif.maxSide : (choice.video.maxSide ?? ExportPlanning.maxVideoSide)
            let result = try await VideoRendering.sequence(clips, soundtrack: music, style: style, maxSide: side)
            try Task.checkCancellation()
            let silent = result.mix == nil
            if choice.format == .audio, silent { throw FMError.unsupported("Every clip is muted or contains no sound in the selected range. Turn on a clip’s sound or add a soundtrack to export audio.") }
            return MediaEncoder.Job(asset: result.composition, videoComposition: result.video, audioMix: result.mix, format: choice.format, video: choice.video, gif: choice.gif, silent: silent || choice.format == .gif, sourceLeases: leases)
        }
    }

    func job(_ choice: ExportChoice) async throws -> MediaEncoder.Job { try await prepareExport(choice)() }

    func stop() {
        guard !stopped else { return }
        stopped = true; rebuild?.cancel(); rebuild = nil
        clearPreview(); building = false; seeks.stop(); peekSeeks.stop()
        clips = []; soundtrack = nil
    }
}
