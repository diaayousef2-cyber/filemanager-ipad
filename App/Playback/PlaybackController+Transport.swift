import AVFoundation
import VLCKit
import FileManagerCore

/// Play, pause, and the edits of the picture.
extension PlaybackController {
    func play(user: Bool = true) {
        // The system does not always say that an interruption is over (another app's music): the person does.
        if user, !stopped, transport.suspension.interrupted { MediaSession.shared.playAsked() }
        guard !stopped, !suspended else { return }
        // A scrub whose end never came (its timeline went away under the finger) ends here.
        if scrubbing {
            scrubRate = 1; scrubTarget = nil; scrubLanded = nil; scrubInFlight = nil
            transport.endScrub()
            if let vlc { leaveVLCScrub(vlc) }
        }
        systemPauseAt = nil; preparedOnly = false
        transport.play()
        if duration > 0, seconds >= duration - 0.05, loop?.complete != true, timeline?.back == nil { seek(0) }
        transport.run()
        if user { resumedFrom = nil }
        if usingVLC, successor?.inStep == false {
            // The file is being opened again where it should go on: that player starts by itself.
        } else if let vlc {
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
        } else {
            if timeline == nil, loopApplied != nil { updateBoundary() }
            player?.playImmediately(atRate: effectiveRate); prepareNativeStandby(); prepareBackward(for: loopApplied)
        }
        announce()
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
        if was, !preview { ResumeCenter.shared.flush(for: file.entry, ifOlderThan: 30) }
        announce()
        if user { intent?(.pause) }
    }

    func toggle() { if playing { pause() } else { play() } }

    func replay() {
        guard duration > 0, !stopped else { return }
        transport.leaveEnd()
        if let vlc, vlcHasPlayed, vlc.state == .stopped {
            guard transport.play() else { return }
            transport.run(); reopenVLC(vlc, at: 0); announce(); return
        }
        transport.playAfterSeek(); seek(0); if !scrubbing, !seeks.busy { finishSeek() }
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
        announce()
        filterTask?.cancel()
        guard file.entry.kind == .video, let target = playingAsset, duration > 0, !streamed else { return }
        let captured = edits
        // A queued composition owns the filters it was built with.
        if pending != nil || buildTask != nil { rebuildNative(at: replacingForSeek ? seconds : nil) }
        if target !== asset { composition = nil }
        if captured.visualIdentity {
            composition = nil
            for item in [currentItem, nativeStandby?.player.currentItem] where item?.videoComposition != nil { item?.videoComposition = nil }
            return
        }
        filterTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(150)); try captured.validate(duration: duration)
                let look = try await VideoRendering.composition(asset: target, edits: captured)
                try Task.checkCancellation(); guard !stopped, !usingVLC else { return }
                // Built for the copy playing; a plain copy of the file keeps it for later ones too.
                if target === asset { composition = look }
                for item in [currentItem, nativeStandby?.player.currentItem] where item?.asset === target { item?.videoComposition = look }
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
        announce()
    }
    func applyVLCColors(_ player: VLCMediaPlayer) {
        let enabled = edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1
        if player.adjustFilter.isEnabled != enabled { player.adjustFilter.isEnabled = enabled }
        guard enabled else { return }
        player.adjustFilter.contrast.value = NSNumber(value: edits.contrast)
        player.adjustFilter.brightness.value = NSNumber(value: 1 + edits.brightness); player.adjustFilter.saturation.value = NSNumber(value: edits.saturation)
    }
}
