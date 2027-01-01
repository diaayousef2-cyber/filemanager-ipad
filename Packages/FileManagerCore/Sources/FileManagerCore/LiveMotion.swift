import Foundation

/// How a live thumbnail turns through its frames, chosen with it: the direction and the speed. Only the order and
/// the time of showing depend on it, never which frames are made or kept.
public struct LiveMotion: Hashable, Sendable {
    /// The raw value is what is stored; 0 is 1×.
    public enum Speed: UInt8, Sendable, CaseIterable {
        case half = 1, normal = 0, oneAndHalf = 2, double = 3, triple = 4, quadruple = 5
        public var factor: Double {
            switch self {
            case .half: return 0.5
            case .normal: return 1
            case .oneAndHalf: return 1.5
            case .double: return 2
            case .triple: return 3
            case .quadruple: return 4
            }
        }
    }
    /// From the last frame back to the first instead of starting again.
    public var backAndForth: Bool
    public var speed: Speed
    public init(backAndForth: Bool = false, speed: Speed = .normal) { self.backAndForth = backAndForth; self.speed = speed }

    // Four bits beside the crop's two in the flags of a stored choice. All zero is what every
    // choice had before there was a motion, so those read as forward at 1×.
    static let mask: UInt8 = 0b0011_1100
    var bits: UInt8 { (backAndForth ? 0b100 : 0) | speed.rawValue << 3 }
    /// Nil for a speed this version does not know.
    init?(bits: UInt8) {
        guard let speed = Speed(rawValue: (bits & Self.mask) >> 3) else { return nil }
        self.init(backAndForth: bits & 0b100 != 0, speed: speed)
    }
}

/// The frames of a loop in the order they are shown, and for how long each one. Forward it is 1 2 3 4 1 2 …, back
/// and forth 1 2 3 4 3 2 1 2 …, with the frames at both ends shown once at each turn.
///
/// Where the speed would leave a frame less than the shortest time, frames are left out evenly and a round still
/// takes exactly as long as it should. Back and forth the ends always stay. Two frames always take turns, so a round
/// shorter than two shortest times takes that long.
public struct LiveTiming: Hashable, Sendable {
    /// Pictures in one round.
    public let shown: Int
    /// Seconds each picture shows.
    public let hold: Double
    private let count: Int
    private let round: Int

    /// - Parameters:
    ///   - count: frames of the loop.
    ///   - interval: seconds each frame shows at 1×.
    public init(count: Int, interval: Double, motion: LiveMotion = LiveMotion()) {
        let count = min(LiveFramePlan.maximumFrames, max(1, count)), round = motion.backAndForth && count > 2 ? count * 2 - 2 : count
        let shortest = LiveFramePlan.shortestFrame
        let scaled = (interval.isFinite && interval > 0 ? interval : 1) / motion.speed.factor
        let time = scaled.isFinite ? scaled : Double.greatestFiniteMagnitude
        self.count = count; self.round = round
        guard time < shortest - 1e-9, round > 1 else { shown = round; hold = max(shortest, time); return }
        let length = Double(round) * time
        var pictures = Int(length / shortest + 1e-6)
        // An even number of pictures meets the last frame exactly at the turn.
        if round > count { pictures -= pictures % 2 }
        pictures = min(round, max(2, pictures))
        shown = pictures; hold = max(shortest, length / Double(pictures))
    }
    /// The frame at a place counted from the start; rounds follow each other without end.
    public func frame(at place: Int) -> Int {
        let step = max(0, place) % shown * round / shown
        return step < count ? step : round - step
    }
}
