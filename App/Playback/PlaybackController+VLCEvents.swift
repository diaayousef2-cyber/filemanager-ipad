import AVFoundation
import VLCKit
import FileManagerCore

/// What VLC's players report, each its own, sorted here: the one in front, one waiting, or the one
/// about to take its place.
extension PlaybackController {
    func vlcState(_ state: VLCMediaPlayerState, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped else { return }
        #if DEBUG
        if vlcLoopTrace != nil { traceVLCCallback("native-state", from: id, at: measuredAt, detail: "eventState=\(state.rawValue)", nativeState: true) }
        #endif
        if let vlc, ObjectIdentifier(vlc) == id {
            guard measuredAt >= frontSince else { return }
            if state == .paused && vlc.isPlaying { return }
            if state == .stopped && vlc.state != .stopped { return }
            if state == .stopping && vlc.state != .stopping && vlc.state != .stopped { return }
            frontState(vlc, state)
        } else if let player = standbys.first(where: { ObjectIdentifier($0.player) == id })?.player {
            if state == .paused && player.isPlaying { return }
            standbyState(player, state)
        } else if let player = successor?.player, ObjectIdentifier(player) == id {
            if state == .paused && player.isPlaying { return }
            successorState(player, state)
        }
    }

    func vlcLength(_ milliseconds: Int64, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        guard !stopped, milliseconds > 0, let vlc, ObjectIdentifier(vlc) == id, measuredAt >= frontSince else { return }
        guard input(of: vlc).period == nil else { loadVLCTracks(); return }
        let length = Double(milliseconds) / 1000 + input(of: vlc).origin
        if length.isFinite, length > 0, abs(length - duration) > 0.002 { boundStoredLoop(to: length); duration = length; syncLoop() }
        restoreVLCIfReady()
        loadVLCTracks()
    }

    func vlcFrame(_ result: VLCMediaPlayerFrameStepResult, from id: ObjectIdentifier) {
        guard !stopped else { return }
        if let vlc, ObjectIdentifier(vlc) == id { frameShown(result) }
        else if let player = successor?.player, ObjectIdentifier(player) == id { successorFrame(player, result) }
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
        announceTime()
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
            // (The last picture is held until the next pass can begin: that pause is ours.)
            if !vlc.isPlaying, !holdingTurn { cancelTurn(); lastReport = nil }
        case .stopping:
            // An EOF can arrive before the main queue delivers its deadline.
            // Switch before the outgoing vout is dismantled.
            if transport.wantsPlay, !suspended, !scrubbing, loopApplied?.full == true, standby?.ready == true {
                loopTurn(now: false, cause: "native-stopping")
                return
            }
        case .stopped:
            setWaiting(false)
            guard vlcHasPlayed, !transport.ended else { break }
            // A loop's end that VLC's own loop did not take (it could not be set): the file opens again.
            if transport.wantsPlay, let loop = loopApplied ?? wantedLoop() {
                loopTurned(whole: loop.full)
                if swapVLC(cause: "native-stopped") { announce(); return }
                cancelTurn()
                reopenVLC(vlc, at: loop.start)
                break
            }
            cancelTurn()
            guard transport.wantsPlay, !scrubbing else { break }
            transport.reachEnd(); assign(\.endsSoon, false)
            forgetPosition(); ended?()
        case .error:
            setWaiting(false)
            if recoverVLC() { return }
            dropStandbys(restoreOwnLoop: false)
            transport.pause(keepingResume: true)
            error = "VLC could not decode this file."
        default: break
        }
        if state == .playing { updateSeekability(vlc) }
        // Without an index VLC cannot go to a remembered place: its own clock is the truth.
        if state == .playing, restoreSeconds == 0 || !vlc.isSeekable { positionTrusted = true }
        if state == .playing { syncLoop() }
        announce()
    }

    func vlcBuffering(_ active: Bool, from id: ObjectIdentifier, at measuredAt: CFTimeInterval) {
        #if DEBUG
        if vlcLoopTrace != nil { traceVLCCallback("native-buffer", from: id, at: measuredAt, detail: "active=\(active)", limit: 4) }
        #endif
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id, measuredAt >= max(frontSince, seekSince), buffering != active else { return }
        // At a file's end VLC's own loop begins to seek just before the turn: that one is due now.
        if active, turnImminent { loopTurn(now: false, cause: "native-buffering-near-turn"); return }
        buffering = active
        if clockFiltered { repeatClock.reset(seconds: repeatClock.seconds, at: measuredAt) }
        if active { cancelTurn(); lastReport = nil; continuousReport = nil }
        setWaiting(active && playing)
    }

    func vlcTimeReport(from id: ObjectIdentifier, milliseconds: Double?, at measuredAt: CFTimeInterval) {
        #if DEBUG
        if vlcLoopTrace != nil { traceVLCCallback("native-time", from: id, at: measuredAt, detail: "rawMS=\(milliseconds.map { String($0) } ?? "-")", limit: 4) }
        #endif
        guard !stopped, let vlc, ObjectIdentifier(vlc) == id,
              measuredAt >= max(frontSince, max(seekSince, lastReport?.at ?? 0)) else { return }
        if duration <= 0, input(of: vlc).period == nil, let length = vlc.media?.length.value?.doubleValue, length > 0 {
            boundStoredLoop(to: length / 1000); duration = length / 1000; syncLoop()
        }
        restoreVLCIfReady()
        let size = vlc.videoSize
        if size.width > 0, size.height > 0, size != videoSize { videoSize = size }
        if !pictured, size.width > 0, vlc.hasVideoOut { firstPicture() }
        if !confirmedLocalIndex {
            let previous = seekable
            updateSeekability(vlc)
            if seekable != previous { syncLoop() }
        }
        if (suspended || !transport.wantsPlay) && !frameBusy && vlc.isPlaying { vlc.pause() }
        var sampleTime = milliseconds
        if mpegLength != nil, duration > 0, input(of: vlc).period == nil,
           (milliseconds ?? -1) <= 0, vlc.position > 0, vlc.position <= 1 {
            sampleTime = Double(vlc.position) * max(0, duration - input(of: vlc).origin) * 1000
        }
        guard positionTrusted || restoreSeconds == 0, !scrubbing, !holdingTurn, heldAt == nil,
              !buffering || !playing else { return }
        guard let value = sampleTime, value.isFinite, value >= 0 else {
            repeatClock.discardPhaseLeadCandidate()
            return
        }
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
            if !continuousRepeat, reported > duration + 0.001 {
                repeatClock.discardPhaseLeadCandidate()
                return
            }
            let sample = continuousRepeat ? raw : min(range.end, reported)
            let prepared = !range.full && input(of: vlc).origin > 0
            let shortLocal = range.full && !continuousRepeat && !streamed && range.end <= Self.shortLoop
            guard let accepted = repeatClock.accept(sample, at: measuredAt, rate: Double(effectiveRate), end: range.end,
                                                   start: range.start, mayWrap: input(of: vlc).ownLoop != nil,
                                                   frameTolerance: prepared || shortLocal ? 0.5 / FrameMath.fps(frameRate) : nil,
                                                   recoverSmallPhaseLead: shortLocal) else {
                #if DEBUG
                if let trace = vlcLoopTrace { traceVLCCallback("clock-rejected", from: id, at: measuredAt, detail: "rawMS=\(trace.ms(raw)) sampleMS=\(trace.ms(sample))", limit: 2) }
                #endif
                return
            }
            #if DEBUG
            if let trace = vlcLoopTrace, accepted > seconds {
                traceVLCCallback("filter-advanced", from: id, at: measuredAt, detail: "rawMS=\(trace.ms(raw)) filterAcceptedMS=\(trace.ms(accepted))", limit: 2)
            }
            #endif
            if continuousRepeat { raw = accepted; reported = mediaTime(raw, player: vlc) } else { reported = accepted }
        }
        if continuousRepeat, !playing, let accepted = repeatClock.seconds, continuousSeek == nil,
           abs(raw - accepted) > 0.3 { return }
        let before = clock.seconds
        guard report(reported), playing, !buffering else { return }
        frontReported = true
        if continuousRepeat {
            // The clock stays in original-file coordinates even though VLC
            // reads monotonically through the expanded source.
            if continuousReport?.seconds != raw {
                lastReport = (reported, measuredAt)
                continuousReport = (raw, measuredAt)
                if reported < before - duration / 2 { loopTurned(whole: true) }
            }
            if let movie = repeated.movie, movie.duration * Double(movie.repeats) - raw < 10 * Double(max(1, effectiveRate)),
               standbys.isEmpty, standbyFailures < 2 { openStandby(at: 0) }
            if !standbys.isEmpty { scheduleTurn() }
            return
        }
        if let began = resumeMeasurement, let loop = loopApplied, reported - loop.start >= min(0.25, (loop.end - loop.start) * 0.25),
           measuredAt - began >= min(1, (loop.end - loop.start) / Double(effectiveRate) * 0.5) {
            resumeMeasurement = nil
            // The wall time since play() less what was played. Not from the first report: VLC guesses its
            // time on from the first picture even while that one still stands. (A stall, a seek or
            // another speed drops the measurement.)
            resumeLatency = LoopTiming.restart(resumeLatency, measured: measuredAt - began - (reported - loop.start) / Double(effectiveRate))
        }
        if let previous = lastReport, reported < previous.seconds - 0.01 {
            // VLC went back by itself: at a file's end before our turn (the waiting player takes over
            // now), or because nobody waits.
            if turnImminent { loopTurn(now: false, cause: "native-rewind"); return }
            cancelTurn()
            if let loop = loopApplied { loopTurned(whole: loop.full) }
            announceTime()
        }
        if lastReport?.seconds != reported { lastReport = (reported, measuredAt) }
        if let loop = loopApplied {
            if isShortVideoRepeat { prepareRepeatMovie() }
            if input(of: vlc).ownLoop == nil { syncOwnLoop(vlc) }
            if !loop.full, reported >= loop.end { loopTurn(now: true, cause: "reported-loop-end"); return }
            // Gone back far from the end by hand: nobody has to wait that long.
            if loop.full, !standbys.isEmpty, !rolling, duration - reported > 30 * Double(max(1, effectiveRate)) { dropStandbys() }
            prepareStandbys(for: loop, at: loop.start)
            scheduleTurn()
        } else if let loop, loop.end == nil { prepareStandbys(for: nil, at: min(duration, max(0, loop.start))) }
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
