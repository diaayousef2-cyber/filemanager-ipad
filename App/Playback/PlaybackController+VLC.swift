import UIKit
import AVFoundation
import VLCKit
import FileManagerCore

/// Playback with VLC: its players and what they read, where they draw, and their events.
extension PlaybackController {
    /// Every VLC player of the file: the one in front and those waiting.
    var vlcPlayers: [VLCMediaPlayer] { [vlc].compactMap { $0 } + standbys.map(\.player) + [successor?.player].compactMap { $0 } }

    func input(of player: VLCMediaPlayer) -> VLCInput { inputs[ObjectIdentifier(player)] ?? VLCInput() }

    /// VLC's time as a time of the file.
    func mediaTime(_ raw: Double, player: VLCMediaPlayer) -> Double {
        guard raw.isFinite, raw >= 0 else { return raw }
        let input = input(of: player)
        if let period = input.period { return raw.truncatingRemainder(dividingBy: period) }
        return raw + input.origin
    }

    // MARK: Opening

    func startVLC(movie: RepeatMovie? = nil) {
        teardownNative()
        if let movie {
            repeated.movie = movie; repeated.attempted = true; repeated.builtMuted = muted
            duration = movie.duration; loopApplied = wantedLoop(length: movie.duration)
        }
        // Opened at the remembered place (or an A–B loop's start): no picture of the file's start first.
        var start: Double?
        if movie == nil, loop?.complete == true || !loopsItself() {
            let place = loop?.complete == true ? min(restoreSeconds, loop?.start ?? 0) : restoreSeconds
            if place > 0.5 { start = place }
        }
        let vlc = makeVLCPlayer(start: start, paused: false, movie: movie)
        if movie != nil { vlc.timeChangeUpdateInterval = 0.05 }
        else if duration > 0, duration <= Self.shortLoop, loopsItself(), file.kind == .video { configureShortClock(vlc) }
        self.vlc = vlc
        frontSince = CACurrentMediaTime(); frontReported = false
        repeatClock.reset(seconds: movie != nil ? 0 : nil, at: frontSince)
        place(vlc); arrange()
        vlcRestored = false; vlcHasPlayed = false; buffering = false; positionTrusted = false; continuousSeek = nil
        setWaiting(false)
        if restoreSeconds > 0 { clockHold = (restoreSeconds, CACurrentMediaTime() + 3) }
        dress(vlc); updateSpeedRange()
        vlc.audio?.isMuted = muted
        if !preparedOnly || transport.wantsPlay {
            vlc.play()
            if suspended || !transport.wantsPlay { vlc.pause() }
        }
        transport.opened(); transport.run()
        error = nil
        if file.forced { giveUpUnlessItPlays() }
        announce()
    }

    /// VLC can go on looking for something to play in a file that holds nothing of the kind, and never says so.
    private func giveUpUnlessItPlays() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !self.stopped, self.usingVLC, !self.vlcHasPlayed, self.duration <= 0, self.error == nil, self.transport.wantsPlay, !self.suspended else { return }
            self.teardownVLC(); self.setWaiting(false)
            self.transport.pause(keepingResume: true)
            self.error = self.file.kind == .audio ? "No sound was found in this file." : "No video was found in this file."
        }
    }

    /// Everything chosen for the item that a player keeps for as long as it lives. It starts silent.
    func dress(_ player: VLCMediaPlayer) {
        player.audio?.isMuted = true
        player.rate = effectiveRate
        applyVLCColors(player); applyVLCSound(player)
    }

    /// A VLC player of the file, its events relayed to this controller.
    func makeVLCPlayer(start: Double?, paused: Bool, movie: RepeatMovie? = nil) -> VLCMediaPlayer {
        let player = VLCMediaPlayer()
        player.timeChangeUpdateInterval = 0.25
        player.videoFitMode = fitMode
        let relay = VLCRelay(owner: self, player: player)
        inputs[ObjectIdentifier(player)] = VLCInput(relay: relay); player.delegate = relay
        player.media = makeVLCMedia(for: player, start: start, paused: paused, movie: movie)
        return player
    }

    /// The file as VLC media for `player`: a private file through its own decrypting stream.
    /// `start` opens it there; `paused` stops at the first picture (a loop's waiting player).
    private func makeVLCMedia(for player: VLCMediaPlayer, start: Double?, paused: Bool, movie: RepeatMovie? = nil) -> VLCMedia? {
        var input = self.input(of: player)
        input.repeated?.retire()
        input.repeated = nil; input.period = nil; input.origin = 0
        let media: VLCMedia?
        if let movie {
            let stream = RepeatMovieStream(movie)
            media = VLCMedia(stream: stream)
            if media != nil { input.repeated = stream; input.period = movie.duration }
        } else if let streamURL { media = VLCMedia(url: streamURL) }
        else {
            let opened = file.vlcMedia(mpeg)
            if let stream = opened.stream { input.stream?.retire(); input.stream = stream }
            media = opened.media
        }
        if let start, start > 0.001, media != nil {
            input.origin = (start * 1000).rounded() / 1000
            media?.addOption(":start-time=" + String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), input.origin))
        }
        if paused {
            media?.addOption(":start-paused")
            // A local standby is already open and paused on its first frame. Keep its
            // input queue short so starting it does not consume a second of a short loop.
            if movie == nil, !streamed, file.kind == .video, let loop = loopApplied,
               loop.end - loop.start <= Self.shortLoop {
                media?.addOption(":file-caching=150")
            }
        }
        // The tracks chosen by hand, from the first picture on: choosing them later would interrupt it.
        if vlcHasPlayed, movie == nil {
            if audioChoice.hasPrefix("audio:"), let index = Int(audioChoice.dropFirst(6)), index > 0 { media?.addOption(":audio-track=\(index)") }
            if subtitleChoice.hasPrefix("vlc:"), let index = Int(subtitleChoice.dropFirst(4)) { media?.addOption(":sub-track=\(index)") }
        }
        inputs[ObjectIdentifier(player)] = input
        return media
    }

    /// The file opened again in `vlc` at `start`, playing: after VLC stopped at the end (it can
    /// only play on by opening the file again). New media, so no option of the first opening
    /// (its start) applies again.
    func reopenVLC(_ vlc: VLCMediaPlayer, at start: Double) {
        vlc.media = makeVLCMedia(for: vlc, start: start > 0.05 && !continuousRepeat ? start : nil, paused: false, movie: continuousRepeat ? repeated.movie : nil)
        inputs[ObjectIdentifier(vlc)]?.ownLoop = nil
        vlcRestored = true; positionTrusted = true
        transport.leaveEnd(); lastReport = nil; continuousReport = nil; continuousSeek = nil
        frontSince = CACurrentMediaTime(); frontReported = false
        repeatClock.reset(seconds: start, at: frontSince)
        clock.seconds = start; hold(start); timeMoved()
        vlc.rate = effectiveRate
        vlc.play()
    }

    /// The size VLC's picture is shown at. Points that are not square (a DVD's) make it wider than it is stored.
    func shownSize(of player: VLCMediaPlayer) -> CGSize {
        let stored = player.videoSize
        guard stored.width > 0, stored.height > 0 else { return stored }
        let before = vlcShape.flatMap { $0.stored == stored ? $0 : nil }
        if let before, before.reads > 7 { return before.shown }
        let shape = mpeg?.aspect.map { $0 * stored.height / stored.width } ?? player.media?.pointShape ?? 1
        let shown = CGSize(width: (stored.width * shape).rounded(), height: stored.height)
        vlcShape = (stored, shown, (before?.reads ?? 0) + 1)
        return shown
    }

    // MARK: Where it draws

    /// The view on screen (`VLCSurface`). Every player has a canvas of its own in it: a player on its
    /// way out can still add or remove views, and must not cover the one that follows it.
    func attach(host: UIView, fill: Bool) {
        if vlcFill != fill {
            vlcFill = fill
            for player in vlcPlayers where player.videoFitMode != fitMode { player.videoFitMode = fitMode }
        }
        guard vlcHost !== host else { return }
        vlcHost = host
        for player in vlcPlayers { place(player) }
        if let leaving { place(leaving.player) }
        arrange()
    }
    private var fitMode: VLCMediaPlayer.VideoFitMode { vlcFill ? .larger : .smaller }

    func place(_ player: VLCMediaPlayer) {
        guard let host = vlcHost else { return }
        let canvas = (player.drawable as? VLCDrawableView) ?? VLCDrawableView(frame: host.bounds)
        if canvas.superview !== host { host.insertSubview(canvas, at: 0) }
        if player.drawable as? UIView !== canvas { player.drawable = canvas }
    }

    /// From the top: the player in front, the one that just handed over, the next one once it has its
    /// picture. The others are out of sight.
    func arrange() {
        guard vlcHost != nil else { return }
        func canvas(_ player: VLCMediaPlayer?) -> VLCDrawableView? { player?.drawable as? VLCDrawableView }
        UIView.performWithoutAnimation {
            for (index, waiting) in standbys.enumerated() { canvas(waiting.player)?.alpha = index == 0 && waiting.ready ? 1 : 0 }
            if let next = canvas(successor?.player) { next.alpha = 0 }
            for player in [standby?.player, leaving?.player, vlc] {
                guard let view = canvas(player) else { continue }
                if player !== standby?.player { view.alpha = 1 }
                view.superview?.bringSubviewToFront(view)
            }
        }
    }

    /// `next` is the player in front from now on; `old` stops where it is.
    func frontChanged(from old: VLCMediaPlayer, to next: VLCMediaPlayer) {
        old.audio?.isMuted = true
        if old.isPlaying { old.pause() }
        vlc = next
        frontSince = CACurrentMediaTime(); frontReported = false
        transport.leaveEnd(); heldAt = nil; buffering = false; clockHold = nil
        lastReport = nil; continuousReport = nil; continuousSeek = nil
        frameBusy = false; frameToken &+= 1; scrubLanded = nil; scrubInFlight = nil
        setWaiting(false); setSeeking(false)
        updateSeekability(next)
    }

    // MARK: Letting go

    func release(_ player: VLCMediaPlayer) {
        let input = inputs.removeValue(forKey: ObjectIdentifier(player))
        input?.repeated?.retire()
        (player.drawable as? VLCDrawableView)?.removeFromSuperview()
        VLCRetirement.retire(player, stream: input?.stream)
    }

    func teardownVLC() {
        confirmedLocalIndex = false; vlcChoicesToRestore = nil; retrack?.cancel(); retrack = nil
        repeatClock.reset()
        clearRepeatMovie()
        holdingTurn = false
        dropSuccessor(); finishLeaving(); dropStandbys(restoreOwnLoop: false)
        vlcStartedAt = nil; resumeLatency = 0.045; openCost = 0.35
        frameToken &+= 1; clockHold = nil; setWaiting(false); setSeeking(false)
        if let vlc { release(vlc) }
        teardownTracks()
        vlc = nil; loopApplied = nil; lastReport = nil; frontReported = false
        frameBusy = false; scrubTarget = nil; scrubLanded = nil; scrubInFlight = nil; heldAt = nil
        inputs.values.forEach { $0.retire() }; inputs.removeAll()
        forgetVLCTracks()
    }

    /// VLC failed after playing (a read error, a decoder that gave up): a fresh player opens the
    /// file again where it was. Only repeated failures reach the person.
    func recoverVLC() -> Bool {
        guard vlcHasPlayed, recoveries < 3, !stopped else { return false }
        recoveries += 1
        restoreSeconds = seconds
        let failedContinuous = continuousRepeat
        teardownVLC(); repeated.attempted = failedContinuous; startVLC()
        return true
    }
}
