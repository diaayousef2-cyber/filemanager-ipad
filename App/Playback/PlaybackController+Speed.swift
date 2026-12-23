import AVFoundation
import VLCKit
import FileManagerCore

/// Playback speed, the same for every decoder, for sound and pictures, full screen or not. The
/// pitch stays natural (Apple's spectral stretching, VLC's time stretching). It is kept across
/// loops, seeks, a change of decoder and the next item in a queue.
extension PlaybackController {
    /// The speed chosen (`boosted` plays at 2× for as long as a finger holds). Published as `rate`.
    var speed: Double { PlaybackSpeed.rounded(Double(rate)) }
    var effectiveRate: Float { boosted ? max(min(2, Float(speedRange.upperBound)), rate) : rate }
    /// The speed the timeline's thumb glides at between time reports (0: it stays).
    var timelineRate: Double { playing && !scrubbing && !waiting ? Double(effectiveRate) : 0 }

    /// Changes it at once, without a stop. `live`: while a slider moves — the number follows every
    /// step, the decoder at most every 80 ms, and nothing is remembered until the last call.
    func setSpeed(_ value: Double, live: Bool = false, user: Bool = true) {
        guard !stopped, value.isFinite else { return }
        let next = Float(PlaybackSpeed.rounded(min(speedRange.upperBound, max(speedRange.lowerBound, value))))
        // Read before the change: the clock went on at the old speed until now.
        let position = timelinePosition()
        assign(\.rate, next)
        if live {
            guard speedWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { if let self { self.speedWork = nil; self.changeSpeed(at: self.timelinePosition()) } } }
            speedWork = work
            changeSpeed(at: position)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
            return
        }
        speedWork?.cancel(); speedWork = nil
        changeSpeed(at: position)
        announce()
        if user { rememberChoices(); intent?(.rate(rate)) }
    }
    func setRate(_ value: Float, user: Bool = true) { setSpeed(Double(value), user: user) }
    /// One fine step faster or slower.
    func stepSpeed(_ direction: Int) { setSpeed(PlaybackSpeed.stepped(speed, by: direction)) }

    private func changeSpeed(at position: Double) {
        guard playing else { return }
        if let vlc {
            guard vlc.rate != effectiveRate else { return }
            cancelTurn()
            vlc.rate = effectiveRate
            if clockFiltered { repeatClock.reset(seconds: continuousRepeat ? repeatClock.seconds : position, at: CACurrentMediaTime()) }
            continuousReport = nil
            if lastReport != nil { lastReport = (position, CACurrentMediaTime()); if !continuousRepeat { scheduleTurn() } }
            for waiting in standbys where waiting.player.rate != effectiveRate { waiting.player.rate = effectiveRate }
        } else if let player, player.rate != effectiveRate {
            cancelNativeTurn()
            player.rate = effectiveRate
            if timeline == nil, loopApplied != nil { updateBoundary() }
        }
    }

    /// Holding a finger on the video plays at 2× until it lifts.
    func setBoost(_ value: Bool) {
        guard !stopped, boosted != value else { return }
        let position = timelinePosition()
        boosted = value
        changeSpeed(at: position)
        announceTime()
    }

    /// What the item can do, once it is known: some streams play no faster than 2×.
    func updateSpeedRange() {
        var range = PlaybackSpeed.range
        if !usingVLC, let item = currentItem, item.status == .readyToPlay {
            range = (item.canPlaySlowForward ? range.lowerBound : 1)...(item.canPlayFastForward ? range.upperBound : 2)
        }
        assign(\.speedRange, range)
        if !range.contains(speed) { setSpeed(speed, user: false) }
    }
}
