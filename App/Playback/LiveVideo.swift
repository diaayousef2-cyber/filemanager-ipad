import SwiftUI
import Combine
import AVFoundation
import FileManagerCore

/// The real video while a person chooses a place or a stretch in it (a thumbnail, a cut). It is the
/// player itself without its surroundings: silent, unknown to the Lock Screen, leaving no trace in
/// the remembered positions. So a public file, a private one and one only VLC can read behave alike:
///
/// - it opens playing, round and round over `range` (or all of it), without a seam;
/// - `drag` moves the picture with the finger, one seek at a time and always the newest place next;
/// - `release` puts the exact picture on screen and says which moment that is.
///
///     @StateObject private var video = LiveVideo(file: file, vault: model.vault, range: 2...4)
///     LiveVideoView(video: video).task { await video.open() }.onDisappear { video.close() }
@MainActor final class LiveVideo: ObservableObject {
    let playback: PlaybackController
    /// For a time label or a slider that follows the finger and the playback: observe this one only.
    var clock: PlaybackClock { playback.clock }
    /// It can be moved and stepped (its length and its first picture are there).
    @Published private(set) var ready = false
    /// The picture on screen is noticeably behind the finger: a frame of a filmstrip may stand in.
    @Published private(set) var behind = false
    @Published private(set) var playing = false
    @Published private(set) var error: String?
    @Published private(set) var range: ClosedRange<Double>?
    private var watching: Set<AnyCancellable> = []
    private var closed = false

    init(file: OpenFile, vault: VaultStore, at seconds: Double = 0, range: ClosedRange<Double>? = nil, playing: Bool = true) {
        var state = PreviewWorkspace()
        state.seconds = seconds; state.edits.muted = true; state.wasPlaying = playing; state.playNext = false
        state.loop = Self.loop(range); self.range = range
        playback = PlaybackController(file: file, state: state, vault: vault, preview: true)
        playback.loopsItself = { true }
        playback.$pictureBehind.removeDuplicates().sink { [weak self] in self?.behind = $0 }.store(in: &watching)
        playback.$playing.removeDuplicates().sink { [weak self] in self?.playing = $0 }.store(in: &watching)
        playback.$error.sink { [weak self] in self?.error = $0 }.store(in: &watching)
        playback.$duration.combineLatest(playback.$activity).map { $0 > 0 && $1 != .opening }.removeDuplicates().sink { [weak self] in self?.ready = $0 }.store(in: &watching)
    }

    private static func loop(_ range: ClosedRange<Double>?) -> ABLoop? {
        guard let range, range.upperBound - range.lowerBound >= ABLoop.minimumLength else { return nil }
        return ABLoop(start: range.lowerBound, end: range.upperBound)
    }

    var seconds: Double { playback.seconds }
    var duration: Double { playback.duration }
    var frameRate: Double { playback.fps }

    func open() async { await playback.start() }
    func close() { guard !closed else { return }; closed = true; watching.removeAll(); playback.stop() }

    // MARK: Playing

    func play() { playback.play(user: false) }
    func pause() { playback.pause(user: false) }
    func toggle() { playing ? pause() : play() }
    /// The stretch played over and over; nil: the whole video.
    func setRange(_ value: ClosedRange<Double>?) {
        guard value != range else { return }
        range = value
        playback.setLoop(Self.loop(value))
    }

    // MARK: Moving

    /// The finger is at `seconds`. `exact`: every picture is the very frame (slower on some files);
    /// otherwise a picture close by will do until the finger lifts.
    func drag(to seconds: Double, exact: Bool = false) {
        guard !closed, playback.duration > 0 else { return }
        playback.exactSeeking = exact
        playback.scrub(to: min(playback.duration, max(0, seconds)), rate: 1)
    }
    /// The finger moved `delta` points along a track of `width` and is `lift` points away from it: the
    /// farther, the finer.
    func drag(by delta: Double, width: Double, lift: Double) {
        let rate = PrecisionScrub.rate(verticalDistance: abs(lift))
        drag(to: PrecisionScrub.advance(position: seconds, delta: delta, width: width, duration: duration, rate: rate), exact: rate < 1)
    }

    /// The finger lifted: the exact picture of that place is shown, then it rests there or plays on as
    /// before. Returns the moment to save: well inside the frame on screen, so that whoever decodes it
    /// again (`picture`, a thumbnail) gets the same one.
    @discardableResult func release(resume: Bool = false) async -> Double {
        if !resume { playback.pause(user: false) }
        if playback.scrubbing { playback.endScrub() }
        await playback.settle()
        return moment
    }
    /// One frame on (1) or back (-1); it rests there.
    @discardableResult func step(_ frames: Int) async -> Double {
        playback.stepFrames(frames)
        await playback.settle()
        return moment
    }
    /// Shows `seconds` exactly and rests there.
    @discardableResult func show(_ seconds: Double) async -> Double {
        playback.pause(user: false); playback.go(to: seconds, user: false)
        await playback.settle()
        return moment
    }

    /// A time inside the frame shown.
    var moment: Double { FrameMath.time(ofFrame: playback.currentFrame, fps: playback.fps, duration: playback.duration) }
    /// The frame at `seconds` (the one shown when nil) as a picture, upright, in memory.
    func picture(at seconds: Double? = nil, maxSide: CGFloat = 0) async -> CGImage? {
        await VideoStill.image(of: playback.file, asset: playback.usingVLC ? nil : playback.asset, at: seconds ?? moment, maxSide: maxSide)
    }
}

/// The picture of a `LiveVideo`. It takes no touches.
struct LiveVideoView: View {
    let video: LiveVideo
    var fill = false
    var body: some View { PlaybackSurface(playback: video.playback, fill: fill).allowsHitTesting(false) }
}
