import UIKit
import AVFoundation
import VLCKit
import FileManagerCore

/// Playback with VLC: its players and what they read, where they draw, and their events.
extension PlaybackController {
    /// Every VLC player of the file: the one in front and the one waiting.
    var vlcPlayers: [VLCMediaPlayer] { [vlc, standby?.player].compactMap { $0 } }

    func input(of player: VLCMediaPlayer) -> VLCInput { inputs[ObjectIdentifier(player)] ?? VLCInput() }

    /// VLC's time as a time of the file.
    func mediaTime(_ raw: Double, player: VLCMediaPlayer) -> Double {
        guard raw.isFinite, raw >= 0 else { return raw }
        let input = input(of: player)
        if let period = input.period { return raw.truncatingRemainder(dividingBy: period) }
        return raw + input.origin
    }

    // MARK: Opening

    func startVLC(movie: RepeatMovie? = nil, absoluteRestore: Bool = false) {
        teardownNative()
        if let movie {
            repeated.movie = movie; repeated.attempted = true; repeated.builtMuted = muted
            duration = movie.duration; loopApplied = wantedLoop(length: movie.duration)
        }
        // Opened at the remembered place: no picture of the file's start first.
        let start = movie == nil && !absoluteRestore && !loopsItself() && loop?.complete != true && restoreSeconds > 0.5 ? restoreSeconds : nil
        let vlc = makeVLCPlayer(start: start, paused: false, movie: movie)
        if movie != nil { vlc.timeChangeUpdateInterval = 0.05 }
        else if duration > 0 && duration <= Self.freshLoop && loopsItself() && file.entry.kind == .video { configureShortClock(vlc) }
        self.vlc = vlc
        frontSince = CACurrentMediaTime()
        repeatClock.reset(seconds: movie != nil ? 0 : nil, at: frontSince)
        vlcSlots = [vlc, nil]; place(vlc, slot: 0); setFront(0)
        vlcRestored = false; vlcHasPlayed = false; buffering = false; positionTrusted = false; continuousSeek = nil
        setWaiting(false)
        if restoreSeconds > 0 { clockHold = (restoreSeconds, CACurrentMediaTime() + 3) }
        applyVLCColors(); applyVLCSound(vlc); updateSpeedRange()
        vlc.rate = effectiveRate
        if !preparedOnly || transport.wantsPlay {
            vlc.play()
            if suspended || !transport.wantsPlay { vlc.pause() }
        }
        transport.opened(); transport.run()
        error = nil
        MediaSession.shared.changed(self)
    }

    /// A VLC player of the file, its events relayed to this controller.
    func makeVLCPlayer(start: Double?, paused: Bool, movie: RepeatMovie? = nil) -> VLCMediaPlayer {
        let player = VLCMediaPlayer()
        player.timeChangeUpdateInterval = 0.25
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
        else if let reader = file.reader {
            let stream = EncryptedInputStream(reader: reader)
            input.stream?.retire(); input.stream = stream
            media = VLCMedia(stream: stream)
        } else if let url = file.url { media = VLCMedia(url: url) }
        else { media = nil }
        if let start, start > 0.001, media != nil {
            input.origin = (start * 1000).rounded() / 1000
            media?.addOption(":start-time=" + String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), input.origin))
        }
        if paused { media?.addOption(":start-paused") }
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
        frontSince = CACurrentMediaTime(); repeatClock.reset(seconds: start, at: frontSince)
        clock.seconds = start; hold(start); timeMoved()
        vlc.rate = effectiveRate
        vlc.play()
    }

    // MARK: Where it draws

    /// A slot's view (`VLCSlotView`). Both players' canvases go into the upper one of the two, so
    /// the one taking over can lie on top of the picture it replaces until its own is there.
    func attach(view: UIView, slot: Int) {
        slotViews[slot] = WeakView(view: view)
        for (index, player) in vlcSlots.enumerated() { if let player { place(player, slot: index) } }
        if let leaving { place(leaving.player, slot: nil) }
    }

    /// `slot` nil: the player that is leaving, under the one in front.
    func place(_ player: VLCMediaPlayer, slot: Int?) {
        guard let host = slotViews[1]?.view ?? slotViews[0]?.view else { return }
        // Retiring VLC outputs can still add or remove subviews. Give each
        // decoder its own canvas so a late teardown cannot cover its successor.
        let canvas = (player.drawable as? VLCDrawableView) ?? VLCDrawableView(frame: host.bounds)
        let alpha: CGFloat = slot == nil || slot == frontSlot ? 1 : 0
        if canvas.alpha != alpha { canvas.alpha = alpha }
        if canvas.superview !== host {
            if slot == frontSlot { host.addSubview(canvas) } else { host.insertSubview(canvas, at: 0) }
        }
        if player.drawable as? UIView !== canvas { player.drawable = canvas }
    }

    /// Shows the slot of the player now in front, in the same instant it takes over.
    func setFront(_ slot: Int) {
        frontSlot = slot
        UIView.performWithoutAnimation {
            for (index, player) in vlcSlots.enumerated() {
                guard let canvas = player?.drawable as? VLCDrawableView else { continue }
                canvas.alpha = index == slot || player === leaving?.player ? 1 : 0
                if index == slot { canvas.superview?.bringSubviewToFront(canvas) }
            }
        }
    }

    // MARK: Letting go

    func release(_ player: VLCMediaPlayer) {
        let input = inputs.removeValue(forKey: ObjectIdentifier(player))
        input?.repeated?.retire()
        (player.drawable as? VLCDrawableView)?.removeFromSuperview()
        VLCRetirement.retire(player, stream: input?.stream)
        if let slot = vlcSlots.firstIndex(where: { $0 === player }) { vlcSlots[slot] = nil }
    }

    func teardownVLC() {
        confirmedLocalIndex = false; vlcChoicesToRestore = nil; retrack?.cancel(); retrack = nil
        repeatClock.reset()
        clearRepeatMovie()
        finishLeaving()
        dropStandby(restoreSafetyLoop: false); vlcStartedAt = nil; resumeLatency = 0.045
        frameToken &+= 1; clockHold = nil; setWaiting(false); setSeeking(false)
        if let vlc { release(vlc) }
        teardownTracks()
        vlc = nil; loopApplied = nil; lastReport = nil
        frameBusy = false; scrubTarget = nil; scrubLanded = nil; scrubInFlight = nil; heldAt = nil
        inputs.values.forEach { $0.retire() }; inputs.removeAll()
        vlcSlots = [nil, nil]; frontSlot = 0
        loadVLCTracksReset()
    }

    /// VLC failed after playing (a read error, a decoder that gave up): a fresh player opens the
    /// file again where it was. Only repeated failures reach the person.
    private func recoverVLC() -> Bool {
        guard vlcHasPlayed, recoveries < 3, !stopped else { return false }
        recoveries += 1
        restoreSeconds = seconds
        let failedContinuous = continuousRepeat
        teardownVLC(); repeated.attempted = failedContinuous; startVLC()
        return true
    }

    // MARK: Events (each player's own, sorted here: the one in front, or the waiting one)

    func vlcState(_ state: VLCMediaPlayerState, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped else { return }
        if let vlc, ObjectIdentifier(vlc) == id {
            guard measuredAt >= frontSince else { return }
            if state == .paused && vlc.isPlaying { return }
            if state == .stopped && vlc.state != .stopped { return }
            if state == .stopping && vlc.state != .stopping && vlc.state != .stopped { return }
            frontState(vlc, state)
        } else if let player = standby?.player, ObjectIdentifier(player) == id {
            if state == .paused && player.isPlaying { return }
            standbyState(player, state)
        }
    }

    func vlcLength(_ milliseconds: Int64, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped, milliseconds > 0, let vlc, ObjectIdentifier(vlc) == id, measuredAt >= frontSince else { return }
        guard input(of: vlc).period == nil else { loadVLCTracks(); return }
        let length = Double(milliseconds) / 1000 + input(of: vlc).origin
        if length.isFinite, length > 0, length != duration { boundStoredLoop(to: length); duration = length; syncLoop() }
        restoreVLCIfReady()
        loadVLCTracks()
    }

    func vlcFrame(_ result: VLCMediaPlayerFrameStepResult, from id: ObjectIdentifier) {
        guard !stopped else { return }
        if let player = standby?.player, ObjectIdentifier(player) == id { standbyFrame(player, result: result) }
        else if let vlc, ObjectIdentifier(vlc) == id { frameShown(result) }
    }

    func updateSeekability(_ player: VLCMediaPlayer) {
        guard player === vlc, !confirmedLocalIndex else { return }
        let available = player.isSeekable
        if available, streamURL == nil { confirmedLocalIndex = true }
        guard available != seekable else { return }
        // Opening, stopping and stopped are lifecycle events, not evidence
        // that a file has no index. Real seek commands still check VLC.
        guard available || (player.state == .playing && !buffering && !scrubbing) else { return }
        seekable = available
        MediaSession.shared.timeChanged(self)
    }

    private func frontState(_ vlc: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .playing:
            let first = !vlcHasPlayed
            vlcHasPlayed = true; setWaiting(false)
            if vlcStartedAt == nil { vlcStartedAt = CACurrentMediaTime() }
            // A drag keeps VLC paused (its frame steps draw the finger's place).
            if !scrubbing { if suspended || !transport.wantsPlay { vlc.pause() } else { transport.run() } }
            else if !frameBusy { vlc.pause() }
            syncOwnLoop(vlc)
            // Tracks often appear only once decoding starts.
            if first {
                loadVLCTracks()
                if let choices = vlcChoicesToRestore {
                    vlcChoicesToRestore = nil
                    audioChoice = choices.audio; subtitleChoice = choices.subtitle
                    applyVLCChoices(vlc)
                }
                rescanVLCTracks()
            }
            // A seek issued during play() can be superseded by the decoder's
            // asynchronous resume. Honor the newest request on the playing edge.
            if !first, transport.wantsPlay, !scrubbing, vlc.isSeekable, let held = clockHold,
               held.until > CACurrentMediaTime(), !closeToFrame(vlc, held.seconds) {
                seekVLC(vlc, to: held.seconds)
            }
        case .opening: setWaiting(true)
        case .paused:
            setWaiting(false)
            if !vlc.isPlaying { cancelTurn(); lastReport = nil }
        case .stopping:
            // An EOF can arrive before the main queue delivers its deadline.
            // Switch before the outgoing vout is dismantled.
            if transport.wantsPlay, !suspended, !scrubbing, loopApplied?.full == true, standby?.phase == .ready {
                loopTurn(now: false)
                return
            }
        case .stopped:
            setWaiting(false)
            guard vlcHasPlayed, !transport.ended else { break }
            // A loop's end that VLC's own loop did not take (it could not be set): the file opens again.
            if transport.wantsPlay, let loop = loopApplied ?? wantedLoop() {
                loopTurned(whole: loop.full)
                if swapVLC() { return }
                cancelTurn()
                reopenVLC(vlc, at: loop.start)
                break
            }
            cancelTurn()
            guard transport.wantsPlay, !scrubbing else { break }
            transport.reachEnd(); assign(\.endsSoon, false)
            ResumeCenter.shared.finished(file.entry); ended?()
        case .error:
            setWaiting(false)
            if recoverVLC() { return }
            cancelTurn(); dropStandby()
            transport.pause(keepingResume: true)
            error = "VLC could not decode this file."
        default: break
        }
        if state == .playing { updateSeekability(vlc) }
        // Without an index VLC cannot go to a remembered place: its own clock is the truth.
        if state == .playing, restoreSeconds == 0 || !vlc.isSeekable { positionTrusted = true }
        if state == .playing { syncLoop() }
        MediaSession.shared.changed(self)
    }

    func vlcBuffering(_ active: Bool, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id, measuredAt >= max(frontSince, seekSince), buffering != active else { return }
        buffering = active
        if clockFiltered { repeatClock.reset(seconds: repeatClock.seconds, at: measuredAt) }
        if active { cancelTurn(); lastReport = nil; continuousReport = nil }
        setWaiting(active && playing)
    }

    func vlcTimeReport(from id: ObjectIdentifier, milliseconds: Double?, at measuredAt: CFTimeInterval) {
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id,
              measuredAt >= max(frontSince, max(seekSince, lastReport?.at ?? 0)) else { return }
        if duration <= 0, input(of: vlc).period == nil, let length = vlc.media?.length.value?.doubleValue, length > 0 {
            boundStoredLoop(to: length / 1000); duration = length / 1000; syncLoop()
        }
        restoreVLCIfReady()
        let size = vlc.videoSize
        if size.width > 0, size.height > 0, size != videoSize { videoSize = size }
        let canSeek = vlc.isSeekable
        if !confirmedLocalIndex {
            let previous = seekable
            updateSeekability(vlc)
            if seekable != previous { syncLoop() }
        }
        if (suspended || !transport.wantsPlay) && !frameBusy && vlc.isPlaying { vlc.pause() }
        guard positionTrusted || restoreSeconds == 0, !scrubbing, heldAt == nil,
              !buffering || !playing, let value = milliseconds, value.isFinite, value >= 0 else { return }
        var raw = value / 1000
        if continuousRepeat, let seek = continuousSeek {
            if abs(raw - seek.seconds) > max(0.1, Double(effectiveRate) * 0.32), measuredAt < seek.until { return }
            continuousSeek = nil; continuousReport = nil
        }
        var reported = mediaTime(raw, player: vlc)
        if clockFiltered, playing, !buffering, let range = vlcTurnRange {
            // A prepared input's raw clock is relative to A. Filter in media
            // coordinates, except for the continuous movie's monotonic clock.
            // At an exclusive B, a sample from the frame after B can request
            // a turn only once wall time also permits reaching the boundary.
            if !continuousRepeat, reported > duration + 0.001 { return }
            let sample = continuousRepeat ? raw : min(range.end, reported)
            guard let accepted = repeatClock.accept(sample, at: measuredAt, rate: Double(effectiveRate), end: range.end,
                                                   start: range.start, mayWrap: input(of: vlc).ownLoop != nil,
                                                   frameTolerance: !range.full && input(of: vlc).origin > 0 ? 0.5 / FrameMath.fps(frameRate) : nil) else { return }
            if continuousRepeat { raw = accepted; reported = mediaTime(raw, player: vlc) } else { reported = accepted }
        }
        if continuousRepeat, !playing, let accepted = repeatClock.seconds, continuousSeek == nil,
           abs(raw - accepted) > 0.3 { return }
        let before = clock.seconds
        guard report(reported), playing, !buffering else { return }
        if continuousRepeat {
            // The clock stays in original-file coordinates even though VLC
            // reads monotonically through the expanded source.
            if continuousReport?.seconds != raw {
                lastReport = (reported, measuredAt)
                continuousReport = (raw, measuredAt)
                if reported < before - duration / 2 { loopTurned(whole: true) }
            }
            if let movie = repeated.movie, movie.duration * Double(movie.repeats) - raw < 10 * Double(max(1, effectiveRate)),
               standby == nil, seamlessAllowed { openStandby(at: 0) }
            if standby != nil { scheduleTurn() }
            return
        }
        if let began = resumeMeasurement, let loop = loopApplied, reported > loop.start {
            resumeMeasurement = nil
            // Subtract the time actually played from the wall time since play().
            // A stall, user action or a stale sample must not train the next turn.
            let delay = measuredAt - began - (reported - loop.start) / Double(effectiveRate)
            if (-0.2...0.2).contains(delay) {
                resumeLatency += (max(0, delay) - resumeLatency) * 0.25
            }
        }
        if let previous = lastReport, reported < previous.seconds - 0.01 {
            // The demuxer may already have buffered the old safety turn before
            // resetABLoop. Hand off on that edge instead of waiting another pass.
            if let loop = loopApplied, loop.full, standby?.phase == .ready, previous.seconds > loop.end - Double(effectiveRate),
               reported < min(loop.end * 0.5, Double(effectiveRate)) {
                loopTurn(now: false)
                return
            }
            cancelTurn()
            if let loop = loopApplied { loopTurned(whole: loop.full) }
            MediaSession.shared.timeChanged(self)
        }
        if lastReport?.seconds != reported { lastReport = (reported, measuredAt) }
        if let loop = loopApplied {
            if isShortVideoRepeat { prepareRepeatMovie() }
            if input(of: vlc).ownLoop == nil, standby == nil { syncOwnLoop(vlc) }
            if !loop.full, reported >= loop.end { loopTurn(now: true); return }
            if standby == nil, leaving == nil, canSeek, standbyWanted(loop), seamlessAllowed { cueStandby(at: loop.start) }
            scheduleTurn()
        } else if let loop, loop.end == nil, standby == nil, leaving == nil, canSeek, standbyWanted(nil), seamlessAllowed {
            cueStandby(at: min(duration, max(0, loop.start)))
        }
        notePosition(periodic: true)
    }

    private func restoreVLCIfReady() {
        guard !vlcRestored, let vlc, vlc.isSeekable, duration > 0 else { return }
        vlcRestored = true
        let origin = input(of: vlc).origin
        if restoreSeconds > 0 || origin > 0 {
            // Opened there already (its start time): no second seek, unless
            // a shortened file invalidated the saved start.
            let at = vlc.time.value.map { mediaTime($0.doubleValue / 1000, player: vlc) }
            let startedThere = origin > 0 && abs(origin - restoreSeconds) <= 0.001
            if !startedThere, at.map({ abs($0 - restoreSeconds) > max(0.08, 2 / fps) }) ?? true {
                let target = min(restoreSeconds, duration)
                seekVLC(vlc, to: target); clockHold = (target, CACurrentMediaTime() + 2.5)
                if !transport.wantsPlay { showFrame(vlc); heldAt = target }
            }
        }
        positionTrusted = true
        vlc.rate = effectiveRate
        syncLoop()
    }
}
