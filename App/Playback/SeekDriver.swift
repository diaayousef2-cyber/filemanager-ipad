import AVFoundation
import FileManagerCore

/// One AVPlayer's seeks, one at a time and always to the newest place (`SeekQueue`): shared by the
/// player's timeline and the live scrubber of the thumbnail editor.
@MainActor final class SeekDriver {
    private(set) var queue = SeekQueue()
    /// Under a finger pictures only pass by: near is good enough, and a slow one is given up for the next.
    var dragging = false
    /// How far from `time` the next picture may be (before, after).
    var tolerance: (_ time: Double) -> (before: Double, after: Double) = { _ in (0, 0) }
    /// The last seek asked for is over (nothing waits behind it).
    var settled: (_ finished: Bool) -> Void = { _ in }
    /// A picture asked for is on screen (a newer place may already wait).
    var arrived: () -> Void = {}
    private weak var player: AVPlayer?
    /// One dormant watchdog instead of one delayed closure per decoded preview picture.
    private var watch: DispatchSourceTimer?

    var busy: Bool { queue.busy }

    func seek(_ player: AVPlayer, to time: Double) {
        self.player = player
        queue.ask(time)
        // An exact seek already given extra time does not hold up a newer wish.
        if let token = queue.inFlight, queue.extended { overdue(token) } else { drain() }
    }
    /// Forgets every seek; an answer still on its way changes nothing.
    func cancel(decoder: Bool = false) {
        watch?.schedule(deadline: .distantFuture)
        queue.cancel()
        if decoder { player?.currentItem?.cancelPendingSeeks() }
    }
    func stop() { cancel(); watch?.cancel(); watch = nil; settled = { _ in }; arrived = {}; player = nil }

    private func drain() {
        guard let player, let order = queue.start() else { return }
        let slack = tolerance(order.target), begun = CACurrentMediaTime(), preview = dragging, token = order.token
        watch(token)
        player.seek(to: Self.time(order.target), toleranceBefore: Self.time(slack.before), toleranceAfter: Self.time(slack.after)) { [weak self] finished in
            let owner = self
            onMain { owner?.landed(token, finished: finished, seconds: preview ? CACurrentMediaTime() - begun : nil) }
        }
    }

    private func landed(_ token: Int, finished: Bool, seconds: Double?) {
        let landing = queue.land(token, finished: finished, seconds: seconds)
        if finished, landing != .stale { arrived() }
        switch landing {
        case .stale: break
        case .next: drain()
        case let .settled(finished): watch?.schedule(deadline: .distantFuture); settled(finished)
        }
    }

    private func watch(_ token: Int) {
        if watch == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.activate(); watch = timer
        }
        watch?.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.overdue(token) } }
        watch?.schedule(deadline: .now() + 1.5, leeway: .milliseconds(50))
    }
    private func overdue(_ token: Int) {
        switch queue.overdue(token, dragging: dragging) {
        case nil: break
        // A slow exact seek is still in flight: only the decoder's own answer acknowledges it.
        case .waitForDecoder?: watch?.schedule(deadline: .now() + 10, leeway: .milliseconds(100))
        case .supersede?, .abandon?:
            player?.currentItem?.cancelPendingSeeks()
            landed(token, finished: false, seconds: nil)
        }
    }

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: LoopTimeline.timescale) }
}
