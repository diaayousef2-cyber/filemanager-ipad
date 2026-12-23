import AVFoundation
import FileManagerCore

/// Loops on Apple's decoder: copies of the media that hold the loop as one timeline, switched in
/// exactly where the copy playing gets there.
extension PlaybackController {
    /// Whether the copy playing plays the loop in place (a saved stream loops by a seek: it does).
    var copyHolds: Bool {
        guard !streamed else { return true }
        guard let loop = loopApplied else { return timeline == nil }
        return holds(loop) || unbuildable == loop
    }

    /// Whether the copy playing loops `loop` by itself.
    private func holds(_ loop: LoopRange) -> Bool {
        guard let timeline else { return false }
        return abs(timeline.start - loop.start) < 0.01 && abs(timeline.end - loop.end) < 0.01
    }

    /// A copy without a timeline for its A–B loop (a saved stream, an edited recording) turns by
    /// a seek exactly when it reaches B.
    func updateBoundary() {
        if let boundaryObserver, let player { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        guard let player, timeline == nil, let loop = loopApplied, !loop.full else { return }
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: Self.time(loop.end))], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let loop = self.loopApplied, !loop.full, self.timeline == nil, self.playing, !self.scrubbing,
                      self.pending == nil, self.buildTask == nil, !self.seeks.busy else { return }
                self.loopTurned(whole: false)
                self.seekItem(to: loop.start, media: loop.start, resume: true)
            }
        }
    }

    func cancelBuild() {
        buildTask?.cancel(); buildTask = nil
        buildToken &+= 1; replacingForSeek = false
    }

    /// Builds the copy for the loop now wanted (or the plain file) off the main thread and switches
    /// it in: where `media` asks, at once; else — playing — a moment ahead, exactly where the copy
    /// playing gets there (or at the new loop's end, its first turn); else at once where it is.
    func rebuildNative(at media: Double? = nil) {
        cancelBuild(); cancelSwitch()
        guard let asset, let queue = player as? AVQueuePlayer else { return }
        let wanted = loopApplied
        let plan = planSwitch(queue, at: media)
        replacingForSeek = media != nil
        if replacingForSeek { invalidateSeek(); setSeeking(true) }
        let token = buildToken, begun = CACurrentMediaTime()
        buildTask = Task { [weak self] in
            guard let self else { return }
            let built = await self.playable(wanted, from: asset, lead: plan.place, quick: plan.cut == nil)
            // Only the newest build clears the mark (a cancelled one must not clear a newer one's).
            if self.buildToken == token { self.buildTask = nil }
            guard !Task.isCancelled, !self.stopped, self.buildToken == token, self.loopApplied == wanted, let queue = self.player as? AVQueuePlayer else { return }
            self.buildCost = min(3, max(0.15, self.buildCost * 0.5 + (CACurrentMediaTime() - begun) * 0.5))
            self.switchIn(built, queue: queue, place: plan.place, cut: plan.cut)
        }
    }

    /// Where the new copy begins (`place`, in the media) and the time of the copy playing where it
    /// takes over (`cut`; nil: at once).
    private func planSwitch(_ queue: AVQueuePlayer, at media: Double?) -> (place: Double, cut: Double?) {
        let time = queue.currentTime().seconds
        let now = time.isFinite ? time : 0
        let mediaNow = timeline?.media(at: now) ?? now
        if let media { return (media, nil) }
        if let loop = loopApplied, !loop.full, mediaNow >= loop.end - 0.02 { return (loop.start, nil) }   // B set behind playback
        guard playing, !scrubbing else { return (targetFor(mediaNow), nil) }
        // Far enough ahead for the build (and the queue to open the copy).
        let ahead = now + (buildCost + 0.5) * Double(effectiveRate)
        let end = timeline?.total ?? duration
        guard ahead < end - 0.05 else { return (targetFor(mediaNow), nil) }
        let mediaAhead = timeline?.media(at: ahead) ?? ahead
        // The file itself cannot begin mid-way without a seek: a loop taken away switches at once.
        guard let loop = loopApplied else { return (mediaNow, nil) }
        if mediaAhead < loop.end - 0.05 { return (mediaAhead, ahead) }
        // The new loop's end comes first: the switch is its first turn, exactly there (while the copy
        // playing still shows the media as it is: the file, or a lead-in).
        let cut = loop.end - (timeline?.lead ?? 0)
        if timeline.map({ cut <= $0.leadIn }) ?? true, now < cut - 0.03 { return (loop.start, cut) }
        return (loop.start, nil)
    }

    private func switchIn(_ built: (item: AVPlayerItem, asset: AVAsset, timeline: LoopTimeline?), queue: AVQueuePlayer, place: Double, cut: Double?) {
        cancelSwitch()
        let requested = replacingForSeek
        replacingForSeek = false
        // A plain item cannot join the queue at a nonzero source time. Keep
        // the current plain decoder when a composition couldn't be built.
        if built.timeline == nil, let loop = loopApplied {
            unbuildable = loop
            if timeline == nil {
                let now = playerSeconds ?? seconds
                if requested || now >= loop.end {
                    let target = requested ? place : loop.start
                    seekItem(to: target, media: target, resume: transport.wantsPlay)
                }
                return
            }
        } else { unbuildable = nil }
        for other in queue.items() where other !== queue.currentItem { queue.remove(other) }
        guard let current = queue.currentItem, queue.canInsert(built.item, after: current) else {
            clockHold = nil; setSeeking(false)
            if let actual = playerSeconds { report(actual) }
            finishSeek()
            return
        }
        queue.insert(built.item, after: current)
        pending = Switch(item: built.item, asset: built.asset, timeline: built.timeline)
        let now = queue.currentTime().seconds
        if built.timeline != nil, let cut, now.isFinite, now < cut - 0.03 {
            // The copy playing ends exactly at the cut; the queue moves on into the new one, which
            // begins right there.
            current.forwardPlaybackEndTime = Self.time(cut)
            queue.actionAtItemEnd = .advance
            return
        }
        // At once (late, paused, or asked): the new copy begins at `place` — the file itself is put
        // there once it plays.
        let destination: Double
        if requested { destination = place }
        else if let here = playerSeconds, loopApplied == nil || cut != nil {
            destination = targetFor(here)
        } else { destination = built.timeline?.lead ?? place }
        queue.advanceToNextItem()
        adopt(queue.currentItem)
        let offset = built.timeline.map { $0.time(of: destination) } ?? destination
        if let offset, offset > 0.001 {
            seekItem(to: offset, media: destination, resume: transport.wantsPlay)
        } else {
            clockHold = nil; setSeeking(false)
            clock.seconds = built.timeline?.lead ?? destination
            timeMoved()
            finishSeek()
        }
        if transport.wantsPlay, !suspended, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) }
        MediaSession.shared.timeChanged(self)
    }

    func cancelSwitch() {
        guard let switching = pending else { return }
        if player?.currentItem === switching.item {
            adopt(switching.item)
            return
        }
        pending = nil
        currentItem?.forwardPlaybackEndTime = .invalid
        if let queue = player as? AVQueuePlayer {
            queue.actionAtItemEnd = .none
            if switching.item !== queue.currentItem { queue.remove(switching.item) }
        }
    }

    /// The copy that goes on after a long loop's timeline: all passes, queued for its end.
    func rebuildEnd(_ line: LoopTimeline) {
        guard let asset, let loop = loopApplied else { return }
        buildToken &+= 1
        let token = buildToken
        // Once the repeating body has no special lead-in, the exact same immutable
        // media can back each successor. Only AVPlayerItem carries decoder state.
        let same = line.lead == line.start && (line.total >= 30 || line.repeats == LoopTimeline.maxRepeats) ? playingAsset : nil
        let look = currentItem?.videoComposition
        buildTask = Task { [weak self] in
            guard let self else { return }
            let built: (item: AVPlayerItem, asset: AVAsset, timeline: LoopTimeline?)
            if let same {
                let next = AVPlayerItem(asset: same)
                self.configure(next)
                next.videoComposition = look
                next.audioMix = await self.soundMix(for: same)
                built = (next, same, line)
            } else { built = await self.playable(loop, from: asset, lead: line.start, quick: false) }
            if self.buildToken == token { self.buildTask = nil }
            guard !Task.isCancelled, !self.stopped, self.buildToken == token, self.loopApplied == loop, let queue = self.player as? AVQueuePlayer else { return }
            self.switchIn(built, queue: queue, place: line.start, cut: line.total)
        }
    }

    /// Audio or subtitles chosen on Apple's decoder: the copy playing takes them, or — a loop's
    /// timeline holds the tracks it was built with — a timeline with them takes over where it is.
    func applySelection(_ option: AVMediaSelectionOption?, in group: AVMediaSelectionGroup, for characteristic: AVMediaCharacteristic) {
        selections[characteristic] = (group, option)
        if timeline == nil, let item = currentItem, item.asset === asset { item.select(option, in: group) }
        if timeline != nil || pending != nil || buildTask != nil { rebuildNative(at: seconds) }
    }
}
