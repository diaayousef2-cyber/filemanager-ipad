import AVFoundation
import VLCKit
import FileManagerCore

/// Play, pause, speed and the edits of the picture.
extension PlaybackController {
    var effectiveRate: Float { boosted ? max(2, rate) : rate }
    /// The speed the timeline's thumb glides at between time reports (0: it stays).
    var timelineRate: Double { playing && !scrubbing && !waiting ? Double(effectiveRate) : 0 }

    func play(user: Bool = true) {
        guard !stopped, !suspended else { return }
        // A scrub whose end never came (its timeline went away under the finger) ends here.
        if scrubbing {
            scrubRate = 1; scrubTarget = nil; scrubLanded = nil; scrubInFlight = nil
            transport.endScrub()
            if let vlc { leaveVLCScrub(vlc) }
        }
        systemPauseAt = nil; preparedOnly = false
        transport.play()
        if duration > 0, seconds >= duration - 0.05, loop?.complete != true { seek(0) }
        transport.run()
        if user { resumedFrom = nil }
        if let vlc {
            frameToken &+= 1; frameBusy = false
            // Stopped at the end: VLC plays on only by opening the file again.
            if vlcHasPlayed, vlc.state == .stopped { reopenVLC(vlc, at: seconds < duration - 0.05 ? seconds : 0) }
            else {
                if clockFiltered { repeatClock.reset(seconds: continuousRepeat ? repeatClock.seconds : seconds, at: CACurrentMediaTime()) }
                if let held = heldAt { seekVLC(vlc, to: held) }
                vlc.rate = effectiveRate; vlc.play()
            }
            heldAt = nil
            // Resume can be followed by a jump straight to the last seconds.
            // Start warming now, without first arming a competing rewind.
            syncLoop()
        } else { player?.playImmediately(atRate: effectiveRate) }
        MediaSession.shared.changed(self)
        if user { intent?(.play) }
    }

    func pause(user: Bool = true, preservingSuspension: Bool = false) {
        systemPauseAt = nil
        let was = playing
        if was, !usingVLC, let time = playerSeconds { report(time) }
        if was, continuousRepeat {
            // Snapshot the projected current frame rather than displaying
            // the previous callback's old slider value until pause settles.
            let time = timelinePosition()
            if time.isFinite { clock.seconds = time; timeMoved() }
        }
        transport.pause(keepingResume: preservingSuspension)
        player?.pause(); vlc?.pause()
        assign(\.boosted, false)
        cancelTurn(); lastReport = nil; continuousReport = nil
        notePosition()
        // Quick pauses and plays do not each write the positions; closing and leaving the app do.
        if was { ResumeCenter.shared.flush(for: file.entry, ifOlderThan: 30) }
        MediaSession.shared.changed(self)
        if user { intent?(.pause) }
    }

    func toggle() { if playing { pause() } else { play() } }

    func replay() {
        guard duration > 0, !stopped else { return }
        transport.leaveEnd()
        if let vlc, vlcHasPlayed, vlc.state == .stopped {
            guard transport.play() else { return }
            transport.run(); reopenVLC(vlc, at: 0); MediaSession.shared.changed(self); return
        }
        transport.playAfterSeek(); seek(0); if !scrubbing, !seeks.busy { finishSeek() }
    }

    /// A speed chosen by a person is remembered for this file.
    func setRate(_ value: Float, user: Bool = true) {
        guard !stopped, value.isFinite else { return }
        let position = timelinePosition()
        rate = min(3, max(0.25, value))
        changeSpeed(at: position)
        MediaSession.shared.changed(self)
        if user { rememberChoices(); intent?(.rate(rate)) }
    }

    private func changeSpeed(at position: Double) {
        guard playing else { return }
        if let vlc {
            cancelTurn()
            vlc.rate = effectiveRate
            if clockFiltered { repeatClock.reset(seconds: continuousRepeat ? repeatClock.seconds : position, at: CACurrentMediaTime()) }
            continuousReport = nil
            if lastReport != nil { lastReport = (position, CACurrentMediaTime()); if !continuousRepeat { scheduleTurn() } }
        } else { player?.rate = effectiveRate }
    }

    /// Holding a finger on the video plays at 2× until it lifts.
    func setBoost(_ value: Bool) {
        guard !stopped, boosted != value else { return }
        let position = timelinePosition()
        boosted = value
        changeSpeed(at: position)
        MediaSession.shared.timeChanged(self)
    }

    /// Seeks by `delta` seconds as one user action (buttons, keys, double-tap).
    func jump(_ delta: Double) {
        guard duration > 0 else { return }
        go(to: seconds + delta)
    }

    // MARK: Edits

    func applyEdits() {
        guard !stopped else { return }
        if usingVLC { applyVLCColors(); return }
        player?.isMuted = muted
        MediaSession.shared.changed(self)
        filterTask?.cancel()
        guard file.entry.kind == .video, let target = playingAsset, duration > 0, !streamed else { return }
        let captured = edits
        // A queued composition owns the filters it was built with.
        if pending != nil || buildTask != nil { rebuildNative(at: replacingForSeek ? seconds : nil) }
        if target !== asset { composition = nil }
        if captured.visualIdentity {
            composition = nil
            if currentItem?.videoComposition != nil { currentItem?.videoComposition = nil }
            return
        }
        filterTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150)); try captured.validate(duration: duration)
                let look = try await VideoRendering.composition(asset: target, edits: captured)
                try Task.checkCancellation(); guard !stopped, !usingVLC else { return }
                // Built for the copy playing; a plain copy of the file keeps it for later ones too.
                if target === asset { composition = look }
                if currentItem?.asset === target { currentItem?.videoComposition = look }
                if !playing, !scrubbing, !seeks.busy, !replacingForSeek, let item = currentItem, item.asset === target {
                    await item.seek(to: item.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    func applyVLCColors() {
        guard let vlc else { return }
        for player in vlcPlayers { applyVLCColors(player) }
        vlc.audio?.isMuted = scrubbing || muted
        if isShortVideoRepeat { syncLoop() }
        MediaSession.shared.changed(self)
    }
    func applyVLCColors(_ player: VLCMediaPlayer) {
        let enabled = edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1
        if player.adjustFilter.isEnabled != enabled { player.adjustFilter.isEnabled = enabled }
        guard enabled else { return }
        player.adjustFilter.contrast.value = NSNumber(value: edits.contrast)
        player.adjustFilter.brightness.value = NSNumber(value: 1 + edits.brightness); player.adjustFilter.saturation.value = NSNumber(value: edits.saturation)
    }
}
