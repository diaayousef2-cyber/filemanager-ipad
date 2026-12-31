import AVFoundation
import FileManagerCore

/// The song under an album's slideshow: round and round without a gap, pausing with the photos.
@MainActor final class SlideshowMusic {
    private weak var app: AppModel?
    private var reference: PlaylistReference?
    private var request: UUID?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var loader: EncryptedAssetLoader?
    private var reader: CryptoReader?

    init(app: AppModel) { self.app = app }

    func follow(_ wanted: PlaylistReference, playing: Bool) {
        if reference != wanted {
            clear()
            guard playing else { return }
            open(wanted)
        }
        guard let player else { return }
        let muted = MediaSession.shared.globalMute
        if player.isMuted != muted { player.isMuted = muted }
        if playing {
            guard player.timeControlStatus == .paused else { return }
            // Photos alone start no player, so the music claims the audio session itself.
            Task { try? await PlaybackAudioSession.shared.activate(mixing: muted) }
            player.play()
        } else { pause() }
    }
    func pause() { if let player, player.timeControlStatus != .paused { player.pause() } }

    private func open(_ wanted: PlaylistReference) {
        guard let app else { return }
        let id = UUID(), origin = app.fileInteractionSession
        reference = wanted; request = id
        Task { [weak self] in
            // Resolve the stored identity, not just the public pathname. A
            // different file placed at the old path is not this soundtrack.
            guard let entry = await app.pictureGroupEntry(wanted), [.audio, .video].contains(entry.kind),
                  self?.request == id, origin == app.fileInteractionSession, let file = try? await app.open(entry) else { return }
            guard let self, self.request == id, origin == app.fileInteractionSession else {
                if let reader = file.reader { await app.vault.release(reader) }
                return
            }
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url) }
            else if let reader = file.reader, let loader = EncryptedAssetLoader(reader: reader, name: entry.name, sourceID: file.id) {
                self.loader = loader; self.reader = reader; asset = loader.asset
            } else { if let reader = file.reader { await app.vault.release(reader) }; return }
            let player = AVQueuePlayer()
            player.isMuted = MediaSession.shared.globalMute
            self.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
            self.player = player
        }
    }

    func stop() {
        let played = player != nil
        clear()
        if played { MediaSession.shared.musicEnded() }
    }
    private func clear() {
        guard reference != nil || player != nil else { return }
        request = nil; reference = nil
        looper?.disableLooping(); looper = nil
        player?.pause(); player?.removeAllItems(); player = nil; loader = nil
        if let reader { reader.revoke(); if let vault = app?.vault { Task { await vault.release(reader) } } }
        reader = nil
    }
}
