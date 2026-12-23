import AVFoundation
import VLCKit
import FileManagerCore

/// VLC's loops, for every file, length and speed. A short clip that repeats is one endless file
/// (`+VLCRepeat`). Everything else has a second player waiting at the loop's start:
///
/// - It is opened there, silent and paused, so the first picture it decodes is the loop's start:
///   no seek and no frame step whose picture might be another one.
/// - Once it has a picture it lies visible under the one in front. Should VLC take the front's
///   picture away (it does at a file's end), the next pass is already what one sees.
/// - It starts to run a moment before the turn, as long as this file takes to get going, and is
///   shown and heard in the instant the last picture is over. The old one lets go afterwards.
/// - Not ready in time, the last picture is held until it is.
///
/// VLC's own A–B loop, or a seek at the last picture, remain for the rare case that no second
/// player can be opened at all.
extension PlaybackController {
    /// Loops this short are timed on VLC's fast clock, checked against the wall clock.
    static let shortLoop = 3.0
    /// Off only in tests, which then run the second player on clips of every kind.
    static var repeatsInMemory = true

    /// Waiting players work for this item, and there is a decoder to spare.
    private var standbyAllowed: Bool { standbyFailures < 2 && (standby != nil || Self.standbys < Self.standbyLimit) }

    /// A whole clip that repeats and is short enough to be repeated in memory.
    var isShortVideoRepeat: Bool {
        loopApplied?.full == true && duration <= RepeatMovie.longest && file.entry.kind == .video && Self.repeatsInMemory
    }
    private var isShortLoop: Bool {
        guard let loop = loopApplied, file.entry.kind == .video else { return false }
        return loop.end - loop.start <= Self.shortLoop
    }
    /// VLC's interpolated time is checked against the wall clock before it moves anything.
    var clockFiltered: Bool { isShortLoop || continuousRepeat }
    /// Turns are timed to a picture; sound alone to a buffer of a fiftieth of a second.
    private var turnRate: Double { file.entry.kind == .audio ? 50 : frameRate }

    /// Without a second player a short clip stays on one decoder. Drive its seek
    /// from the last picture's display time; libVLC's A–B and EOF handlers
    /// can otherwise both fire, tear down the output and reopen the input.
    private var usesSinglePlayerCut: Bool {
        guard loopApplied?.full == true, isShortLoop, !continuousRepeat, standby == nil, !standbyAllowed, repeated.movie == nil, let vlc else { return false }
        return (confirmedLocalIndex || vlc.isSeekable) && input(of: vlc).origin == 0
    }

    func syncVLCLoop(_ vlc: VLCMediaPlayer, wanted: LoopRange?, cue: Double?) {
        let eligible = wanted?.full == true && duration <= RepeatMovie.longest && file.entry.kind == .video && Self.repeatsInMemory &&
            (repeated.movie?.omitsAudio != true || muted)
        if !eligible {
            if continuousRepeat {
                // The virtual source contains additional passes. On disabling
                // repeat or selecting A-B, return to the original file once.
                let originalDuration = repeated.movie?.sourceDuration ?? duration
                restoreSeconds = min(originalDuration, timelinePosition())
                let choices = (audio: audioChoice, subtitle: subtitleChoice)
                teardownVLC()
                duration = originalDuration
                vlcChoicesToRestore = choices
                // VLC can treat :start-time as a new time origin and report
                // only the remaining length. Restore with an absolute seek
                // on the original input instead.
                startVLC(absoluteRestore: true)
                return
            }
            if repeated.attempted || repeated.movie != nil {
                clearRepeatMovie()
                if let standby, input(of: standby.player).period != nil { dropStandby() }
            }
        }
        let changed = wanted != loopApplied
        if changed { cancelTurn(); if clock.turns != 0 { clock.turns = 0 } }
        loopApplied = wanted
        if continuousRepeat { return }
        if isShortLoop {
            if changed || repeatClock.seconds == nil { repeatClock.reset(seconds: min(duration, seconds), at: CACurrentMediaTime()) }
            if changed { configureShortClock(vlc) }
        } else if changed {
            vlc.timeChangeUpdateInterval = 0.25
            if vlc.minimalTimePeriod != 500_000 { vlc.minimalTimePeriod = 500_000 }
        }
        if eligible {
            if muted != repeated.builtMuted, repeated.movie == nil, repeated.build == nil { repeated.attempted = false }
            prepareRepeatMovie()
        }
        // While the repeated clip is being made, no other player is opened for it.
        if let cue, standbyAllowed, !isShortVideoRepeat || repeated.build == nil {
            if let standby { if standby.cue != cue { cueStandby(at: cue) } }
            else if standbyPossible(at: cue), standbyWanted(wanted) { cueStandby(at: cue) }
        } else if standby != nil { dropStandby() }
        syncOwnLoop(vlc)
        guard changed else { return }
        // B set where playback already is (or past it): back to A now.
        if let wanted, !wanted.full, !scrubbing, seconds >= wanted.end - 0.02 { loopTurn(now: true) }
        else { scheduleTurn() }
    }

    /// VLC's own A–B loop on the player in front, for the loop in place (a whole item: its start to
    /// its end): only while there is no second player. VLC takes the file's end through it as well,
    /// so a looping player never stops there (a stop drops its picture).
    func syncOwnLoop(_ player: VLCMediaPlayer) {
        guard !stopped else { return }
        let id = ObjectIdentifier(player), input = input(of: player)
        let managed = player === vlc && !scrubbing && heldAt == nil && standby == nil && leaving == nil && input.period == nil &&
            !usesSinglePlayerCut && (loopApplied?.start ?? 0) + 0.0005 >= input.origin
        let applied = (managed ? loopApplied : nil).map { loop in
            // B is exclusive. Moving the safety cut past B lets the next scene leak through.
            guard loop.full else { return loop }
            let end = loop.end - min(0.02, (loop.end - loop.start) * 0.05)
            return LoopRange(start: loop.start, end: end, full: true)
        }
        guard input.ownLoop != applied else { return }
        if let applied {
            // VLC goes to A when it does not know where it is (paused after a seek, not yet
            // playing): a player in front that is not running stays where the picture and the
            // clock are. A running one knows its place. Refused until the media is open: tried
            // again at the next report.
            let at = positionTrusted && !player.isPlaying ? seconds : nil
            guard player.setABLoopFrom(Self.vlcTime(applied.start - input.origin), to: Self.vlcTime(applied.end - input.origin)) else { return }
            inputs[id]?.ownLoop = applied
            if let at, at > applied.start + 0.02, at < applied.end - 0.02 { player.time = Self.vlcTime(at - input.origin) }
        } else {
            if player.resetABLoop() { inputs[id]?.ownLoop = nil }
        }
    }

    // MARK: The waiting player

    /// A second player costs a decoder: an A–B loop (or its A alone) gets one as soon as the file
    /// plays; a whole item that repeats only near its end, after a moment of playing — an item
    /// opened and closed again quickly never starts one.
    private func standbyWanted(_ wanted: LoopRange?) -> Bool {
        guard !continuousRepeat, leaving == nil, playing, !scrubbing, !suspended, let started = vlcStartedAt else { return false }
        if isShortVideoRepeat, repeated.movie == nil, repeated.build != nil { return false }
        guard let wanted, wanted.full else { return true }
        // A short item starts its waiting player almost at once: its first turn comes soon.
        return duration - seconds < 10 * Double(max(1, effectiveRate)) &&
            (duration - seconds < 3 * Double(effectiveRate) || CACurrentMediaTime() - started > (duration < 12 ? 0.1 : 1))
    }
    /// The start of a file is reached by opening it; anywhere else needs an index. (Seekability may
    /// briefly disappear while the front player seeks: it says nothing about the second one.)
    private func standbyPossible(at start: Double) -> Bool { start <= 0.001 || confirmedLocalIndex || vlc?.isSeekable == true }

    /// Opens the waiting player for a loop in place (or its A alone) when it is time to.
    func prepareStandby(for loop: LoopRange?, at start: Double) {
        if standby == nil, standbyWanted(loop), standbyAllowed, standbyPossible(at: start) { openStandby(at: start) }
    }
    private func cueStandby(at start: Double) {
        if standby != nil { dropStandby(restoreSafetyLoop: false) }
        openStandby(at: start)
    }

    /// Opens a second, silent player at `start`, paused on its first picture. Its local zero maps
    /// back to `start`.
    func openStandby(at start: Double) {
        guard let vlc, !stopped, standby == nil, let slot = vlcSlots.firstIndex(where: { $0 == nil }) else { return }
        let whole = start <= 0.001
        let player = makeVLCPlayer(start: whole ? nil : start, paused: true, movie: isShortVideoRepeat && whole ? repeated.movie : nil)
        if input(of: player).period != nil { player.timeChangeUpdateInterval = 0.05 }
        else if isShortLoop { configureShortClock(player) }
        player.audio?.isMuted = true
        player.videoFitMode = vlc.videoFitMode
        vlcSlots[slot] = player
        place(player, slot: slot)
        standby = VLCStandby(player: player, cue: start)
        Self.standbys += 1
        applyVLCColors(player); applyVLCSound(player)
        player.play()
        watchStandby()
        syncOwnLoop(vlc)
    }

    /// A waiting player that does not get ready in time is let go: VLC's own loop turns instead
    /// (after two failures in a row, for the rest of this item).
    private func watchStandby() {
        standbyWatch?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.standbyFailed() } }
        standbyWatch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func standbyFailed() {
        guard let waiting = standby, !waiting.ready else { return }
        if input(of: waiting.player).period != nil, !continuousRepeat { repeated.movie = nil } else { standbyFailures += 1 }
        let held = holdingTurn
        dropStandby()
        if held { loopTurn(now: true) } else { syncLoop() }
    }

    func dropStandby(restoreSafetyLoop: Bool = true) {
        standbyWatch?.cancel(); standbyWatch = nil
        disarmTurn(); prerollStart = nil; resumeMeasurement = nil; holdingTurn = false
        guard let player = standby?.player else { return }
        standby = nil; Self.standbys = max(0, Self.standbys - 1)
        release(player)
        // Without a waiting player, VLC's own loop turns exactly at B again.
        if restoreSafetyLoop, let vlc { syncOwnLoop(vlc) }
    }

    func standbyState(_ player: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .paused:
            player.audio?.isMuted = true
            // A pause from before it was started ahead of its turn: nothing to do.
            if !rolling { confirmStandby(player) }
        case .playing:
            player.audio?.isMuted = true
            // Started ahead of its turn, it runs on, hidden and silent, until it takes over.
            // Opened playing after all, it waits paused.
            if !rolling { player.pause() }
        case .stopped, .error: standbyFailed()
        default: break
        }
    }

    /// Ready once it is paused on a picture of its own. The state can precede the creation of the
    /// video output: looked at again every few milliseconds, for as long as the watchdog allows.
    private func confirmStandby(_ player: VLCMediaPlayer) {
        guard let waiting = standby, waiting.player === player, !waiting.ready, player.state == .paused else { return }
        guard file.entry.kind == .audio || (player.hasVideoOut && player.videoSize.width > 0) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self, weak player] in
                MainActor.assumeIsolated { if let self, let player { self.confirmStandby(player) } }
            }
            return
        }
        standby?.ready = true; standbyFailures = 0
        standbyWatch?.cancel(); standbyWatch = nil
        player.audio?.isMuted = true
        // Its tracks are known by now: the same subtitles and audio as the one in front.
        applyVLCChoices(player)
        setFront(frontSlot)
        if holdingTurn { loopTurn(now: false) } else { scheduleTurn() }
    }

    // MARK: The turn

    /// One timer per phase. Keep its deadline across ordinary clock reports.
    /// A discontinuity (seek, automatic wrap, stall, rate change) invalidates
    /// both the deadline and any silent playback started on its behalf.
    var vlcTurnRange: LoopRange? {
        if continuousRepeat, let movie = repeated.movie {
            // The virtual source itself supplies all ordinary repeats. Only
            // its far-off EOF needs the regular prepared handoff.
            return LoopRange(start: 0, end: movie.duration * Double(movie.repeats), full: true)
        }
        return loopApplied
    }

    func scheduleTurn() {
        let now = CACurrentMediaTime(), rate = Double(effectiveRate)
        guard let loop = vlcTurnRange, usesSinglePlayerCut || standby != nil,
              playing, transport.wantsPlay, !scrubbing, !suspended, !holdingTurn,
              !buffering, let sample = continuousRepeat ? continuousReport : lastReport,
              let delay = LoopTiming.turnDelay(end: loop.end, reported: sample.seconds, age: now - sample.at, rate: rate,
                                               length: loop.end - loop.start, fps: turnRate) else {
            if turnDeadline != nil || rolling { cancelTurn() }
            return
        }
        // At a file's end, leave enough of the last picture's time for the screen to change before
        // VLC takes its view down.
        let window = loop.full ? LoopTiming.lastPictureWindow(duration: min(LoopTiming.shortest, loop.end - loop.start), fps: turnRate, rate: rate) : 0
        let end = sample.at + (loop.end - sample.seconds) / rate
        let due = window > 0 ? min(now + delay, end - min(0.025, window * 0.5)) : now + delay
        if let old = turnDeadline, abs(old - due) < 0.008 { return }
        if rolling, let old = turnDeadline, due > old + 0.04 { cancelTurn(); return }
        disarmTurn()
        turnDeadline = due
        let lead = LoopTiming.preroll(length: loop.end - loop.start, rate: rate, fps: turnRate, restart: resumeLatency)
        armTurn(at: rolling || usesSinglePlayerCut ? due : due - lead)
    }

    private func armTurn(at deadline: CFTimeInterval) {
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.turnDue() } }
        turnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - CACurrentMediaTime()), execute: work)
    }

    private func turnDue() {
        turnWork = nil
        guard let due = turnDeadline, !stopped, playing, transport.wantsPlay, !scrubbing, !suspended,
              !buffering, let loop = vlcTurnRange, let front = vlc,
              let sample = continuousRepeat ? continuousReport : lastReport else { cancelTurn(); return }
        let now = CACurrentMediaTime()
        guard now - sample.at < 0.7, now - due < min(0.15, (loop.end - loop.start) / Double(effectiveRate)) else {
            cancelTurn(); return
        }
        if usesSinglePlayerCut {
            if now + 0.001 < due { armTurn(at: due); return }
            disarmTurn()
            // Do not publish a synthetic wrap. The first actual in-range
            // sample from this seek is what moves the slider back to zero.
            continuousReport = nil; lastReport = nil; clockHold = nil
            seekVLC(front, to: loop.start)
            loopTurned(whole: true)
            return
        }
        guard let waiting = standby else { cancelTurn(); return }
        if !waiting.ready {
            if due > now { armTurn(at: due); return }
            // Not there yet (a start far from a key frame, a very short loop): a seek would have to
            // decode the same way again. The last picture stays until the next pass can begin.
            disarmTurn(); holdingTurn = true
            front.audio?.isMuted = true; front.pause()
            return
        }
        if due - now > 0.004 {
            if !rolling {
                prerollStart = (loop.start, now)
                waiting.player.audio?.isMuted = true
                if waiting.player.rate != effectiveRate { waiting.player.rate = effectiveRate }
                waiting.player.play()
            }
            armTurn(at: due)
            return
        }
        loopTurn(now: false)
    }

    private func disarmTurn() {
        turnWork?.cancel(); turnWork = nil; turnDeadline = nil
    }

    func cancelTurn() {
        resumeMeasurement = nil
        disarmTurn()
        if holdingTurn { holdingTurn = false; vlc?.audio?.isMuted = scrubbing || muted }
        // Its first picture is gone: another one is opened for the turn that will come.
        if rolling { prerollStart = nil; dropStandby(restoreSafetyLoop: !continuousRepeat) }
    }

    /// The loop's turn: the waiting player takes over. Without one, VLC's own loop turns by itself;
    /// `now` (B set behind playback, or no waiting player at all) goes back by a seek at once.
    func loopTurn(now: Bool) {
        disarmTurn()
        guard !stopped, let vlc, let loop = loopApplied else { return }
        if swapVLC() { loopTurned(whole: loop.full); return }
        if !now { if loop.full { ResumeCenter.shared.finished(file.entry) }; return }
        loopTurned(whole: loop.full)
        transport.leaveEnd(); holdingTurn = false
        if !transport.wantsPlay { seek(loop.start); return }
        heldAt = nil
        if loop.start + 0.0005 < input(of: vlc).origin { seek(loop.start); return }
        seekVLC(vlc, to: loop.start)
        vlc.audio?.isMuted = muted
        clock.seconds = loop.start; hold(loop.start); timeMoved(); lastReport = nil
        if transport.wantsPlay, !suspended, !vlc.isPlaying { vlc.play() }
    }

    /// The waiting player is shown and heard, and the one that reached the end lets go behind it.
    @discardableResult func swapVLC() -> Bool {
        guard let waiting = standby, waiting.ready, let old = vlc, let loop = vlcTurnRange ?? loopApplied,
              let slot = vlcSlots.firstIndex(where: { $0 === waiting.player }) else { return false }
        let next = waiting.player, start = waiting.cue, now = CACurrentMediaTime()
        // It waits for another loop than the one in place, or ran ahead too far to be its start:
        // VLC's raw time can be a future decoder timestamp once it plays, so the wall clock says.
        let ahead = prerollStart.map { max(0, now - $0.at) } ?? 0
        let most = LoopTiming.preroll(length: loop.end - loop.start, rate: Double(effectiveRate), fps: turnRate, restart: resumeLatency) + 0.12
        guard abs(start - loop.start) < 0.001, ahead <= most else {
            if rolling { cancelTurn() } else { dropStandby(); prepareStandby(for: loopApplied, at: loop.start) }
            return false
        }
        disarmTurn()
        standbyWatch?.cancel(); standbyWatch = nil
        let began = prerollStart?.at
        prerollStart = nil; resumeMeasurement = began; holdingTurn = false
        old.audio?.isMuted = true
        next.audio?.isMuted = muted
        if transport.wantsPlay, !suspended, began == nil {
            if next.rate != effectiveRate { next.rate = effectiveRate }
            next.play()
        }
        if old.state == .playing { old.pause() }
        vlc = next; standby = nil; Self.standbys = max(0, Self.standbys - 1)
        if let period = input(of: next).period, duration != period {
            duration = period
            loopApplied = LoopRange(start: 0, end: period, full: true)
        }
        frontSince = CACurrentMediaTime()
        if continuousRepeat { repeatClock.reset(seconds: start, at: frontSince) }
        else { repeatClock.reset(seconds: start, at: max(began ?? now, frontSince - 0.2)) }
        updateSeekability(next)
        transport.leaveEnd(); heldAt = nil; buffering = false
        frameBusy = false; frameToken &+= 1
        setWaiting(false)
        clock.seconds = start; clockHold = nil; timeMoved()
        lastReport = (start, CACurrentMediaTime())
        continuousReport = continuousRepeat ? lastReport : nil
        MediaSession.shared.timeChanged(self)
        // A long item prepares its next turn only near its end, an endless one not for an hour.
        let soon = !continuousRepeat && (loopApplied?.full != true || duration <= 20 * Double(max(1, effectiveRate)))
        leave(old, reopeningAt: soon ? start : nil)
        setFront(slot)
        syncOwnLoop(next)
        return true
    }

    // MARK: The player that handed over

    /// Keeps `player` and the picture it stopped at behind the one now in front, then lets it go
    /// and prepares the next turn: never three decoders for longer than that moment.
    private func leave(_ player: VLCMediaPlayer, reopeningAt start: Double?) {
        finishLeaving()
        if let slot = vlcSlots.firstIndex(where: { $0 === player }) { vlcSlots[slot] = nil }
        let length = loopApplied.map { ($0.end - $0.start) / Double(effectiveRate) } ?? 1
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.finishLeaving()
                guard let start, let loop = self.loopApplied, loop.start == start else { return }
                self.prepareStandby(for: loop, at: start); self.scheduleTurn()
            }
        }
        leaving = (player, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + min(0.15, max(0.03, length * 0.08)), execute: work)
    }

    func finishLeaving() {
        guard let gone = leaving else { return }
        leaving = nil; gone.work.cancel()
        release(gone.player)
    }
}
