import Foundation

/// The line of a song being sung: the last one that has begun. `starts` ascend.
public enum LyricsLine {
    public static func index(at time: Double, starts: [Double]) -> Int? {
        guard time.isFinite else { return nil }
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= time + 0.05 { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }
}
