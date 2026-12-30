import AVFoundation
import FileManagerCore

/// A player waiting at a loop's start (`cue`), silent, its first pictures decoded once `ready`.
struct NativeStandby {
    let player: AVQueuePlayer
    let cue: Double
    var ready = false
    var work: Task<Void, Never>?
}

/// Loops that cannot be one timeline on Apple's decoder: a recording edited in Photos (repeated as
/// pieces, its picture stalls at each cut) and a saved stream. A second player of the same file waits
/// at the loop's start; the two take turns, each preparing its next pass while the other plays. Only
/// where that cannot be (Picture in Picture, a picture on another screen, no second player) does the
/// player go back by a seek, which holds the last picture for a moment.
extension PlaybackController {
    /// The copy playing is the file itself, and a loop is wanted that it does not hold.
    private var turnsByPlayers: Bool {
        guard let loop = loopApplied, !usingVLC, timeline == nil, pending == nil, buildTask == nil else { return false }
        return streamed || playsWhole || unbuildable == loop
    }
    /// The picture is somewhere only its own player can draw.
    private var bound: Bool { pictureInPictureActive || player?.isExternalPlaybackActive == true }

    func prepareNativeStandby() {
        guard turnsByPlayers, let loop = loopApplied, let asset, nativeStandby == nil, nativeStandbyFailures < 2, !stopped,
              playing, !scrubbing, !suspended, !bound, Self.standbyCount < Self.standbyLimit else { return }
        // A whole item needs it only near its end; a loop at once.
        guard !loop.full || loop.end - seconds < 10 * Double(max(1, effectiveRate)) else { return }
        let item = AVPlayerItem(asset: asset)
        configure(item); item.videoComposition = composition
        for choice in selections.values { item.select(choice.option, in: choice.group) }
        let next = AVQueuePlayer(items: [item])
        next.actionAtItemEnd = .none; next.isMuted = true
        next.allowsExternalPlayback = false
        Self.standbyCount += 1
        nativeStandby = NativeStandby(player: next, cue: loop.start)
        surface?.prepare(next)
        cueNativeStandby()
    }

    /// Puts it at the loop's start and has the first pictures decoded.
    private func cueNativeStandby() {
        guard let waiting = nativeStandby else { return }
        let next = waiting.player, cue = waiting.cue, rate = effectiveRate
        nativeStandby?.work?.cancel()
        nativeStandby?.work = Task { [weak self] in
            if let asset = next.currentItem?.asset, next.currentItem?.audioMix == nil, let mix = await self?.soundMix(for: asset) { next.currentItem?.audioMix = mix }
            var done = await Self.opens(next)
            if done { done = await next.seek(to: Self.time(cue), toleranceBefore: .zero, toleranceAfter: .zero) }
            guard !Task.isCancelled, let self, self.nativeStandby?.player === next else { return }
            // Decoded ahead for the speed it will start at; it must stand still for that.
            if done, next.rate == 0, next.status == .readyToPlay { done = await next.preroll(atRate: rate) }
            guard !Task.isCancelled, self.nativeStandby?.player === next else { return }
            if done { self.nativeStandby?.ready = true } else { self.nativeStandbyFailures += 1; self.dropNativeStandby() }
        }
    }

    /// Waits for the item to open (six seconds at most).
    private static func opens(_ player: AVPlayer) async -> Bool {
        for _ in 0..<300 {
            if Task.isCancelled { return false }
            if player.status == .failed || player.currentItem?.status == .failed { return false }
            if player.status == .readyToPlay, player.currentItem?.status == .readyToPlay { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    func dropNativeStandby() {
        nativeTurn?.cancel(); nativeTurn = nil
        guard let gone = nativeStandby else { return }
        nativeStandby = nil; Self.standbyCount = max(0, Self.standbyCount - 1)
        gone.work?.cancel()
        surface?.prepare(nil)
        gone.player.pause(); gone.player.removeAllItems()
    }

    // MARK: The turn

    /// A copy without a timeline for its loop is asked for its turn a moment before the end, and
    /// never shows a picture from beyond B.
    func updateBoundary() {
        if let boundaryObserver, let player { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        guard let player, timeline == nil, pending == nil else { return }
        guard let loop = loopApplied else { currentItem?.forwardPlaybackEndTime = .invalid; return }
        currentItem?.forwardPlaybackEndTime = loop.full ? .invalid : Self.time(loop.end)
        let early = max((loop.start + loop.end) / 2, loop.end - nativeLead * Double(effectiveRate))
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: Self.time(early))], queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.nativeTurnDue() }
        }
    }

    private func nativeTurnDue() {
        guard turnsByPlayers, let loop = loopApplied, playing, !scrubbing, !seeks.busy, nativeTurn == nil, !bound,
              let waiting = nativeStandby, waiting.ready, abs(waiting.cue - loop.start) < 0.001 else { return }
        waiting.player.playImmediately(atRate: effectiveRate)
        let left = max(0, (loop.end - (playerSeconds ?? loop.end)) / Double(effectiveRate))
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { _ = self?.swapNative() } }
        nativeTurn = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(0.15, left), execute: work)
    }

    /// Playback stopped or went elsewhere just as the next player had started.
    func cancelNativeTurn() {
        guard let work = nativeTurn else { return }
        work.cancel(); nativeTurn = nil
        guard let waiting = nativeStandby else { return }
        waiting.player.pause(); nativeStandby?.ready = false
        cueNativeStandby()
    }

    /// The waiting player is shown and heard; the one that reached the end waits for the next turn.
    func swapNative() -> Bool {
        nativeTurn?.cancel(); nativeTurn = nil
        guard turnsByPlayers, let loop = loopApplied, let waiting = nativeStandby, waiting.ready, abs(waiting.cue - loop.start) < 0.001,
              let old = player as? AVQueuePlayer, transport.wantsPlay, !suspended, !scrubbing, !bound else { return false }
        let next = waiting.player, ran = (next.currentTime().seconds - waiting.cue) / Double(effectiveRate)
        // Started ahead of its turn it should just have begun to move.
        if next.rate != 0, ran.isFinite, (-0.01...0.3).contains(ran) { nativeLead = min(0.12, max(0, nativeLead - (ran - 0.006) * 0.4)) }
        unobserveNative(old)
        old.isMuted = true; next.isMuted = muted
        next.allowsExternalPlayback = airPlayAllowed
        next.audiovisualBackgroundPlaybackPolicy = old.audiovisualBackgroundPlaybackPolicy
        player = next
        surface?.show(next)
        observeNative(next)
        adopt(next.currentItem)
        if next.rate == 0 { next.playImmediately(atRate: effectiveRate) }
        old.pause(); old.allowsExternalPlayback = false
        updateBoundary()
        loopTurned(whole: loop.full)
        clockHold = nil
        report(playerSeconds ?? loop.start)
        offerPictureInPicture()
        announceTime()
        nativeStandby = NativeStandby(player: old, cue: loop.start)
        old.currentItem?.forwardPlaybackEndTime = .invalid
        cueNativeStandby()
        return true
    }
}
