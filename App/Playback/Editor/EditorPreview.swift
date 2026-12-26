import SwiftUI
import AVFoundation
import FileManagerCore

/// The look being edited, read for every picture by the filter that is running.
final class LiveLook: @unchecked Sendable {
    private let lock = NSLock()
    private var value = VideoEdits()
    var edits: VideoEdits {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// The editor's picture: the recording itself with the edit's look, played from the start of the cut to its
/// end at the edit's speed. Nothing is cut or written for it, so every change shows at once, and a handle or
/// the playhead moves the real video. Times are the recording's own.
///
/// A second decoder lives only while the original is on screen beside it. Files only VLC reads show one
/// exact picture with the look applied.
@MainActor final class EditorPreview: ObservableObject {
    let file: OpenFile
    let kind: FileKind
    let duration: Double
    /// Nil where Apple's decoder cannot read the file.
    let source: AVURLAsset?
    let clock = PlaybackClock()
    @Published private(set) var player: AVPlayer?
    @Published private(set) var original: AVPlayer?
    @Published private(set) var playing = false
    @Published private(set) var still: UIImage?
    @Published private(set) var problem: String?
    /// The whole picture shows, for the crop frame to be drawn on.
    var cropping = false { didSet { if cropping != oldValue { refresh() } } }

    private var edits: VideoEdits
    /// The window it was opened from is silent.
    private let quiet: Bool
    private let look = LiveLook()
    private let seeks = SeekDriver()
    private var upright = CGSize.zero
    /// What the filter running draws; nil without one.
    private var output: CGSize?
    private var build: Task<Void, Never>?
    /// The look changed while paused, and the picture on screen does not show it yet.
    private var stale = false
    private var resumes = false
    private var observer: Any?
    private var ending: NSObjectProtocol?
    private var stillTask: Task<Void, Never>?
    private var stillSource: (time: Double, image: CGImage)?
    private var stopped = false

    init(playback: PlaybackController) {
        file = playback.file; kind = playback.file.entry.kind; duration = playback.duration; quiet = playback.muted
        edits = playback.edits; edits.muted = false
        source = !playback.streamed && (!playback.usingVLC || playback.applePlayable) ? playback.asset : nil
        clock.seconds = playback.seconds
        if source == nil {
            problem = playback.streamed ? "Saved streams cannot be edited yet. Play them here, or export them once they are saved as a single video."
                : "Only VLC can read this file: the look is shown on one picture, and saving a new video needs a format Apple’s decoder supports."
        }
        seeks.tolerance = { [weak self] _ in
            guard let self, self.seeks.dragging else { return (0, 0) }
            let slack = self.seeks.queue.slack(duration: self.duration)
            return (slack, slack)
        }
        seeks.settled = { [weak self] _ in self?.settled() }
    }

    var canCompare: Bool { kind == .video && source != nil }
    var span: TrimSpan { TrimSpan(start: edits.trimStart, end: edits.end(duration: duration), duration: duration) }

    func open() async {
        guard !stopped, player == nil else { return }
        guard let source else { refreshStill(); return }
        if kind == .video { upright = (try? await VideoRendering.sizes(asset: source, edits: VideoEdits(), maxSide: 100_000).upright) ?? .zero }
        guard !stopped, player == nil else { return }
        let item = AVPlayerItem(asset: source)
        item.audioTimePitchAlgorithm = .spectral
        let player = AVPlayer(playerItem: item)
        player.isMuted = edits.muted || quiet
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 15), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.ticked(time.seconds) }
        }
        ending = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        }
        self.player = player
        bound(); refresh()
        seeks.seek(player, to: clock.seconds)
    }

    // MARK: Changes

    func update(_ next: VideoEdits) {
        guard !stopped, next != edits else { return }
        let last = edits
        edits = next
        if next.muted != last.muted { player?.isMuted = next.muted || quiet }
        if next.trimStart != last.trimStart || next.trimEnd != last.trimEnd { bound() }
        if next.speed != last.speed, playing { player?.rate = Float(next.speed); original?.rate = Float(next.speed) }
        if source == nil { refreshStill() } else { refresh() }
    }
    private var shown: VideoEdits {
        var value = edits
        if cropping { value.cropX = 0; value.cropY = 0; value.cropWidth = 1; value.cropHeight = 1 }
        return value
    }

    /// Colors only change what the running filter reads; another size of the result needs a new composition.
    private func refresh() {
        guard kind == .video, let source, let player, let item = player.currentItem else { return }
        let next = shown
        look.edits = next
        let wanted: CGSize? = next.visualIdentity ? nil : VideoRendering.outputSize(upright: upright, edits: next, maxSide: 1920)
        if wanted == output { if wanted != nil { redraw() }; return }
        build?.cancel()
        output = wanted
        guard let wanted else { item.videoComposition = nil; redraw(); return }
        let look = self.look
        build = Task { [weak self] in
            do {
                let composition = try await VideoRendering.composition(asset: source, output: wanted) { look.edits }
                guard let self, !Task.isCancelled, !self.stopped, self.output == wanted else { return }
                item.videoComposition = composition
                self.redraw()
            } catch { if let self, !Task.isCancelled, !self.stopped { self.output = nil; self.problem = error.localizedDescription } }
        }
    }
    /// A paused picture is drawn again with the new look; while it plays the next one has it.
    private func redraw() {
        guard !playing, let player else { return }
        guard !seeks.busy else { stale = true; return }
        stale = false
        if let item = player.currentItem, let composition = item.videoComposition { item.videoComposition = VideoRendering.again(composition) }
        seeks.seek(player, to: clock.seconds)
    }
    private func settled() {
        guard !stopped else { return }
        if stale { redraw(); return }
        if !seeks.dragging, resumes { resumes = false; play() }
    }

    // MARK: Playing

    private func bound() { player?.currentItem?.forwardPlaybackEndTime = span.end < duration - 0.001 ? SeekDriver.time(span.end) : .invalid }

    private func ticked(_ seconds: Double) {
        guard playing, !seeks.busy, !stopped, seconds.isFinite else { return }
        clock.seconds = min(duration, max(0, seconds))
        followOriginal()
    }
    private func ended() { guard playing else { return }; pause(); clock.seconds = span.end }

    func toggle() { if playing { pause() } else { play() } }
    func play() {
        guard let player, !stopped else { return }
        let span = self.span
        if clock.seconds < span.start - 0.01 || clock.seconds >= span.end - 0.05 { clock.seconds = span.start; seeks.seek(player, to: span.start); followOriginal(force: true) }
        playing = true
        player.playImmediately(atRate: Float(edits.speed)); original?.playImmediately(atRate: Float(edits.speed))
    }
    func pause() {
        guard playing else { return }
        playing = false; player?.pause(); original?.pause()
    }

    /// A finger holds the playhead or an edge of the cut: the video itself follows, past the cut's edges too.
    func drag(to seconds: Double) {
        if !seeks.dragging { resumes = playing; pause(); seeks.dragging = true; player?.currentItem?.forwardPlaybackEndTime = .invalid }
        show(seconds)
    }
    /// The finger lifted: the exact picture.
    func release(at seconds: Double) {
        seeks.dragging = false
        bound(); show(seconds)
    }
    func show(_ seconds: Double) {
        guard seconds.isFinite, !stopped else { return }
        clock.seconds = min(duration, max(0, seconds))
        guard let player else { refreshStill(); return }
        // The last instant holds no picture of its own.
        seeks.seek(player, to: min(clock.seconds, max(0, duration - 0.02)))
        followOriginal(force: true)
    }

    // MARK: The original beside it

    func setComparing(_ wanted: Bool) {
        if wanted, canCompare, !stopped, let source {
            guard original == nil else { return }
            let player = AVPlayer(playerItem: AVPlayerItem(asset: source))
            player.isMuted = true; original = player; followOriginal(force: true)
            if playing { player.playImmediately(atRate: Float(edits.speed)) }
        } else if let last = original {
            last.pause(); last.replaceCurrentItem(with: nil); original = nil
        }
    }
    private func followOriginal(force: Bool = false) {
        guard let original else { return }
        if force || abs(original.currentTime().seconds - clock.seconds) > 0.15 {
            original.seek(to: SeekDriver.time(clock.seconds), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    // MARK: One picture (VLC)

    private func refreshStill() {
        guard source == nil, kind == .video, !stopped else { return }
        let look = shown, time = clock.seconds, file = self.file
        stillTask?.cancel()
        stillTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            var plain: CGImage? = self?.stillSource.flatMap { $0.time == time ? $0.image : nil }
            if plain == nil {
                plain = await VideoStill.image(of: file, asset: nil, at: time, maxSide: 1280)
                guard let self, !Task.isCancelled, let plain else { return }
                self.stillSource = (time, plain)
            }
            guard let picture = plain, let image = try? await BackgroundWork.run({ try VideoRendering.edited(picture, edits: look, maxSide: 1280) }), !Task.isCancelled else { return }
            self?.still = UIImage(cgImage: image)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true; build?.cancel(); stillTask?.cancel(); seeks.stop()
        if let observer { player?.removeTimeObserver(observer) }
        if let ending { NotificationCenter.default.removeObserver(ending) }
        observer = nil; ending = nil
        player?.pause(); player?.replaceCurrentItem(with: nil); setComparing(false)
        player = nil; still = nil; stillSource = nil; playing = false
    }
}

/// The frames under an editor's timeline, one row of them, for as long as the editor is open.
@MainActor final class EditorFilm: ObservableObject {
    @Published private(set) var frames: [UIImage?] = []
    @Published private(set) var peaks: [Float] = []

    func load(_ file: OpenFile, asset: AVURLAsset?, duration: Double) async {
        guard frames.isEmpty, peaks.isEmpty, duration > 0 else { return }
        if file.entry.kind == .audio {
            guard let asset else { return }
            peaks = await Waveform.shared.peaks(for: file.entry.id + ":" + file.entry.modified.timeIntervalSince1970.description, asset: asset)
            return
        }
        let count = asset == nil ? 8 : 16
        frames = Array(repeating: nil, count: count)
        await Filmstrip.make(file, asset: asset, duration: duration, count: count, side: 160) { index, image in
            if frames.indices.contains(index) { frames[index] = image }
        }
    }
}
