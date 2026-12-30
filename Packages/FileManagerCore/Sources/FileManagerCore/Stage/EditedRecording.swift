import Foundation

/// How a video track's edit list maps its file: one piece played as recorded is a plain recording;
/// a recording trimmed in Photos (a window of the file), slowed in places (slow motion) or cut in
/// pieces is an edited one. A short offset at the start is only the encoder's own delay.
public struct TrackSegmentTimes: Equatable, Sendable {
    public var sourceStart: Double, sourceDuration: Double, targetStart: Double, targetDuration: Double
    public var empty: Bool
    public init(sourceStart: Double, sourceDuration: Double, targetStart: Double, targetDuration: Double, empty: Bool) {
        self.sourceStart = sourceStart; self.sourceDuration = sourceDuration; self.targetStart = targetStart; self.targetDuration = targetDuration; self.empty = empty
    }
}

public enum EditedRecording {
    public static let encoderDelay = 0.25
    /// Whether these segments play the file as it was recorded.
    public static func plain(_ segments: [TrackSegmentTimes]) -> Bool {
        guard segments.count == 1, let only = segments.first, !only.empty else { return segments.isEmpty }
        let values = [only.sourceStart, only.sourceDuration, only.targetStart, only.targetDuration]
        guard values.allSatisfy(\.isFinite) else { return false }
        return only.targetStart == 0 && only.sourceStart <= encoderDelay && abs(only.sourceDuration - only.targetDuration) < 0.001
    }
}
