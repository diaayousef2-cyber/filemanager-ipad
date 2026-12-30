import Foundation

/// The speeds every player offers: a tenth to four times, in steps of a hundredth.
public enum PlaybackSpeed {
    public static let range = 0.1...4.0
    /// For a menu; a slider and the steps reach everything between.
    public static let presets = [0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4]
    /// UserDefaults: the speed media open at (1 when missing).
    public static let defaultKey = "defaultPlaybackSpeed"
    /// Settings → Playback: the speed media open at.
    public static var usual: Double { bounded(UserDefaults.standard.object(forKey: defaultKey) as? Double ?? 1) }

    /// Wall-clock time remaining, not seconds of media. Queue prewarming, the card and its countdown
    /// must use the same deadline, including the supported 0.10–0.24x speeds.
    public static func remaining(duration: Double, position: Double, rate: Double) -> Double {
        guard duration.isFinite, duration > 0, position.isFinite else { return .infinity }
        let speed = rate.isFinite && rate > 0 ? rate : 1
        return max(0, duration - max(0, position)) / speed
    }

    public static func bounded(_ value: Double) -> Double { value.isFinite ? rounded(min(range.upperBound, max(range.lowerBound, value))) : 1 }
    /// "1×", "1.5×", "0.25×".
    public static func label(_ value: Double) -> String { rounded(value).formatted(.number.precision(.fractionLength(0...2))) + "×" }

    public static func rounded(_ value: Double) -> Double { value.isFinite ? (value * 100).rounded() / 100 : 1 }

    /// The next fine step: 0.05 up to 2×, 0.1 above, always on round numbers.
    public static func stepped(_ value: Double, by direction: Int) -> Double {
        guard direction != 0 else { return bounded(value) }
        let up = direction > 0, start = bounded(value)
        let step = up ? (start < 2 ? 0.05 : 0.1) : (start <= 2 ? 0.05 : 0.1)
        let place = start / step, next = up ? (place + 1e-6).rounded(.down) + 1 : (place - 1e-6).rounded(.up) - 1
        return bounded(next * step)
    }

    /// Where a speed sits on a slider, 0…1, and back: half and double are equally far from 1×, and
    /// the slider holds at 1× for a little way.
    public static func fraction(of value: Double) -> Double {
        let low = log(range.lowerBound), high = log(range.upperBound)
        return (log(bounded(value)) - low) / (high - low)
    }
    public static func speed(at fraction: Double) -> Double {
        guard fraction.isFinite else { return 1 }
        let low = log(range.lowerBound), high = log(range.upperBound), place = min(1, max(0, fraction))
        if abs(place - self.fraction(of: 1)) < 0.012 { return 1 }
        let value = exp(low + place * (high - low))
        return bounded((value / 0.05).rounded() * 0.05 >= 0.1 ? (value / 0.05).rounded() * 0.05 : value)
    }
}
