import Foundation

public enum PrivacyTimeout: Int, CaseIterable, Codable, Sendable {
    case immediately = 0, seconds30 = 30, minute = 60, minutes2 = 120, minutes5 = 300, never = -1
    public var title: String {
        switch self {
        case .immediately: return "Immediately"
        case .seconds30: return "30 seconds"
        case .minute: return "1 minute"
        case .minutes2: return "2 minutes"
        case .minutes5: return "5 minutes"
        case .never: return "Never while running"
        }
    }
    public func expired(since start: TimeInterval, now: TimeInterval) -> Bool {
        guard start.isFinite, now.isFinite, now >= start else { return true }
        return self != .never && now - start >= Double(rawValue)
    }
}

public enum PrecisionScrub {
    public static func rate(verticalDistance: Double) -> Double {
        guard verticalDistance.isFinite else { return 1 }
        switch max(0, verticalDistance) { case 180...: return 0.01; case 120..<180: return 0.05; case 60..<120: return 0.25; default: return 1 }
    }
    public static func advance(position: Double, delta: Double, width: Double, duration: Double, rate: Double) -> Double {
        guard position.isFinite, delta.isFinite, width.isFinite, width > 0, duration.isFinite, duration > 0, rate.isFinite, (0.01...1).contains(rate) else { return 0 }
        return min(duration, max(0, position + delta / width * duration * rate))
    }
}

public enum PlaybackRepeat: String, CaseIterable, Codable, Sendable {
    case off, all, one, backAndForth
    public var title: String {
        switch self { case .off: return "Repeat off"; case .all: return "Repeat all"; case .one: return "Repeat one"; case .backAndForth: return "Back and forth" }
    }
    public var symbol: String {
        switch self { case .off, .all: return "repeat"; case .one: return "repeat.1"; case .backAndForth: return "arrow.left.arrow.right" }
    }
    /// The item plays again instead of going on to the next one. (Back and forth, music repeats as it is.)
    public var staysOnItem: Bool { self == .one || self == .backAndForth }
}
public enum PlaybackNavigator {
    public static func next(current: Int, count: Int, direction: Int, automatic: Bool, repeatMode: PlaybackRepeat, shuffle: Bool, entropy: UInt64) -> Int? {
        guard count > 0, current >= 0, current < count, direction == 1 || direction == -1 else { return nil }
        if automatic && repeatMode.staysOnItem { return current }
        if shuffle && count > 1 { let choice = Int(entropy % UInt64(count - 1)); return choice >= current ? choice + 1 : choice }
        let proposed = current + direction
        if (0..<count).contains(proposed) { return proposed }
        if repeatMode == .all { return proposed < 0 ? count - 1 : 0 }
        return nil
    }
}

/// Normalized crop coordinates are measured from the lower-left after rotation.
public struct VideoEdits: Codable, Equatable, Sendable {
    public var contrast = 1.0
    public var brightness = 0.0
    public var saturation = 1.0
    public var quarterTurns = 0
    public var cropX = 0.0, cropY = 0.0, cropWidth = 1.0, cropHeight = 1.0
    public var trimStart = 0.0, trimEnd = 0.0
    public var speed = 1.0
    public var muted = false
    public init() {}
    public var visualIdentity: Bool { contrast == 1 && brightness == 0 && saturation == 1 && quarterTurns == 0 && cropX == 0 && cropY == 0 && cropWidth == 1 && cropHeight == 1 }
    public func validate(duration: Double) throws {
        let values = [contrast, brightness, saturation, cropX, cropY, cropWidth, cropHeight, trimStart, trimEnd, speed, duration]
        guard values.allSatisfy(\.isFinite), (0.25...2.5).contains(contrast), (-0.5...0.5).contains(brightness), (0...2).contains(saturation),
              (0...3).contains(quarterTurns), (0...1).contains(cropX), (0...1).contains(cropY), (0.1...1).contains(cropWidth), (0.1...1).contains(cropHeight),
              cropX + cropWidth <= 1.000001, cropY + cropHeight <= 1.000001, (0.25...2).contains(speed), duration > 0,
              trimStart >= 0, trimStart < duration, trimEnd == 0 || (trimEnd > trimStart && trimEnd <= duration) else { throw FMError.unsupported("Choose a valid crop, color range, speed, and a selection that ends after it starts.") }
    }
    public func end(duration: Double) -> Double { trimEnd > 0 ? min(trimEnd, duration) : duration }
}
