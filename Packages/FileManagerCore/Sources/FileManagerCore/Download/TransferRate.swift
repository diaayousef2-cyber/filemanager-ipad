import Foundation

/// Hands out bandwidth: whoever reads bytes pays for them and is told how long to wait before reading on.
/// Changes take effect at once, also for connections that are waiting.
public final class RateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesPerSecond: Int64
    /// Until when the bandwidth is sold, in seconds of the monotonic clock.
    private var sold = 0.0
    /// Bytes that may arrive at once after a quiet moment, as seconds of the rate.
    private static let burst = 0.25

    /// `rate` in bytes a second; zero is unlimited.
    public init(rate: Int64 = 0) { bytesPerSecond = max(0, rate) }

    public static func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    public var rate: Int64 {
        get { lock.withLock { bytesPerSecond } }
        set { change(to: newValue, now: Self.clock()) }
    }
    func change(to rate: Int64, now: Double) {
        lock.withLock {
            let next = max(0, rate)
            // What is still owed is paid at the new rate.
            if bytesPerSecond > 0, next > 0, sold > now { sold = now + (sold - now) * Double(bytesPerSecond) / Double(next) }
            else if next == 0 { sold = 0 }
            bytesPerSecond = next
        }
    }

    /// Seconds until the bandwidth sold so far has passed.
    public func owed(now: Double = RateLimiter.clock()) -> Double { lock.withLock { bytesPerSecond > 0 ? max(0, sold - now) : 0 } }

    /// Pays for `bytes`; returns the seconds to wait.
    public func charge(_ bytes: Int, now: Double = RateLimiter.clock()) -> Double {
        lock.withLock {
            guard bytesPerSecond > 0, bytes > 0 else { return 0 }
            sold = max(sold, now - Self.burst) + Double(bytes) / Double(bytesPerSecond)
            return max(0, sold - now)
        }
    }
}

/// The speed of a transfer over the last few seconds, and one value a second for a graph.
public struct SpeedMeter: Sendable {
    private var samples: [(time: Double, bytes: Int64)] = []
    private var mark: (time: Double, bytes: Int64)?
    /// Bytes a second, oldest first, one entry for each second.
    public private(set) var history: [Double] = []
    public private(set) var peak = 0.0
    private let window: Double, kept: Int

    public init(window: Double = 4, kept: Int = 180) { self.window = window.isFinite ? min(3600, max(1, window)) : 4; self.kept = min(3600, max(1, kept)) }

    /// `total` is everything received so far; when it falls (a new run), measuring starts again.
    public mutating func add(_ total: Int64, at now: Double) {
        guard now.isFinite, total >= 0 else { return }
        if let last = samples.last, total < last.bytes || now < last.time { samples.removeAll(); mark = nil }
        // Retain the first baseline and current endpoint, not thousands of nearly identical
        // delegate callbacks during one screen tick.
        if !samples.isEmpty, samples.last?.time == now || (samples.count > 1 && now - samples[samples.count - 2].time < 1.0 / 16) {
            samples[samples.count - 1] = (now, total)
        } else { samples.append((now, total)) }
        // One sample older than the window stays, so the window is always covered.
        while samples.count > 2, now - samples[1].time >= window { samples.removeFirst() }
        guard let from = mark else { mark = (now, total); return }
        let elapsed = now - from.time
        guard elapsed >= 1 else { return }
        let value = Double(total - from.bytes) / elapsed
        // A gap between two samples is a stretch of the graph, not one tall bar.
        history.append(contentsOf: repeatElement(value, count: max(1, Int(min(Double(kept), elapsed)))))
        if history.count > kept { history.removeFirst(history.count - kept) }
        peak = max(peak, value); mark = (now, total)
    }

    /// Bytes a second; falls to zero by itself when nothing arrives.
    public func speed(at now: Double) -> Double {
        guard let first = samples.first, let last = samples.last, last.bytes > first.bytes, now - last.time < window else { return 0 }
        return Double(last.bytes - first.bytes) / max(0.25, now - first.time)
    }
}
