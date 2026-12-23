import AVFoundation
import VLCKit
import FileManagerCore

/// What belongs to one VLC player: its events, the streams it reads, and how its clock maps to the file.
struct VLCInput {
    var relay: VLCRelay?
    /// A private file, decrypted as VLC reads it.
    var stream: EncryptedInputStream?
    /// A short clip repeated in memory, and the length of one pass.
    var repeated: RepeatMovieStream?
    var period: Double?
    /// libVLC's :start-time shifts BOTH its clock/length and all subsequent
    /// seeks: input time zero is the requested position in the original file.
    var origin = 0.0
    /// The loop VLC's own A–B loop holds.
    var ownLoop: PlaybackController.LoopRange?
    func retire() { stream?.retire(); repeated?.retire() }
}

/// The player opened at a loop's start (`cue`), silent and paused. `ready`: it has that picture to show.
struct VLCStandby {
    let player: VLCMediaPlayer
    let cue: Double
    var ready = false
}

/// The source of a short clip's continuous repeat, built once per item.
struct RepeatSource {
    var movie: RepeatMovie?
    var build: Task<Void, Never>?
    var attempted = false
    var builtMuted = false
    var generation = 0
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
    /// A frame step drew its picture (the selectors spelled out: the delegate methods are optional).
    @objc(mediaPlayer:nextFrameSteppedWithResult:)
    func mediaPlayer(_ player: VLCMediaPlayer, nextFrameSteppedWith result: VLCMediaPlayerFrameStepResult) {
        later { $0.vlcFrame(result, from: $1) }
    }
    @objc(mediaPlayer:previousFrameSteppedWithResult:)
    func mediaPlayer(_ player: VLCMediaPlayer, previousFrameSteppedWith result: VLCMediaPlayerFrameStepResult) {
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
