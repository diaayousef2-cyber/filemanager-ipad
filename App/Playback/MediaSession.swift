import AVFoundation
import MediaPlayer
import UIKit
import FileManagerCore

/// App-wide playback state shared by every open player: whether the app's audio mixes with
/// other apps, which player the Lock Screen and remote controls drive, and the global mute.
///
/// Private media appears on the Lock Screen only as "File Manager", without name or artwork,
/// unless the person turns on Settings → Media → Show private media on the Lock Screen.
@MainActor final class MediaSession {
    static let shared = MediaSession()
    static let privateDetailsKey = "privateNowPlayingDetails"

    var globalMute = false {
        didSet { guard oldValue != globalMute else { return }; for controller in live { controller.setGlobalMute(globalMute) } }
    }
    private var controllers: [Weak] = []
    private(set) weak var primary: PlaybackController?
    private var commandsInstalled = false
    private var mixingNow: Bool?
    private var interrupted = false
    private var audioEpoch: UInt64 = 0, audioSequence: UInt64 = 0
    private var audioUpdate: Task<Void, Never>?
    private var audioObservers: [NSObjectProtocol] = []
    private var artwork: (id: UUID, art: MPMediaItemArtwork?)?
    private var artworkTask: Task<Void, Never>?
    /// The system hears of a jump at most once a second: a clip of half a second repeats faster.
    private var jumpAt: CFTimeInterval = 0
    private var jumpWork: DispatchWorkItem?
    private var deactivation: Task<Void, Never>?
    private struct Weak { weak var value: PlaybackController? }
    private var volumeObservation: NSKeyValueObservation?
    /// Posted with the new system volume (`Float`) when the buttons or keys change it during playback.
    static let volumeChanged = Notification.Name("MediaSession.volumeChanged")

    private var live: [PlaybackController] { controllers.compactMap(\.value).filter { !$0.stopped } }

    func register(_ controller: PlaybackController) {
        controllers.removeAll { $0.value == nil || $0.value === controller }
        controllers.append(Weak(value: controller))
        deactivation?.cancel(); deactivation = nil
        installCommands()
        observeVolume()
        observeAudio()
        if interrupted { controller.interruptionBegan() }
    }

    func unregister(_ controller: PlaybackController) {
        controllers.removeAll { $0.value == nil || $0.value === controller }
        if primary === controller { primary = nil }
        if artwork?.id == controller.file.id { clearArtwork() }
        changed(nil)
        if live.isEmpty {
            volumeObservation?.invalidate(); volumeObservation = nil
            jumpWork?.cancel(); jumpWork = nil
            clearArtwork()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            mixingNow = nil
            // A replacement item registers within moments; only a real end releases the session.
            deactivation?.cancel()
            deactivation = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled, self.live.isEmpty else { return }
                await self.audio(.idle).value
            }
        }
    }

    @discardableResult private func audio(_ request: PlaybackAudioSession.Request) -> Task<Void, Never> {
        audioSequence &+= 1
        let serial = audioSequence, epoch = audioEpoch
        let update = Task { [weak self] in
            do { try await PlaybackAudioSession.shared.apply(request, epoch: epoch, sequence: serial) }
            catch { if self?.audioSequence == serial { self?.mixingNow = nil } }
        }
        audioUpdate = update
        return update
    }

    /// An unplayed/preloaded item never claims the session just for opening.
    func prepareAudio(for controller: PlaybackController) async {
        guard !interrupted, !controller.stopped else { return }
        let mix = mixing(starting: controller)
        if mixingNow != mix { mixingNow = mix; await audio(.active(mixing: mix)).value }
        else { await audioUpdate?.value }
    }

    /// A silent preview must not stop another app's music: the session mixes while nothing is heard.
    func prepareSilence() async {
        guard !interrupted, live.isEmpty, mixingNow == nil else { return }
        mixingNow = true
        await audio(.active(mixing: true)).value
    }

    func systemInterruptionBegan() {
        guard !interrupted else { return }
        interrupted = true; audioEpoch &+= 1; mixingNow = nil
        audio(.unavailable)
        for player in live { player.interruptionBegan() }
    }

    func systemInterruptionEnded(shouldResume: Bool) {
        guard interrupted else { return }
        interrupted = false; audio(.available)
        for player in live { player.interruptionEnded(shouldResume: shouldResume) }
    }

    /// A person starts something: whatever interrupted is over, also when the system never said so.
    func playAsked() { systemInterruptionEnded(shouldResume: false) }
    /// The slideshow's music stopped: without a player left, other apps may go on.
    func musicEnded() { if live.isEmpty, !interrupted { mixingNow = nil; audio(.idle) } }
    private func observeAudio() {
        guard audioObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        audioObservers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: .main) { [weak self] note in
            guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                  context.source == .system else { return } // App-requested idle must not pause a new player.
            MainActor.assumeIsolated { self?.systemInterruptionBegan() }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: session, queue: .main) { [weak self] note in
            guard let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext else { return }
            let shouldResume = context.recommendation == .shouldResume
            MainActor.assumeIsolated { self?.systemInterruptionEnded(shouldResume: shouldResume) }
        })
        audioObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated { for player in self?.live ?? [] { player.pause(user: false) } }
        })
        // The media server died and every player with it: they are made again where they were.
        audioObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.audioEpoch &+= 1; self.mixingNow = nil
                for player in self.live { player.mediaServicesReset() }
            }
        })
    }

    /// A page plays silently under Mute All Media: the system tells of the volume only while the app has an audio session.
    var pagesHeard: (() -> Void)?
    func listenForVolume() {
        observeVolume()
        guard live.isEmpty else { return }
        Task { try? await PlaybackAudioSession.shared.activate(mixing: true) }
    }

    /// Raising the volume while media plays under Mute All Media gives that media sound (this item
    /// only); every change shows its level over the player.
    private func observeVolume() {
        guard volumeObservation == nil else { return }
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { _, change in
            guard let old = change.oldValue, let new = change.newValue else { return }
            Task { @MainActor in MediaSession.shared.volume(from: old, to: new) }
        }
    }
    private func volume(from old: Float, to new: Float) {
        if new > old + 0.001, globalMute {
            if let playing = primary?.playing == true ? primary : live.first(where: \.playing) { if !playing.audible { playing.unmute() } }
            else { pagesHeard?() }
        }
        NotificationCenter.default.post(name: Self.volumeChanged, object: nil, userInfo: ["level": new])
    }

    /// Whether the session may mix with other apps once `controller` (about to play) runs.
    func mixing(starting controller: PlaybackController? = nil) -> Bool {
        let audible = live.contains { ($0.playing || $0 === controller) && $0.audible && $0.file.kind != .image }
        return !audible
    }

    /// Re-evaluates the Lock Screen player and audio mixing after any state change.
    func changed(_ controller: PlaybackController?) {
        let players = live
        let current = primary.flatMap { known in players.contains { $0 === known } ? known : nil }
        let audible = players.first { $0.playing && $0.audible }
        if let controller, controller.playing, controller.audible, players.contains(where: { $0 === controller }) { primary = controller }
        else if let current, current.playing, current.audible { primary = current }
        else if let audible { primary = audible }
        else if let current, current.playing { primary = current }
        else { primary = players.first(where: \.playing) ?? current ?? players.first }
        let mix = audible == nil
        if !interrupted, mix != mixingNow, !players.isEmpty,
           mixingNow != nil || players.contains(where: \.playing) {
            mixingNow = mix
            audio(.active(mixing: mix))
        }
        for player in players { player.updatePictureInPictureAutomatic(primary: player === primary) }
        publish()
    }

    /// Discontinuities only. The system advances the clock between these events.
    /// Updating time shouldn't reselect the primary player, reconfigure audio,
    /// or regenerate lock-screen artwork.
    func timeChanged(_ controller: PlaybackController) {
        guard primary === controller, !controller.stopped, jumpWork == nil else { return }
        let wait = jumpAt + 1 - CACurrentMediaTime()
        guard wait <= 0 else {
            let work = DispatchWorkItem { [weak self, weak controller] in
                MainActor.assumeIsolated { self?.jumpWork = nil; if let self, let controller { self.timeChanged(controller) } }
            }
            jumpWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            return
        }
        jumpAt = CACurrentMediaTime()
        let center = MPNowPlayingInfoCenter.default()
        guard var info = center.nowPlayingInfo else { publish(); return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = controller.seconds
        info[MPNowPlayingInfoPropertyPlaybackRate] = controller.goingBackward ? -controller.timelineRate : controller.timelineRate
        info[MPMediaItemPropertyPlaybackDuration] = controller.duration
        center.nowPlayingInfo = info
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = controller.duration > 0 && controller.seekable
    }

    private func publish() {
        let center = MPNowPlayingInfoCenter.default()
        guard let player = primary, !player.stopped, player.duration > 0 || player.playing else {
            clearArtwork()
            center.nowPlayingInfo = nil; center.playbackState = .stopped; return
        }
        let reveal = !player.privateMedia || UserDefaults.standard.bool(forKey: Self.privateDetailsKey)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: reveal ? (player.file.entry.name as NSString).deletingPathExtension : "File Manager",
            MPMediaItemPropertyPlaybackDuration: player.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.seconds,
            MPNowPlayingInfoPropertyPlaybackRate: player.goingBackward ? -player.timelineRate : player.timelineRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: player.file.kind == .audio ? MPNowPlayingInfoMediaType.audio.rawValue : MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if !reveal || artwork?.id != player.file.id { clearArtwork() }
        if reveal { loadArtwork(for: player) }
        if reveal, let artwork, artwork.id == player.file.id, let art = artwork.art { info[MPMediaItemPropertyArtwork] = art }
        center.nowPlayingInfo = info
        center.playbackState = player.playing ? .playing : .paused
        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = player.navigate != nil
        commands.previousTrackCommand.isEnabled = player.navigate != nil
        commands.changePlaybackPositionCommand.isEnabled = player.duration > 0 && player.seekable
    }

    private func clearArtwork() {
        artworkTask?.cancel(); artworkTask = nil; artwork = nil
    }
    /// Artwork belongs to the opened source, not a reused pathname or an
    /// expired private session. Cancel extraction and release it on retirement.
    private func loadArtwork(for player: PlaybackController) {
        let id = player.file.id
        guard artwork?.id != id, let asset = player.asset, !player.streamed else { return }
        artwork = (id, nil)
        let kind = player.file.kind
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            var image: UIImage?
            if kind == .audio {
                if let items = try? await asset.load(.commonMetadata),
                   let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first,
                   let data = try? await item.load(.dataValue) { image = await ThumbnailWorker.shared.image(data: data, dimension: 600) }
            } else {
                let generator = AVAssetImageGenerator(asset: asset); generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 600, height: 600)
                let duration = (try? await asset.load(.duration).seconds) ?? 0
                let frame = try? await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await generator.image(at: CMTime(seconds: duration.isFinite ? duration * 0.1 : 0, preferredTimescale: 600)).image
                } onCancel: { generator.cancelAllCGImageGeneration() }
                if let frame { image = UIImage(cgImage: frame) }
            }
            guard let self, !Task.isCancelled, self.artwork?.id == id else { return }
            self.artworkTask = nil
            if let image {
                let art = Self.artwork(image)
                self.artwork = (id, art); self.publish()
            }
        }
    }

    /// The system asks for the picture on a thread of its own, so the closure belongs to no actor.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func installCommands() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let commands = MPRemoteCommandCenter.shared()
        func handle(_ command: MPRemoteCommand, _ action: @escaping @MainActor (PlaybackController, MPRemoteCommandEvent) -> Bool) {
            command.addTarget { [weak self] event in
                guard Thread.isMainThread else { return .commandFailed }
                return MainActor.assumeIsolated {
                    guard let self, let player = self.primary, !player.stopped else { return .noActionableNowPlayingItem }
                    return action(player, event) ? .success : .commandFailed
                }
            }
        }
        handle(commands.playCommand) { player, _ in player.play(); return true }
        handle(commands.pauseCommand) { player, _ in player.pause(); return true }
        handle(commands.togglePlayPauseCommand) { player, _ in player.toggle(); return true }
        handle(commands.nextTrackCommand) { player, _ in guard let navigate = player.navigate else { return false }; navigate(1); return true }
        handle(commands.previousTrackCommand) { player, _ in guard let navigate = player.navigate else { return false }; navigate(-1); return true }
        commands.skipForwardCommand.preferredIntervals = [10]; commands.skipBackwardCommand.preferredIntervals = [10]
        handle(commands.skipForwardCommand) { player, _ in player.jump(10); return true }
        handle(commands.skipBackwardCommand) { player, _ in player.jump(-10); return true }
        handle(commands.changePlaybackPositionCommand) { player, event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return false }
            player.go(to: event.positionTime); return true
        }
        handle(commands.changePlaybackRateCommand) { player, event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return false }
            player.setRate(event.playbackRate); return true
        }
        commands.changePlaybackRateCommand.supportedPlaybackRates = PlaybackController.rates.map { NSNumber(value: $0) }
    }
}
