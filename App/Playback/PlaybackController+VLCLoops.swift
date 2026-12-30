import AVFoundation
import VLCKit
import FileManagerCore

/// VLC's loops, for every file, length and speed. A short clip that repeats is one endless file
/// (`+VLCRepeat`). Everything else has a second player waiting at the loop's start:
///
/// - It is opened there, silent and paused, so the first picture it decodes is the loop's start:
///   no seek and no frame step whose picture might be another one.
/// - Once it has a picture it lies visible under the one in front, so the next pass is what one
///   sees should the front lose its output.
/// - It starts to run a moment before the turn, as long as this file takes to get going, and is
///   shown and heard in the instant the last picture is over. The old one lets go afterwards.
/// - A loop that comes round faster than a player opens has several of them waiting.
/// - Not ready in time, the last picture is held until it is.
///
/// VLC drops its output, and the screen goes black, only when a file ends without a loop of VLC's
/// own set. The player in front of a loop therefore always has one: past the file's end while
/// somebody waits (it never turns by itself, but it never stops either), and the loop itself
/// where no second player can be opened.
extension PlaybackController {
    /// Loops this short are timed on VLC's fast clock, checked against the wall clock.
    static let shortLoop = 3.0
    /// Off only in tests, which then run the second player on clips of every kind.
    static var repeatsInMemory = true

    /// The player that takes the next turn.
    var standby: VLCStandby? { standbys.first }

    /// A whole clip that repeats and is short enough to be repeated in memory.
    var isShortVideoRepeat: Bool {
        loopApplied?.full == true && duration <= RepeatMovie.longest && file.kind == .video && Self.repeatsInMemory
    }
    private var isShortLoop: Bool {
        guard let loop = loopApplied, file.kind == .video else { return false }
        return loop.end - loop.start <= Self.shortLoop
    }
    /// VLC's interpolated time is checked against the wall clock before it moves anything.
    var clockFiltered: Bool { isShortLoop || continuousRepeat }
    /// Turns are timed to a picture; sound alone to a buffer of a fiftieth of a second.
    private var turnRate: Double { file.kind == .audio ? 50 : frameRate }

    /// `cue`: where a player should wait — the wanted loop's start, or A while B is not set yet.
    func syncVLCLoop(_ vlc: VLCMediaPlayer, wanted: LoopRange?, cue: Double?) {
        let repeats = wanted?.full == true && duration <= RepeatMovie.longest && file.kind == .video && Self.repeatsInMemory &&
            (repeated.movie?.omitsAudio != true || muted)
        if !repeats {
            // The endless file knows nothing else: playback goes on in the file itself.
            if continuousRepeat { leaveRepeat(); return }
            if repeated.attempted || repeated.movie != nil {
                clearRepeatMovie()
                if standbys.contains(where: { input(of: $0.player).period != nil }) { dropStandbys() }
            }
        } else if continuousRepeat, successor != nil { dropSuccessor() }
        let changed = wanted != loopApplied
        if changed { cancelTurn(); if clock.turns != 0 { clock.turns = 0 } }
        loopApplied = wanted
        if continuousRepeat || successor != nil { return }
        if isShortLoop {
            if changed || repeatClock.seconds == nil { repeatClock.reset(seconds: min(duration, seconds), at: CACurrentMediaTime()) }
            if changed { configureShortClock(vlc); for waiting in standbys { configureShortClock(waiting.player) } }
        } else if changed {
            vlc.timeChangeUpdateInterval = 0.25
            if vlc.minimalTimePeriod != 500_000 { vlc.minimalTimePeriod = 500_000 }
        }
        if repeats {
            if muted != repeated.builtMuted, repeated.movie == nil, repeated.build == nil { repeated.attempted = false }
            prepareRepeatMovie()
        }
        if let cue {
            if let standby, standby.cue != cue { dropStandbys(restoreOwnLoop: false) }
            prepareStandbys(for: wanted, at: cue)
        } else { dropStandbys() }
        syncOwnLoop(vlc)
        guard changed else { return }
        // B set where playback already is (or past it): back to A now.
        if let wanted, !wanted.full, !scrubbing, seconds >= wanted.end - 0.02 { loopTurn(now: true, cause: "edited-loop-end") }
        else { scheduleTurn() }
    }

    /// An already prepared short local A-B video has its own physical start at
    /// A. Installing an otherwise redundant native guard immediately after
    /// promotion can seek to input zero again and briefly show pictures before
    /// A. The scheduled turn can own this pass when B is clear of EOF.
    static func usesPreparedABTurnWithoutNativeGuard(input: VLCInput, loop: LoopRange?,
                                                     managed: Bool, guarded: Bool, video: Bool,
                                                     streamed: Bool, duration: Double, rate: Double) -> Bool {
        guard managed, guarded, video, !streamed, input.period == nil, input.ownLoop == nil,
              input.origin.isFinite, input.origin > 0, let loop, !loop.full, loop.back == nil,
              loop.start.isFinite, loop.start >= 0, loop.end.isFinite, loop.end > loop.start,
              duration.isFinite, rate.isFinite, rate > 0,
              abs(input.origin - loop.start) < 0.001, loop.end - loop.start <= Self.shortLoop else { return false }
        // Duration and B are media seconds. Preserve at least half a real
        // second at every speed, and never less than half a media second.
        return duration - loop.end >= max(0.5, 0.5 * rate)
    }

    /// VLC's own A-B loop on the player in front. With somebody waiting its B lies past the file's
    /// end: it only keeps VLC from stopping there, unless the prepared short A-B turn can safely
    /// happen well before EOF. Alone it is the loop itself.
    func syncOwnLoop(_ player: VLCMediaPlayer) {
        guard !stopped else { return }
        let id = ObjectIdentifier(player), input = input(of: player)
        let managed = player === vlc && !scrubbing && heldAt == nil && input.period == nil && (loopApplied?.start ?? 0) + 0.0005 >= input.origin
        let guarded = !standbys.isEmpty || leaving != nil
        if Self.usesPreparedABTurnWithoutNativeGuard(input: input, loop: loopApplied,
                                                      managed: managed, guarded: guarded,
                                                      video: file.kind == .video, streamed: streamed,
                                                      duration: duration, rate: Double(effectiveRate)) {
            #if DEBUG
            if let trace = vlcLoopTrace, trace.noteOmittedABGuard(epoch: frontSince) {
                traceVLCLoop("prepared-ab-guard-omitted", detail: "origin=\(input.origin) end=\(loopApplied?.end ?? 0) duration=\(duration)")
            }
            #endif
            return
        }
        let applied = (managed ? loopApplied : nil).map { loop in
            loop.full || guarded ? LoopRange(start: loop.start, end: max(duration, loop.end) + 3600, full: loop.full) : loop
        }
        guard input.ownLoop != applied else { return }
        if let applied {
            // VLC goes to A when it does not know where it is: a running player gets its loop once it
            // has said so; one that does not run stays where the picture and the clock are. Refused
            // until the media is open: tried again at the next report.
            guard frontReported || !player.isPlaying else { return }
            let at = positionTrusted && !player.isPlaying ? seconds : nil
            guard player.setABLoopFrom(Self.vlcTime(applied.start - input.origin), to: Self.vlcTime(applied.end - input.origin)) else { return }
            inputs[id]?.ownLoop = applied
            #if DEBUG
            traceVLCLoop("native-loop-set", player: player, detail: "start=\(applied.start) end=\(applied.end)")
            #endif
            // When A lies ahead, installing the native loop can jump directly to A.
            // Bound the first clock report from that point, not from the old thumb.
            if isShortLoop, playing, seconds < applied.start {
                repeatClock.reset(seconds: applied.start, at: CACurrentMediaTime())
            }
            if let at, at > applied.start + 0.02, at < applied.end - 0.02 { player.time = Self.vlcTime(at - input.origin) }
        } else if player.resetABLoop() { inputs[id]?.ownLoop = nil }
    }

    // MARK: The waiting players

    /// A second player costs a decoder: an A–B loop (or its A alone) gets one as soon as the file
    /// plays; a whole item that repeats only near its end, after a moment of playing — an item
    /// opened and closed again quickly never starts one.
    private func standbyWanted(_ wanted: LoopRange?) -> Bool {
        guard !continuousRepeat, successor == nil, playing, !scrubbing, !suspended, let started = vlcStartedAt else { return false }
        guard let wanted, wanted.full else { return true }
        let left = duration - seconds, rate = Double(effectiveRate)
        // A short item starts its waiting player almost at once: its first turn comes soon.
        return left < 10 * max(1, rate) && (left < 3 * rate || CACurrentMediaTime() - started > (duration < 12 ? 0.1 : 1))
    }

    /// Players this loop needs waiting so that every turn finds one ready.
    private func standbyDepth(for loop: LoopRange?) -> Int {
        guard let loop, !continuousRepeat, !(isShortVideoRepeat && repeated.movie != nil) else { return 1 }
        return LoopTiming.waiting(length: loop.end - loop.start, rate: Double(effectiveRate), cost: openCost)
    }

    /// Opens what is missing for a loop in place (or its A alone), when it is time to.
    func prepareStandbys(for loop: LoopRange?, at start: Double) {
        guard standbyWanted(loop), standbyFailures < 2 else { return }
        // The start of a file is reached by opening it; anywhere else needs an index. (Seekability may
        // briefly disappear while the front player seeks: it says nothing about the second one.)
        guard start <= 0.001 || confirmedLocalIndex || vlc?.isSeekable == true else { return }
        let depth = standbyDepth(for: loop)
        // The one that just turned lets go first: never three decoders where two are enough.
        guard leaving == nil || depth > 1 else { return }
        while standbys.count < depth {
            guard openStandby(at: start) else { break }
        }
    }

    /// Opens a silent player at `start`, paused on its first picture. Its local zero maps back to `start`.
    @discardableResult func openStandby(at start: Double) -> Bool {
        // All paths share the native/VLC budget, including the direct rollover
        // of a continuous input near its virtual end in vlcTimeReport.
        guard Self.standbyCount < Self.standbyLimit, let vlc, !stopped else { return false }
        let whole = start <= 0.001
        let player = makeVLCPlayer(start: whole ? nil : start, paused: true, movie: isShortVideoRepeat && whole ? repeated.movie : nil)
        if input(of: player).period != nil { player.timeChangeUpdateInterval = 0.05 }
        else if isShortLoop { configureShortClock(player) }
        dress(player)
        standbys.append(VLCStandby(player: player, cue: start, opened: CACurrentMediaTime()))
        Self.standbyCount += 1
        place(player); arrange()
        #if DEBUG
        traceVLCLoop("standby-open", player: player, detail: "cue=\(start) openEpoch=\(vlcLoopTrace?.stamp(standbys.last?.opened) ?? "-")")
        #endif
        player.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak player] in
            MainActor.assumeIsolated { if let self, let player { self.standbyFailed(player, overdue: true) } }
        }
        syncOwnLoop(vlc)
        return true
    }

    /// One that failed or did not get ready in time is let go: after two in a row VLC turns by itself.
    private func standbyFailed(_ player: VLCMediaPlayer, overdue: Bool = false) {
        guard let index = standbys.firstIndex(where: { $0.player === player }), !(overdue && standbys[index].ready) else { return }
        // The endless file did not open: the clip itself is opened from now on.
        if input(of: player).period != nil, !continuousRepeat { repeated.movie = nil } else { standbyFailures += 1 }
        let held = holdingTurn && index == 0
        if index == 0 { disarmTurn(); prerolledAt = nil }
        removeStandby(at: index)
        if held { loopTurn(now: true, cause: "standby-failed-during-hold") } else { syncLoop() }
    }

    private func removeStandby(at index: Int) {
        let gone = standbys.remove(at: index)
        Self.standbyCount = max(0, Self.standbyCount - 1)
        release(gone.player)
    }

    func dropStandbys(restoreOwnLoop: Bool = true) {
        disarmTurn(); prerolledAt = nil; resumeMeasurement = nil
        while !standbys.isEmpty { removeStandby(at: standbys.count - 1) }
        endHold()
        // Without a waiting player, VLC's own loop turns exactly at B again.
        if restoreOwnLoop, let vlc { syncOwnLoop(vlc) }
    }

    func standbyState(_ player: VLCMediaPlayer, _ state: VLCMediaPlayerState) {
        // Started ahead of its turn, it runs on, hidden and silent, until it takes over.
        let running = rolling && standby?.player === player
        #if DEBUG
        traceVLCLoop("standby-state", player: player, detail: "eventState=\(state.rawValue) rolling=\(running)")
        #endif
        switch state {
        case .paused:
            player.audio?.isMuted = true
            if !running { confirmStandby(player) }
        case .playing:
            player.audio?.isMuted = true
            // A queued playing notification can arrive after :start-paused has
            // already paused the player. VLC's pause is queued, so check its live state.
            if !running, player.isPlaying {
                #if DEBUG
                // Causal experiment: allow the native :start-paused operation
                // to settle before submitting another asynchronous pause.
                // Only the forced short local full-repeat fixture, only initial
                // warmup. An unexpected play after ready still takes the normal
                // pause path; the paused-picture gate and watchdog are unchanged.
                if let trace = vlcLoopTrace, trace.omitEarlyFullRepeatStandbyPause,
                   !Self.repeatsInMemory, !continuousRepeat, !streamed, file.kind == .video,
                   let loop = loopApplied, loop.full, loop.back == nil, loop.start == 0,
                   loop.end <= Self.shortLoop, input(of: player).origin == 0,
                   input(of: player).period == nil,
                   let warming = standbys.first(where: { $0.player === player }),
                   !warming.ready, warming.cue == 0 {
                    if trace.noteOmittedStandbyPause(opened: warming.opened) {
                        traceVLCLoop("diagnostic-full-standby-pause-omitted", player: player,
                                     detail: "openEpoch=\(trace.stamp(warming.opened))")
                    }
                    return
                }
                #endif
                player.pause()
            }
        case .stopped, .error: standbyFailed(player)
        default: break
        }
    }

    /// It is paused on a picture of its own.
    func hasPicture(_ player: VLCMediaPlayer) -> Bool {
        player.state == .paused && (file.kind == .audio || (player.hasVideoOut && player.videoSize.width > 0))
    }

    /// The state can precede the creation of the video output: looked at again every few
    /// milliseconds, for as long as the watchdog allows.
    private func confirmStandby(_ player: VLCMediaPlayer) {
        guard let index = standbys.firstIndex(where: { $0.player === player }), !standbys[index].ready, player.state == .paused else { return }
        guard hasPicture(player) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self, weak player] in
                MainActor.assumeIsolated { if let self, let player { self.confirmStandby(player) } }
            }
            return
        }
        standbys[index].ready = true
        openCost += (min(3, CACurrentMediaTime() - standbys[index].opened) - openCost) * 0.5
        player.audio?.isMuted = true
        // Its tracks are known by now: the same subtitles and audio as the one in front.
        applyVLCChoices(player)
        #if DEBUG
        traceVLCLoop("standby-ready", player: player, tracks: true, detail: "cue=\(standbys[index].cue) openEpoch=\(vlcLoopTrace?.stamp(standbys[index].opened) ?? "-")")
        #endif
        arrange()
        guard index == 0 else { return }
        if holdingTurn { loopTurn(now: false, cause: "standby-ready-during-hold") } else { scheduleTurn() }
    }

    // MARK: The turn

    /// The endless file supplies all ordinary repeats itself: only its far-off end is a turn.
    var vlcTurnRange: LoopRange? {
        if continuousRepeat, let movie = repeated.movie {
            return LoopRange(start: 0, end: movie.duration * Double(movie.repeats), full: true)
        }
        return loopApplied
    }

    /// One timer, set from the last time VLC reported and kept across ordinary reports. It does not
    /// wait for a report close to the end: VLC's reports stop while a finger scrolls a list. What
    /// makes the time wrong (a seek, a stall, a pause, another speed) cancels it.
    func scheduleTurn() {
        let now = CACurrentMediaTime(), rate = Double(effectiveRate)
        guard let loop = vlcTurnRange, !standbys.isEmpty, successor == nil,
              playing, transport.wantsPlay, !scrubbing, !suspended, !holdingTurn,
              !buffering, let sample = continuousRepeat ? continuousReport : lastReport,
              let delay = LoopTiming.turnDelay(end: loop.end, reported: sample.seconds, age: now - sample.at, rate: rate,
                                               length: loop.end - loop.start, fps: turnRate) else {
            if turnDeadline != nil || rolling { cancelTurn() }
            return
        }
        // The file must not run out first.
        let margin = loop.full || loop.end > duration - 0.05 ? LoopTiming.endMargin(length: loop.end - loop.start, fps: turnRate, rate: rate) : 0
        let due = min(now + delay, max(now, sample.at + (loop.end - sample.seconds) / rate - margin))
        if let old = turnDeadline {
            if abs(old - due) < 0.008 { return }
            if rolling {
                // It runs already: only a real jump of the clock is worth starting again.
                if abs(old - due) > 0.12 { cancelTurn() }
                return
            }
        }
        #if DEBUG
        let oldDeadline = turnDeadline
        #endif
        disarmTurn()
        turnDeadline = due
        #if DEBUG
        if let trace = vlcLoopTrace, oldDeadline.map({ abs($0 - due) >= 0.02 }) ?? true {
            traceVLCLoop("turn-scheduled", detail: "previous=\(trace.stamp(oldDeadline)) sampleMS=\(trace.ms(sample.seconds)) sampleAt=\(trace.stamp(sample.at))")
        }
        #endif
        armTurn(at: due - LoopTiming.preroll(length: loop.end - loop.start, rate: rate, fps: turnRate, restart: resumeLatency))
    }

    private func armTurn(at deadline: CFTimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                #if DEBUG
                if let self, let trace = self.vlcLoopTrace {
                    let entered = CACurrentMediaTime(), epoch = self.frontSince, expectedCut = self.turnDeadline
                    let rolling = self.rolling
                    self.turnDue()
                    let finished = CACurrentMediaTime()
                    trace.addTiming("dispatch epoch=\(trace.stamp(epoch)) requested=\(trace.stamp(deadline)) cutDue=\(trace.stamp(expectedCut)) entered=\(trace.stamp(entered)) lagMS=\(trace.ms(entered - deadline)) workMS=\(trace.ms(finished - entered)) rolling=\(rolling) finalEpoch=\(trace.stamp(self.frontSince))")
                    return
                }
                #endif
                self?.turnDue()
            }
        }
        turnWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - CACurrentMediaTime()), execute: work)
    }

    private func turnDue() {
        turnWork = nil
        guard let due = turnDeadline, !stopped, playing, transport.wantsPlay, !scrubbing, !suspended,
              !buffering, let front = vlc, let waiting = standby else { cancelTurn(); return }
        let now = CACurrentMediaTime()
        if !waiting.ready {
            if due - now > 0.002 { armTurn(at: due); return }
            holdTurn(front)
        } else if due - now > 0.004 {
            if !rolling {
                prerolledAt = now
                waiting.player.audio?.isMuted = true
                if waiting.player.rate != effectiveRate { waiting.player.rate = effectiveRate }
                #if DEBUG
                traceVLCLoop("standby-preroll-play", player: waiting.player)
                let trace = vlcLoopTrace
                let started = trace == nil ? nil : CACurrentMediaTime()
                #endif
                waiting.player.play()
                #if DEBUG
                if let trace, let started {
                    let finished = CACurrentMediaTime()
                    trace.addTiming("preroll-play epoch=\(trace.stamp(frontSince)) standbyOpen=\(trace.stamp(waiting.opened)) began=\(trace.stamp(started)) ended=\(trace.stamp(finished)) callMS=\(trace.ms(finished - started))")
                }
                #endif
            }
            armTurn(at: due)
        } else { loopTurn(now: false, cause: "turn-deadline") }
    }

    /// Not there yet (a start far from a key frame, a very short loop): a seek would have to decode
    /// the same way again. The last picture stays until the next pass can begin.
    private func holdTurn(_ front: VLCMediaPlayer) {
        #if DEBUG
        traceVLCLoop("hold-for-standby", player: front)
        #endif
        disarmTurn(); holdingTurn = true
        front.audio?.isMuted = true; front.pause()
    }
    /// Nobody comes any more: the player in front goes on.
    private func endHold() {
        guard holdingTurn else { return }
        holdingTurn = false
        guard let vlc else { return }
        vlc.audio?.isMuted = scrubbing || muted
        if transport.wantsPlay, !suspended, !scrubbing { vlc.play() }
    }

    private func disarmTurn() { turnWork?.cancel(); turnWork = nil; turnDeadline = nil }

    func cancelTurn() {
        #if DEBUG
        if turnDeadline != nil || rolling || holdingTurn { traceVLCLoop("cancel-turn") }
        #endif
        cancelNativeTurn()
        resumeMeasurement = nil
        disarmTurn(); endHold()
        guard rolling else { return }
        // Its first picture is gone: another one is opened for the turn that will come.
        prerolledAt = nil
        if !standbys.isEmpty { removeStandby(at: 0) }
        if let vlc { syncOwnLoop(vlc) }
    }

    /// The turn is about to come by the clock (VLC may say that its file ran out a little sooner).
    var turnImminent: Bool { standby?.ready == true && (rolling || turnDeadline.map { $0 - CACurrentMediaTime() < 0.15 } ?? false) }

    /// The loop's turn: the waiting player takes over. Without one, VLC's own loop turns by itself;
    /// `now` (B set behind playback, or no waiting player at all) goes back by a seek at once.
    func loopTurn(now: Bool, cause: StaticString) {
        guard !stopped, let vlc, let loop = loopApplied else { disarmTurn(); return }
        if swapVLC(cause: cause) { loopTurned(whole: loop.full); return }
        #if DEBUG
        traceVLCLoop("turn-without-swap", player: vlc, detail: "cause=\(cause) immediate=\(now)")
        #endif
        disarmTurn()
        guard now else { return }
        if standby?.ready == false, !holdingTurn, transport.wantsPlay, !suspended, seconds <= loop.end + 0.3 { holdTurn(vlc); return }
        holdingTurn = false
        loopTurned(whole: loop.full)
        transport.leaveEnd()
        guard transport.wantsPlay, loop.start + 0.0005 >= input(of: vlc).origin else { seek(loop.start); return }
        heldAt = nil
        seekVLC(vlc, to: loop.start)
        vlc.audio?.isMuted = muted
        clock.seconds = loop.start; hold(loop.start); timeMoved(); lastReport = nil
        if !suspended, !vlc.isPlaying { vlc.play() }
    }

    /// The waiting player is shown and heard, and the one that reached the end lets go behind it.
    @discardableResult func swapVLC(cause: StaticString) -> Bool {
        guard let waiting = standby, waiting.ready, let old = vlc, let loop = vlcTurnRange ?? loopApplied else { return false }
        guard abs(waiting.cue - loop.start) < 0.001 else {
            dropStandbys(); prepareStandbys(for: loopApplied, at: loop.start)
            return false
        }
        let next = waiting.player, now = CACurrentMediaTime(), began = prerolledAt, rate = Double(effectiveRate)
        // The app was busy at the turn: the waiting player ran on, and is where the loop should be.
        let late = began == nil ? 0 : turnDeadline.map { max(0, now - $0) } ?? 0
        let missed = LoopTiming.missedHandoff(lateness: late, fps: turnRate, rate: rate)
        let position = waiting.cue + (missed ? min(late * rate, (loop.end - loop.start) / 2) : 0)
        #if DEBUG
        traceVLCLoop("cut-outgoing", player: old, detail: "cause=\(cause) missed=\(missed)")
        traceVLCLoop("cut-incoming", player: next, detail: "cause=\(cause) ready=\(waiting.ready) cue=\(waiting.cue) openEpoch=\(vlcLoopTrace?.stamp(waiting.opened) ?? "-")")
        #endif
        disarmTurn()
        standbys.removeFirst(); Self.standbyCount = max(0, Self.standbyCount - 1)
        prerolledAt = nil; holdingTurn = false; standbyFailures = 0
        old.audio?.isMuted = true; next.audio?.isMuted = muted
        if transport.wantsPlay, !suspended, began == nil {
            if next.rate != effectiveRate { next.rate = effectiveRate }
            #if DEBUG
            traceVLCLoop("standby-direct-play", player: next, detail: "cause=\(cause)")
            let trace = vlcLoopTrace
            let started = trace == nil ? nil : CACurrentMediaTime()
            #endif
            next.play()
            #if DEBUG
            if let trace, let started {
                let finished = CACurrentMediaTime()
                trace.addTiming("direct-play epoch=\(trace.stamp(frontSince)) standbyOpen=\(trace.stamp(waiting.opened)) began=\(trace.stamp(started)) ended=\(trace.stamp(finished)) callMS=\(trace.ms(finished - started))")
            }
            #endif
        }
        frontChanged(from: old, to: next)
        #if DEBUG
        traceVLCLoop("front-promoted", player: next, detail: "cause=\(cause)")
        #endif
        resumeMeasurement = missed ? nil : began
        if let period = input(of: next).period, duration != period {
            duration = period
            loopApplied = LoopRange(start: 0, end: period, full: true)
        }
        repeatClock.reset(seconds: position, at: missed ? now : max(began ?? now, now - 0.2))
        clock.seconds = min(position, duration); timeMoved()
        lastReport = (clock.seconds, now)
        continuousReport = continuousRepeat ? lastReport : nil
        announceTime()
        let cue = waiting.cue
        leave(old) { controller in
            guard let loop = controller.loopApplied, loop.start == cue else { return }
            controller.prepareStandbys(for: loop, at: cue); controller.scheduleTurn()
        }
        arrange()
        prepareStandbys(for: loopApplied, at: cue)
        scheduleTurn()
        watchFront(next, from: next.time.value)
        return true
    }

    /// A player that took over but whose clock never moves is sent to the loop's start once more, and
    /// counts as one that failed.
    private func watchFront(_ player: VLCMediaPlayer, from time: NSNumber?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak player] in
            MainActor.assumeIsolated {
                guard let self, let player, self.vlc === player, self.playing, !self.scrubbing, !self.holdingTurn, !self.buffering,
                      self.successor == nil, let loop = self.loopApplied, player.time.value == time else { return }
                #if DEBUG
                self.traceVLCLoop("watchdog-seek", player: player)
                #endif
                self.standbyFailures += 1
                self.seekVLC(player, to: loop.start)
            }
        }
    }

    // MARK: The player that handed over

    /// Keeps `player` and the picture it stopped at behind the one now in front, then lets it go.
    func leave(_ player: VLCMediaPlayer, then next: @escaping @MainActor (PlaybackController) -> Void) {
        finishLeaving()
        let pass = loopApplied.map { ($0.end - $0.start) / Double(effectiveRate) } ?? 1
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if let self { self.finishLeaving(); next(self) } }
        }
        leaving = (player, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + min(0.15, max(0.03, pass * 0.08)), execute: work)
    }

    func finishLeaving() {
        guard let gone = leaving else { return }
        leaving = nil; gone.work.cancel()
        release(gone.player)
    }
}
