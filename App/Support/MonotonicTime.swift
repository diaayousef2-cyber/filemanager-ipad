import Darwin
import Foundation

/// Seconds that only go forward and keep counting while the iPad sleeps. `systemUptime` stops during sleep,
/// so an iPad left asleep for an hour looked as if it had been away for a few seconds.
enum MonotonicTime {
    static var now: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }
}
