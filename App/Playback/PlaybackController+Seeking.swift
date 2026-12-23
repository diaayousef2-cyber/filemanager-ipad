import AVFoundation
import VLCKit
import FileManagerCore

/// Seeks, scrubbing, frames, and the clock that follows them.
extension PlaybackController {
    // MARK: Clock

    /// Shows `seconds` until the player reports being there (for a second at most).
    func hold(_ seconds: Double) { clockHold = (seconds, CACurrentMediaTime() + 1) }

    /// What depends on the time shown: the caption, the chapter, what comes next.
    func timeMoved() { updateSubtitle(); updateChapter(); updateEnding() }

    /// A time the player reported, in the media: shown, unless a finger is on the timeline or a
    /// place just asked for is still on its way. Both end by themselves, so the clock never stays
    /// behind.
    @discardableResult func report(_ media: Double) -> Bool {
        guard media.isFinite, !stopped, !scrubbing, seeks.queue.inFlight == nil, !replacingForSeek else { return false }
        let now = CACurrentMediaTime()
        if let held = clockHold {
            let tolerance = max(0.08, Double(effectiveRate) * 0.32)
            if abs(media - held.seconds) > tolerance, now < held.until { return false }
            clockHold = nil
        }
        setSeeking(false)
        let value = duration > 0 ? min(duration, max(0, media)) : max(0, media)
        if value != clock.seconds { clock.seconds = value; timeMoved() }
        return true
    }

    var canMeasureDrift: Bool {
        guard timelineRate > 0, seekable, !stopped, seeks.queue.inFlight == nil, !replacingForSeek,
              positionTrusted, clockHold == nil, duration > 0 else { return false }
        if usingVLC {
            guard !buffering, let lastReport else { return false }
            return CACurrentMediaTime() - lastReport.at <= 0.35
        }
        return player?.timeControlStatus == .playing
    }

    /// Only visible timeline controls call this at display cadence. Apple exposes
    /// the actual player clock, including stalls and turns within a composition.
    /// VLC time is cached, so advance only briefly from its last accepted event.
    func timelinePosition() -> Double {
        guard timelineRate > 0, seeks.queue.inFlight == nil, !replacingForSeek, clockHold == nil, positionTrusted else { return seconds }
        if usingVLC {
            guard let report = lastReport else { return seconds }
            // A repeated clip is not projected through its turn before VLC itself reports it: that
            // would reset the slider early, then bounce back to the last frame on a delayed sample.
            let end = vlc.flatMap { input(of: $0).period } ?? loopApplied?.end ?? duration
            return LoopTiming.projected(seconds: report.seconds, age: CACurrentMediaTime() - report.at, rate: timelineRate, end: end)
        }
        guard player?.currentItem === currentItem else { return seconds }
        return playerSeconds ?? seconds
    }

    /// True for the last seconds of an item that ends (it neither loops nor is a short clip).
    private func updateEnding() {
        let left = (duration - seconds) / Double(max(0.25, effectiveRate))
        let soon = duration >= 60 && left <= 12 && loopApplied == nil && loop?.complete != true && !scrubbing
        assign(\.endsSoon, soon)
    }

    // MARK: Scrubbing

    func beginScrub() {
        guard !scrubbing, !stopped, duration > 0 else { return }
        previewFrame = nil
        scrubOrigin = timelinePosition()
        if scrubOrigin != seconds { clock.seconds = scrubOrigin }
        cancelBuild(); cancelSwitch()
        transport.beginScrub(); scrubRate = 1
        player?.pause()
        cancelTurn()
        MediaSession.shared.changed(self)
        // VLC stays paused while dragging: each new picture under the finger is sought and drawn
        // with a frame step, one at a time (the newest place next), so it never plays on by
        // itself. Its own loop is off meanwhile (it would pull the picture back to A).
        if let vlc {
            vlc.audio?.isMuted = true; scrubLanded = nil; scrubInFlight = nil
            if vlc.isPlaying { vlc.pause() }
            syncOwnLoop(vlc)
        }
    }

    /// The end of a VLC drag: its speed, sound and own loop as before.
    func leaveVLCScrub(_ vlc: VLCMediaPlayer) {
        vlc.rate = effectiveRate; vlc.audio?.isMuted = muted
        syncOwnLoop(vlc)
    }

    /// Dragging the timeline or the picture: the picture itself follows.
    func scrub(to target: Double, rate: Double) {
        if !scrubbing { beginScrub() }
        guard scrubbing else { return }
        // In 1 % steps and only on change: everything observing the controller redraws on a publish.
        assign(\.scrubRate, rate.isFinite ? min(1, max(0.01, (rate * 100).rounded() / 100)) : 1)
        seek(target)
    }

    func endScrub() {
        guard scrubbing else { return }
        transport.endScrub(); assign(\.scrubRate, 1)
        // The final exact seek supersedes an expensive approximate preview now,
        // without blocking behind its watchdog.
        if seeks.queue.inFlight != nil { seeks.cancel(decoder: true) }
        // The newest place still waiting for its turn is sought now, below.
        if scrubTarget != nil || scrubInFlight != nil { scrubLanded = nil }
        scrubTarget = nil; scrubInFlight = nil
        if let vlc { leaveVLCScrub(vlc) }
        seek(seconds)
        if !seeks.busy && !replacingForSeek { finishSeek() }
        intent?(.seek(seconds))
        notePosition()
    }

    // MARK: Seeking

    /// A saved group on the shelf receives synchronized seeks without opening a
    /// decoder just to move its future start position.
    @discardableResult func setDeferredStageSeek(to requested: Double) -> Bool {
        guard !transport.started, !stopped, requested.isFinite else { return false }
        hasDeferredStageSeek = true; restoreSeconds = max(0, requested); clock.seconds = restoreSeconds
        return true
    }

    /// A playing decoder continues through ordinary seeks. Only a paused scrub
    /// needs an explicit resume when its final seek finishes.
    func go(to target: Double, user: Bool = true) {
        guard duration > 0, !stopped, target.isFinite else { return }
        seek(target)
        if user { intent?(.seek(seconds)) }
    }

    /// Where a seek to `time` lands: past an A–B loop's end at its start, at a repeating item's
    /// very end at its start (while dragging, the finger decides).
    func targetFor(_ time: Double) -> Double {
        let target = min(duration, max(0, time))
        guard !scrubbing, let loop = loopApplied ?? wantedLoop() else { return target }
        // Paused, a repeating item stays exactly where it was put, its very end included (its
        // last picture): it starts over only when it plays. VLC does not turn its own loop while
        // paused; a loop's timeline (Apple's decoder) holds its end a millisecond inside.
        if loop.full, transport.intent == .paused { return usingVLC ? target : min(target, max(loop.start, loop.end - 0.001)) }
        return LoopTiming.target(target, start: loop.start, end: loop.end, full: loop.full)
    }

    func seek(_ requested: Double) {
        guard !stopped, requested.isFinite, duration > 0 else { return }
        let target = targetFor(requested)
        if let vlc { seekFront(vlc, to: target); return }
        moveClock(to: target)
        // A switch on its way, or a place this copy cannot show (before where it begins): the right
        // copy is built to begin there and takes over at once.
        let time = timeline.map { $0.time(of: target) } ?? target
        if scrubbing, file.entry.kind == .video, frameRate > 0, let time {
            let frame = FrameMath.frame(at: time, fps: fps)
            guard previewFrame != frame else { return }
            previewFrame = frame
        }
        if !scrubbing {
            if time == nil || !copyHolds {
                rebuildNative(at: target)
                return
            }
            cancelBuild(); cancelSwitch()
        }
        guard let time, let player else { return }
        seeks.seek(player, to: time); setSeeking(true)
    }

    private func moveClock(to target: Double) {
        if clock.seconds != target { clock.seconds = target }
        hold(target); timeMoved()
        cancelTurn(); lastReport = nil; continuousReport = nil
    }

    /// Exact when the finger lifts. While it drags, the picture has to keep up with it: files with
    /// sparse key frames (common in saved streams) show a nearby key frame instead — and never one
    /// from across a loop's turn.
    func previewTolerance(at target: Double) -> (before: Double, after: Double) {
        guard scrubbing, !exactSeeking else { return (0, 0) }
        let slack = seeks.queue.slack(duration: duration, streamed: streamed)
        let around = timeline?.segment(at: target) ?? 0...max(target, duration)
        return (max(0, min(slack, target - around.lowerBound)), max(0, min(slack, around.upperBound - target - 1 / Double(LoopTimeline.timescale))))
    }

    /// The last seek asked for is over. While a finger drags, the next one comes from the finger.
    func seekSettled(finished: Bool) {
        guard !stopped, !scrubbing else { setSeeking(false); return }
        // Success or a genuine cancellation: show the verified decoder
        // time. A cancelled final scrub stays paused, never plays old audio.
        if !finished { transport.seekFailed() }
        clockHold = nil
        if let time = playerSeconds { report(time) }
        setSeeking(false)
        finishSeek()
        MediaSession.shared.timeChanged(self)
    }

    func invalidateSeek() { seeks.cancel(); setSeeking(false) }

    /// A seek to a time of the copy playing (a loop's timeline), showing `media`.
    func seekItem(to time: Double, media: Double, resume: Bool) {
        guard let player, !stopped else { return }
        transport.leaveEnd()
        clock.seconds = media; hold(media); timeMoved()
        seeks.seek(player, to: time); setSeeking(true)
        if resume, transport.wantsPlay, !suspended, player.rate == 0 { player.playImmediately(atRate: effectiveRate) }
    }

    func finishSeek() { if transport.resumesAfterSeek, !replacingForSeek, !scrubbing, seeks.queue.inFlight == nil { play(user: false) } }

    static func time(_ seconds: Double) -> CMTime { SeekDriver.time(seconds) }

    // MARK: Frames

    var fps: Double { FrameMath.fps(frameRate) }
    var currentFrame: Int { FrameMath.frame(at: seconds, fps: fps) }
    var frameCount: Int { FrameMath.count(duration: duration, fps: fps) }

    /// Shows frame `frame` (paused), exactly.
    func go(toFrame frame: Int) {
        guard duration > 0, !stopped else { return }
        pause(user: false)
        seek(FrameMath.time(ofFrame: frame, fps: fps, duration: duration))
        intent?(.seek(seconds))
    }

    /// Moves `count` frames by exact seeks (the clock moves at once, so quick steps add up); VLC,
    /// whose seeks land near key frames, steps forward with its own decoder.
    func stepFrames(_ count: Int) {
        guard count != 0 else { return }
        if usingVLC, count == 1 { step(1) } else { go(toFrame: currentFrame + count) }
    }

    func step(_ direction: Int, user: Bool = true) {
        pause(user: false); heldAt = nil
        clockHold = nil
        if let vlc { if direction > 0 { vlc.gotoNextFrame() } else { vlc.gotoPreviousFrame() } }
        else if let item = player?.currentItem, direction > 0 ? item.canStepForward : item.canStepBackward {
            item.step(byCount: direction)
            if let time = playerSeconds { report(time) }
        }
        if user { intent?(.step(direction)) }
    }

    // MARK: VLC seeks

    static func vlcTime(_ seconds: Double) -> VLCTime {
        // VLCKit converts milliseconds to signed microseconds internally.
        let value = seconds.isFinite ? min(Double(Int64.max / 1_000 - 1), max(0, seconds * 1_000)) : 0
        return VLCTime(number: NSNumber(value: Int64(value.rounded())))
    }

    private func seekFront(_ vlc: VLCMediaPlayer, to target: Double) {
        if target + 0.0005 < input(of: vlc).origin {
            // A prepared segment cannot seek before its physical start. Switch
            // back to the original input once, retaining the latest user intent.
            restoreSeconds = target; clock.seconds = target; timeMoved()
            let choices = (audio: audioChoice, subtitle: subtitleChoice)
            teardownVLC()
            vlcChoicesToRestore = choices
            startVLC(absoluteRestore: true)
            return
        }
        if !vlc.isSeekable {
            if !vlcRestored && streamURL == nil {
                // A second drag/jump supersedes the pending restore while
                // the replacement local decoder is still opening.
                restoreSeconds = target; clock.seconds = target; hold(target); timeMoved()
                return
            }
            if !scrubbing {
                clockHold = nil
                if let value = vlc.time.value?.doubleValue { report(mediaTime(value / 1000, player: vlc)) }
                finishSeek()
            }
            return
        }
        moveClock(to: target)
        if playing, !scrubbing, let loop = loopApplied, loop.full,
           standby == nil, standbyWanted(loop), seamlessAllowed { cueStandby(at: loop.start) }
        let still = transport.intent == .paused
        if !scrubbing, still {
            heldAt = target
            syncOwnLoop(vlc)
        }
        if scrubbing {
            // The picture follows the finger: the newest place, a new picture at a time.
            scrubTarget = target; seekScrub(vlc)
            return
        }
        // Only skip a seek if the decoder confirmed the requested picture.
        // An outstanding frame step can still belong to the preceding jump.
        let landed = scrubLanded.map { sameFrame($0, target) } == true && closeToFrame(vlc, target)
        scrubLanded = nil
        if !landed { seekVLC(vlc, to: target); setSeeking(true) }
        if still {
            if vlc.isPlaying { vlc.pause() }
            if !landed { showFrame(vlc) }
            verifyPausedFrame(vlc, target: target)
        } else { heldAt = landed ? target : nil }
        finishSeek()
        MediaSession.shared.timeChanged(self)
    }

    func seekVLC(_ player: VLCMediaPlayer, to target: Double) {
        let input = input(of: player), mapped: Double
        if let period = input.period {
            mapped = min(target, max(0, period - 0.001))
            continuousReport = nil
            continuousSeek = (mapped, CACurrentMediaTime() + 1)
        } else { mapped = max(0, target - input.origin) }
        if player === vlc {
            seekSince = CACurrentMediaTime()
            if clockFiltered { repeatClock.reset(seconds: continuousRepeat ? mapped : target, at: seekSince) }
        }
        player.time = Self.vlcTime(mapped)
    }

    /// Whether two times show the same picture of this video.
    private func sameFrame(_ a: Double, _ b: Double) -> Bool { FrameMath.frame(at: a, fps: fps) == FrameMath.frame(at: b, fps: fps) }

    /// The newest place of a drag, sought once the last picture is shown. A place on the picture
    /// already sought is skipped: one seek per frame, so a slow drag moves steadily from frame to
    /// frame and never back and forth between two.
    private func seekScrub(_ vlc: VLCMediaPlayer) {
        guard let target = scrubTarget, !frameBusy else { return }
        scrubTarget = nil
        if let landed = scrubLanded, sameFrame(landed, target) { return }
        scrubInFlight = target; heldAt = target
        if vlc.isPlaying { vlc.pause() }
        seekVLC(vlc, to: target)
        showFrame(vlc)
    }

    func closeToFrame(_ player: VLCMediaPlayer, _ target: Double) -> Bool {
        guard let ms = player.time.value?.doubleValue, ms >= 0 else { return false }
        return abs(mediaTime(ms / 1000, player: player) - target) <= max(0.08, 2 / fps)
    }

    /// A jump immediately followed by a pause and a scrub can finish out of order.
    /// Reissue only the current target once the pause settles. A permanently
    /// refused seek reports its real position instead of pinning the slider.
    private func verifyPausedFrame(_ player: VLCMediaPlayer, target: Double, retried: Bool = false) {
        let token = frameToken
        DispatchQueue.main.asyncAfter(deadline: .now() + (retried ? 0.75 : 0.22)) { [weak self, weak player] in
            MainActor.assumeIsolated {
                guard let self, let player, self.vlc === player, self.frameToken == token,
                      self.heldAt == target, !self.scrubbing, !self.playing, !self.stopped else { return }
                self.clockHold = nil
                guard !self.closeToFrame(player, target) else { self.setSeeking(false); return }
                if !retried, player.isSeekable {
                    self.seekVLC(player, to: target)
                    self.showFrame(player)
                    self.verifyPausedFrame(player, target: target, retried: true)
                } else if let ms = player.time.value?.doubleValue, ms >= 0 {
                    let media = self.mediaTime(ms / 1000, player: player)
                    self.heldAt = media
                    self.report(media)
                    MediaSession.shared.timeChanged(self)
                }
            }
        }
    }

    /// A paused VLC picture is drawn by a frame step after a seek.
    func showFrame(_ vlc: VLCMediaPlayer) {
        frameBusy = true; frameToken &+= 1
        let token = frameToken
        vlc.gotoNextFrame()
        // A step that never reports (VLC busy, sound without pictures) frees the next one.
        DispatchQueue.main.asyncAfter(deadline: .now() + (file.entry.kind == .video ? 0.3 : 0.05)) { [weak self] in
            MainActor.assumeIsolated { guard let self, self.frameToken == token, self.frameBusy else { return }; self.frameShown() }
        }
    }

    /// A frame step reported: done, or (the first step only paused a running player) once more.
    func frameShown(_ result: VLCMediaPlayerFrameStepResult? = nil) {
        guard frameBusy else {
            // A step asked for by a person: the clock moves to the picture it drew.
            if result == .success, !playing, !scrubbing, heldAt == nil, let vlc, let ms = vlc.time.value?.doubleValue, ms >= 0 { report(mediaTime(ms / 1000, player: vlc)) }
            return
        }
        if result == .pending, let vlc { vlc.gotoNextFrame(); return }
        frameBusy = false
        if let target = scrubInFlight {
            scrubInFlight = nil
            if result == .success, let vlc, closeToFrame(vlc, target) { scrubLanded = target }
            else { scrubLanded = nil }
        }
        // A drag's newest place waited for this picture.
        if scrubbing, scrubTarget != nil, let vlc { seekScrub(vlc) }
    }
}
