import AVFoundation
import AVKit
import FileManagerCore

/// Playback with Apple's decoder: the queue player, the copies it plays and what watches them.
extension PlaybackController {
    func startNative(_ asset: AVURLAsset) async throws {
        guard !usingVLC, !stopped else { return }
        nativeGeneration &+= 1
        let generation = nativeGeneration
        let value = try await asset.load(.duration).seconds
        try Task.checkCancellation()
        guard !stopped, generation == nativeGeneration else { return }
        let length = value.isFinite && value > 0 && value < Double(Int64.max) / Double(LoopTimeline.timescale) ? value : 0
        if file.entry.kind == .video, !streamed {
            let picture = await LoopComposer.picture(asset)
            try Task.checkCancellation(); guard !stopped, generation == nativeGeneration else { return }
            pictureEnd = picture?.end ?? 0
            if let rate = picture?.rate, rate > 0 { assign(\.frameRate, rate) }
        }
        // An item that loops from the start opens as its loop: no switch right away. The length is
        // published with the player (with both, the item counts as ready).
        boundStoredLoop(to: length)
        let wanted = wantedLoop(length: length)
        let built = await playable(wanted, from: asset, lead: 0, quick: true)
        try Task.checkCancellation(); guard !stopped, generation == nativeGeneration else { return }
        let player = AVQueuePlayer(items: [built.item])
        player.actionAtItemEnd = .none
        // Waiting to minimize stalls stays on: a player that falls behind (many pictures decoding
        // at once) waits for its picture instead of running its clock on over a frozen one.
        player.allowsExternalPlayback = airPlayAllowed
        player.audiovisualBackgroundPlaybackPolicy = !privateMedia && file.entry.kind == .audio ? .continuesIfPossible : .automatic
        player.isMuted = muted
        self.player = player
        duration = length
        timeline = built.timeline; playingAsset = built.asset; loopApplied = wanted
        if built.timeline == nil, wanted != nil { unbuildable = wanted }
        observeNative(player)
        adopt(built.item)
        updateBoundary()
        if restoreSeconds > 0, duration > 0 {
            let target = targetFor(min(restoreSeconds, duration))
            let token = seeks.queue.token
            let landed = await player.seek(to: Self.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation(); guard !stopped, self.player === player else { return }
            if landed, seeks.queue.token == token { clock.seconds = target }
        }
        lastPass = timeline?.pass(at: player.currentTime().seconds) ?? 0
        positionTrusted = true
        transport.opened()
        applyEdits()
        loadTracks()
        syncLoop()
        if transport.wantsPlay && !suspended { play(user: false) } else { announce() }
    }

    /// A copy to play: the loop's timeline for a loop (not for saved streams, which play as they
    /// are and loop by a seek), else the file itself. A timeline that cannot be built falls back
    /// to the file.
    /// `quick`: someone waits for the picture — a short timeline that opens at once.
    func playable(_ loop: LoopRange?, from asset: AVURLAsset, lead: Double, quick: Bool) async -> (item: AVPlayerItem, asset: AVAsset, timeline: LoopTimeline?) {
        if let loop, !streamed, !playsWhole, unbuildable != loop, let line = LoopTimeline(start: loop.start, end: loop.end, lead: lead, back: loop.back, quick: quick),
           let looped = await composed(asset, line) {
            let item = AVPlayerItem(asset: looped)
            configure(item)
            if file.entry.kind == .video, !edits.visualIdentity, let look = try? await VideoRendering.composition(asset: looped, edits: edits) { item.videoComposition = look }
            item.audioMix = await soundMix(for: looped)
            return (item, looped, line)
        }
        let item = AVPlayerItem(asset: asset)
        configure(item)
        item.videoComposition = composition
        for choice in selections.values { item.select(choice.option, in: choice.group) }
        item.audioMix = await soundMix(for: asset)
        return (item, asset, nil)
    }

    private func composed(_ asset: AVURLAsset, _ line: LoopTimeline) async -> AVComposition? {
        do {
            func choice(_ type: AVMediaCharacteristic) -> LoopComposer.Selection? {
                guard let selection = selections[type], let option = selection.option else { return nil }
                return LoopComposer.Selection(language: option.extendedLanguageTag ?? option.locale?.identifier,
                                              index: selection.group.options.firstIndex(of: option))
            }
            return try await LoopComposer.make(asset: asset, timeline: line, audio: choice(.audible), legible: choice(.legible), backward: line.back == nil ? nil : backward.copy)
        }
        catch is LoopComposer.Edited { playsWhole = true; return nil }
        catch { return nil }
    }

    func configure(_ item: AVPlayerItem) {
        item.audioTimePitchAlgorithm = .spectral
        if !streamed { item.preferredForwardBufferDuration = 6 }
    }

    func observeNative(_ player: AVQueuePlayer) {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self, weak player] _ in
            MainActor.assumeIsolated {
                guard let self, let player, self.player === player, player.currentItem === self.currentItem else { return }
                self.timeChanged(player.currentTime().seconds)
            }
        }
        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let owner = self; onMain { [weak player] in
                guard let player, owner?.player === player else { return }
                owner?.statusChanged(player.timeControlStatus)
            }
        })
        // A switch moved on to the next copy: that copy is the one to watch now.
        observations.append(player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
            let owner = self; onMain { [weak player] in
                guard let player, owner?.player === player else { return }
                owner?.adopt(player.currentItem)
            }
        })
        // Item notifications concern this player's own copies only (other players post them too).
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated { guard let self, let item, item === self.currentItem else { return }; self.itemEnded(item) }
        })
        notificationTokens.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, let item, item === self.currentItem else { return }
                self.nativeFailed(message ?? "Playback stopped unexpectedly.")
            }
        })
    }

    /// Watches the copy playing now: its failure, what has loaded, its picture size; gives it the
    /// subtitle output. A switch that took over brings its timeline.
    func adopt(_ item: AVPlayerItem?) {
        guard item !== currentItem, !stopped else { return }
        let previous = currentItem
        if previous != nil { invalidateSeek() }
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        if let legible, let previous, previous.outputs.contains(legible) { previous.remove(legible) }
        currentItem = item
        guard let item, let queue = player as? AVQueuePlayer else { return }
        transport.leaveEnd()
        if let switching = pending, switching.item === item {
            pending = nil
            timeline = switching.timeline; playingAsset = switching.asset
            updateBoundary()
            lastPass = timeline?.pass(at: item.currentTime().seconds) ?? 0
            if transport.wantsPlay, !suspended, queue.rate == 0 { queue.playImmediately(atRate: effectiveRate) }
            if let timeline, !scrubbing {
                clockHold = nil
                report(timeline.media(at: item.currentTime().seconds))
                announceTime()
            }
            // Edits changed while the copy was built.
            if file.entry.kind == .video, !edits.visualIdentity, item.videoComposition == nil { applyEdits() }
        }
        // The one that played is gone; nothing else waits unless a switch is on its way.
        for other in queue.items() where other !== item && other !== pending?.item { queue.remove(other) }
        if queue.actionAtItemEnd != .none, pending == nil { queue.actionAtItemEnd = .none }
        itemObservations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status, message = item.error?.localizedDescription
            let owner = self; onMain {
                guard let owner, !owner.stopped, item === owner.currentItem else { return }
                if status == .readyToPlay { owner.nativeReady = true; owner.updateSpeedRange() } else if status == .failed { owner.nativeFailed(message) }
            }
        })
        itemObservations.append(item.observe(\.loadedTimeRanges, options: [.initial, .new]) { [weak self] item, _ in
            let end = item.loadedTimeRanges.map { $0.timeRangeValue.end.seconds }.filter(\.isFinite).max() ?? 0
            let owner = self; onMain {
                guard let owner, item === owner.currentItem else { return }
                // On a loop's timeline, past its lead-in everything up to the loop's end is loaded.
                let media = owner.timeline.map { end > 0 ? min($0.end, $0.lead + end) : 0 } ?? end
                if abs(owner.clock.buffered - media) >= 0.5 { owner.clock.buffered = media }
            }
        })
        itemObservations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            // A copy not yet decoding reports zero: the picture keeps its known shape meanwhile.
            guard size.width > 0, size.height > 0 else { return }
            let owner = self; onMain {
                guard let owner, item === owner.currentItem, owner.videoSize != size else { return }
                // A long loop's way back may have fewer lines: the picture keeps its shape.
                if owner.timeline?.back != nil, owner.videoSize != .zero { return }
                owner.videoSize = size
            }
        })
        if let legible, !item.outputs.contains(legible) { item.add(legible) }
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        guard !stopped, !usingVLC else { return }
        setWaiting(status == .waitingToPlayAtSpecifiedRate)
        // Paused by the system (the app left without Picture in Picture, a route change):
        // the controls and the Lock Screen follow instead of claiming to play.
        let now = player?.currentTime().seconds ?? 0
        // (A copy that plays up to B only stands still there for its turn.)
        let end = timeline?.total ?? loopApplied?.end ?? duration
        let atEnd = end > 0 && now.isFinite && now >= end - 0.3
        if status == .paused, playing, !seeks.busy, !scrubbing, !transport.ended, !atEnd, player?.rate == 0 {
            systemPauseAt = CACurrentMediaTime()
            transport.pause(keepingResume: true); assign(\.boosted, false)
            notePosition()
            announce()
        }
    }

    /// The copy playing reached its end: the item's end, or the end of a long loop's timeline.
    private func itemEnded(_ item: AVPlayerItem) {
        guard !stopped, !transport.ended, !scrubbing, transport.wantsPlay, !replacingForSeek, let queue = player as? AVQueuePlayer else { return }
        if swapNative() { return }
        // A switch waiting for exactly this moment: the queue moves on into it by itself.
        if pending != nil {
            if queue.actionAtItemEnd != .advance { queue.advanceToNextItem() }
            return
        }
        if loopApplied == nil, wantedLoop() != nil { syncLoop() }
        if let loop = loopApplied {
            loopTurned(whole: loop.full)
            // Nobody waits: back to the loop's start by a seek.
            seekItem(to: timeline?.time(of: loop.start) ?? loop.start, media: loop.start, resume: true)
            return
        }
        forgetPosition()
        pause(user: false); transport.reachEnd(); assign(\.endsSoon, false); ended?()
    }

    func teardownNative() {
        nativeGeneration &+= 1
        cancelBuild(); invalidateSeek()
        filterTask?.cancel(); filterTask = nil
        clockHold = nil; clock.buffered = 0; nativeReady = false
        if pictureInPicture != nil { stopPictureInPicture() }
        dropNativeStandby(); nativeStandbyFailures = 0; nativeLead = LoopTiming.lead
        if let player { unobserveNative(player) }
        itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
        pending = nil
        teardownTracks()
        currentItem = nil; timeline = nil; playingAsset = nil; loopApplied = nil
        if let queue = player as? AVQueuePlayer { queue.pause(); queue.removeAllItems() } else { player?.pause(); player?.replaceCurrentItem(with: nil) }
        player = nil
        clearBackward()
    }

    func unobserveNative(_ player: AVPlayer) {
        if let timeObserver { player.removeTimeObserver(timeObserver) }; timeObserver = nil
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }; boundaryObserver = nil
        observations.forEach { $0.invalidate() }; observations.removeAll()
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }; notificationTokens.removeAll()
    }

    // MARK: Time

    /// Where the player is, in the media (its copy's time mapped back).
    var playerSeconds: Double? {
        guard let time = player?.currentTime().seconds, time.isFinite else { return nil }
        return timeline?.media(at: time) ?? time
    }

    /// Apple's decoder reports its copy's time four times a second (and after every jump).
    private func timeChanged(_ value: Double) {
        guard !stopped, positionTrusted, value.isFinite else { return }
        let media = timeline?.media(at: value) ?? value
        guard report(media) else { return }
        // Played on well past the place it was opened again at: that trouble is over.
        if nativeRecoveries > 0, abs(media - restoreSeconds) > 10 { nativeRecoveries = 0 }
        if let line = timeline {
            let pass = line.pass(at: value)
            if pass > lastPass {
                loopTurned(whole: loopApplied?.full == true)
                announceTime()
                // Memory other videos held may be free by now.
                prepareBackward(for: loopApplied)
            }
            lastPass = pass
            // Queue a longer composition before this one's final pass ends.
            if pending == nil, buildTask == nil, playing, copyHolds, value >= line.total - max(6, buildCost * 2) * Double(effectiveRate) {
                rebuildEnd(line)
            }
        }
        if let loop = loopApplied, timeline == nil, pending == nil, buildTask == nil, playing, !scrubbing, !seeks.busy {
            // B set behind playback on a copy that does not hold the loop.
            if !loop.full, media >= loop.end, nativeTurn == nil {
                if !swapNative() { seekItem(to: loop.start, media: loop.start, resume: true) }
            } else { prepareNativeStandby() }
        }
        if playing { notePosition(periodic: true) }
    }
}
