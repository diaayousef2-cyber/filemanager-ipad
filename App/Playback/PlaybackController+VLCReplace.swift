import AVFoundation
import VLCKit
import FileManagerCore

/// The file opened again behind the picture shown, where the player in front cannot go on: from the
/// endless copy of a clip back to the clip itself, or before the place an A–B pass was opened at
/// (VLC cannot seek before that). It takes over once it has the picture to go on with, so nothing
/// turns black or jumps meanwhile.
extension PlaybackController {
    /// Repeat was turned off (or sound on) while a clip repeats as one endless file: the clip itself
    /// goes on where the endless file will be by the time it is open.
    func leaveRepeat() {
        guard successor == nil else { return }
        let end = repeated.movie?.sourceDuration ?? duration, now = timelinePosition()
        openSuccessor(at: playing ? min(max(now, end - 0.1), now + openCost * Double(effectiveRate)) : now, inStep: playing)
    }

    /// Shows `target`, which lies before the place this pass was opened at.
    func replaceFront(at target: Double) {
        restoreSeconds = target
        clock.seconds = target; hold(target); timeMoved()
        if successor != nil {
            // A finger still moving: only its newest place counts.
            successor?.target = target
            if let waiting = successor, waiting.open, waiting.sought == nil { aimSuccessor() }
        } else { openSuccessor(at: target, inStep: false) }
        setSeeking(true)
    }

    private func openSuccessor(at target: Double, inStep: Bool) {
        guard vlc != nil, !stopped else { return }
        cancelTurn(); dropStandbys(restoreOwnLoop: false)
        // Under a finger any place may come next: opened at the file's start, it can go everywhere.
        let start = scrubbing || target <= 0.05 ? nil : target
        let player = makeVLCPlayer(start: start, paused: true)
        dress(player)
        successor = VLCSuccessor(player: player, target: target, inStep: inStep)
        place(player); arrange()
        player.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak player] in
            MainActor.assumeIsolated { if let self, let player, self.successor?.player === player { self.successorFailed() } }
        }
    }

    func dropSuccessor() {
        guard let gone = successor else { return }
        successor = nil
        release(gone.player)
    }

    /// Opening behind the picture did not work: opened in front, as at the start.
    private func successorFailed() {
        guard let gone = successor else { return }
        dropSuccessor()
        let choices = (audio: audioChoice, subtitle: subtitleChoice), length = repeated.movie?.sourceDuration
        restoreSeconds = gone.inStep ? timelinePosition() : gone.target
        teardownVLC()
        if let length { duration = length }
        vlcChoicesToRestore = choices
        startVLC()
    }

    func successorState(_ player: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        switch state {
        case .paused: player.audio?.isMuted = true; confirmSuccessor(player)
        case .playing: player.audio?.isMuted = true; player.pause()
        case .stopped, .error: successorFailed()
        default: break
        }
    }

    private func confirmSuccessor(_ player: VLCMediaPlayer) {
        guard let waiting = successor, waiting.player === player, !waiting.open, player.state == .paused else { return }
        guard hasPicture(player) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self, weak player] in
                MainActor.assumeIsolated { if let self, let player { self.confirmSuccessor(player) } }
            }
            return
        }
        successor?.open = true
        applyVLCChoices(player)
        aimSuccessor()
    }

    /// Its picture is the one wanted, or it is sought and drawn first (a paused picture is drawn by a
    /// frame step).
    private func aimSuccessor() {
        guard let waiting = successor, waiting.open else { return }
        let origin = input(of: waiting.player).origin
        if abs(origin - waiting.target) <= 0.05 { takeOver(); return }
        guard waiting.target >= origin, waiting.player.isSeekable else { takeOver(); return }
        successor?.sought = waiting.target
        seekVLC(waiting.player, to: waiting.target)
        waiting.player.gotoNextFrame()
        let sought = waiting.target
        // A step that never reports: the picture is there or it is not, playback goes on.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak player = waiting.player] in
            MainActor.assumeIsolated { if let self, let player, self.successor?.player === player, self.successor?.sought == sought { self.takeOver() } }
        }
    }

    func successorFrame(_ player: VLCMediaPlayer, _ result: VLCMediaPlayerFrameStepResult) {
        guard let waiting = successor, waiting.sought != nil else { return }
        // The first step may only have paused it.
        if result == .pending { player.gotoNextFrame() } else { takeOver() }
    }

    private func takeOver() {
        guard let waiting = successor, let old = vlc else { return }
        let next = waiting.player, rate = Double(effectiveRate)
        if waiting.inStep, playing, !waiting.waited {
            // Not there yet: the picture shown plays on until it is.
            let ahead = (waiting.target - timelinePosition()) / rate
            if ahead > 0.004, ahead < 3 {
                successor?.waited = true
                let begin = max(0, ahead - resumeLatency)
                DispatchQueue.main.asyncAfter(deadline: .now() + begin) { [weak self, weak next] in
                    MainActor.assumeIsolated { if let self, let next, self.successor?.player === next { self.takeOver() } }
                }
                return
            }
        }
        successor = nil
        let endless = continuousRepeat, length = repeated.movie?.sourceDuration
        frontChanged(from: old, to: next)
        if endless { clearRepeatMovie(); loopApplied = nil; if let length { duration = length } }
        vlcRestored = true; positionTrusted = true
        let place = scrubbing ? seconds : waiting.target
        if !scrubbing { clock.seconds = place; timeMoved() }
        if transport.wantsPlay, !suspended, !scrubbing {
            next.audio?.isMuted = muted
            lastReport = (place, CACurrentMediaTime())
            next.play()
        } else { heldAt = place }
        repeatClock.reset(seconds: place, at: CACurrentMediaTime())
        leave(old) { $0.syncLoop() }
        arrange()
        syncLoop()
        announceTime()
        // The finger went on while it opened; or it lifted, and playback goes on from here.
        if scrubbing { scrubLanded = waiting.sought ?? place; seek(seconds) }
        else if transport.resumesAfterSeek { heldAt = nil; finishSeek() }
    }
}
