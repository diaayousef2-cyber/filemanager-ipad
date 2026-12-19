import Foundation

// What an export will be: sizes, bit rates, frame times and estimates. Pure, so the encoder and
// the size shown before exporting agree, and every rule is checked on the host.

public enum ExportFormat: String, Codable, CaseIterable, Sendable {
    case video, gif, audio
    public var title: String { switch self { case .video: return "Video"; case .gif: return "GIF"; case .audio: return "Audio" } }
    public var ext: String { switch self { case .video: return "mp4"; case .gif: return "gif"; case .audio: return "m4a" } }
}

public enum VideoCodecChoice: String, Codable, CaseIterable, Sendable {
    case h264, hevc
    public var title: String { self == .h264 ? "H.264 (plays everywhere)" : "HEVC (half the size)" }
}

/// How hard a video is compressed: bits spent per pixel of each frame.
public enum VideoQuality: String, Codable, CaseIterable, Sendable {
    case maximum, high, balanced, small, tiny
    public var title: String {
        switch self { case .maximum: return "Maximum"; case .high: return "High"; case .balanced: return "Balanced"; case .small: return "Small"; case .tiny: return "Smallest" }
    }
    /// H.264 bits per pixel per frame; HEVC needs about 60 % of it for the same look.
    public var bitsPerPixel: Double {
        switch self { case .maximum: return 0.2; case .high: return 0.12; case .balanced: return 0.075; case .small: return 0.045; case .tiny: return 0.026 }
    }
}

/// How hard a GIF is squeezed: fewer shades per color and repeated frames merged.
public enum GIFCompression: String, Codable, CaseIterable, Sendable {
    case best, balanced, small, smallest
    public var title: String { switch self { case .best: return "Best Look"; case .balanced: return "Balanced"; case .small: return "Small"; case .smallest: return "Smallest" } }
    /// Shades per color channel before the GIF palette is made (0: untouched).
    public var levels: Int { switch self { case .best: return 0; case .balanced: return 32; case .small: return 16; case .smallest: return 8 } }
    /// How different (0–255, average per pixel of a small sample) a frame must be to be kept.
    public var mergeThreshold: Double { switch self { case .best: return 0; case .balanced: return 1.5; case .small: return 3; case .smallest: return 5 } }
    /// Bytes per pixel per frame the estimate assumes.
    public var bytesPerPixel: Double { switch self { case .best: return 0.42; case .balanced: return 0.3; case .small: return 0.22; case .smallest: return 0.15 } }
}

public struct VideoExportSettings: Codable, Equatable, Sendable {
    public var codec = VideoCodecChoice.hevc
    public var quality = VideoQuality.balanced
    /// The longest side in pixels; nil keeps the source's.
    public var maxSide: Double? = 1920
    /// Frames per second; nil keeps the source's (60 at most).
    public var frameRate: Double?
    /// Megabits per second chosen by hand; nil follows `quality`.
    public var customMbps: Double?
    public var audioKbps = 160
    public init() {}
}

public struct GIFExportSettings: Codable, Equatable, Sendable {
    public var maxSide = 540.0
    public var frameRate = 15.0
    /// 0 plays forever.
    public var loops = 0
    /// Forward, then backward.
    public var boomerang = false
    /// Playback speed of the GIF (2: twice as fast).
    public var speed = 1.0
    public var compression = GIFCompression.balanced
    public init() {}
}

public enum ExportPlanning {
    public static let maxVideoSide = 3840.0
    public static let gifSides: [Double] = [240, 320, 400, 480, 540, 640, 720, 960, 1080]
    public static let gifRates: [Double] = [5, 8, 10, 12, 15, 20, 24, 30]
    public static let gifFrameLimit = 1_800
    public static let videoSides: [Double?] = [nil, 3840, 2560, 1920, 1280, 960, 720, 480]
    public static let frameRates: [Double?] = [nil, 60, 30, 25, 24, 15]
    public static let audioRates = [320, 256, 192, 160, 128, 96, 64]

    /// An encoder-friendly size: the source fitted inside `maxSide` (never larger than the source),
    /// both sides even and at least 2.
    public static func size(width: Double, height: Double, maxSide: Double?) -> (width: Int, height: Int) {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return (2, 2) }
        let limit = min(maxSide.map { $0.isFinite && $0 > 0 ? $0 : maxVideoSide } ?? maxVideoSide, maxVideoSide)
        let scale = min(1, limit / max(width, height))
        func even(_ value: Double) -> Int { max(2, Int((value * scale / 2).rounded(.down)) * 2) }
        return (even(width), even(height))
    }

    /// The frame rate written: the choice, never above the source's (when known) or 60.
    public static func frameRate(source: Double, chosen: Double?) -> Double {
        let known = source.isFinite && source >= 1 ? min(source, 60) : 30
        guard let chosen, chosen.isFinite, chosen >= 1 else { return known }
        return min(chosen, known, 60)
    }

    /// Video bits per second for a size and rate: the quality's bits per pixel (HEVC about 60 %),
    /// or the custom rate, kept between 0.1 and 200 Mb/s.
    public static func videoBitrate(width: Int, height: Int, fps: Double, settings: VideoExportSettings) -> Int {
        if let mbps = settings.customMbps, mbps.isFinite, mbps > 0 { return Int(min(200, max(0.1, mbps)) * 1_000_000) }
        let pixels = Double(max(2, width)) * Double(max(2, height)) * (fps.isFinite && fps > 0 ? fps : 30)
        let factor = settings.codec == .hevc ? 0.6 : 1
        return Int(min(200_000_000, max(100_000, pixels * settings.quality.bitsPerPixel * factor)))
    }

    /// Bytes of a video of `duration` seconds at these rates (container overhead included).
    public static func videoBytes(duration: Double, videoBitrate: Int, audioKbps: Int?) -> Int64 {
        guard duration.isFinite, duration > 0 else { return 0 }
        let bits = Double(max(0, videoBitrate)) + Double(max(0, audioKbps ?? 0)) * 1000
        return Int64(duration * bits / 8 * 1.015)
    }

    /// Source times (seconds) of every GIF frame: `fps` frames a second of the GIF, `speed` times
    /// the source's pace, then backward for a boomerang (its ends not repeated). At most
    /// `gifFrameLimit` frames.
    public static func gifTimes(duration: Double, settings: GIFExportSettings) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [] }
        let fps = min(60, max(1, settings.frameRate.isFinite ? settings.frameRate : 15))
        let speed = min(8, max(0.125, settings.speed.isFinite ? settings.speed : 1))
        let step = speed / fps
        let count = max(1, Int((duration / step).rounded(.up)))
        var times = (0..<min(count, gifFrameLimit)).map { min(duration, Double($0) * step) }
        if settings.boomerang, times.count > 2 {
            times += times.dropFirst().dropLast().reversed()
            if times.count > gifFrameLimit { times.removeSubrange(gifFrameLimit...) }
        }
        return times
    }

    /// A GIF's size, as the estimate shown before making it.
    public static func gifBytes(duration: Double, width: Int, height: Int, settings: GIFExportSettings) -> Int64 {
        let frames = gifTimes(duration: duration, settings: settings).count
        return Int64(Double(frames) * Double(max(0, width)) * Double(max(0, height)) * settings.compression.bytesPerPixel)
    }

    /// The GIF frame delay: one frame of the GIF's own rate, in hundredths (what GIF stores), at least 2.
    public static func gifDelay(settings: GIFExportSettings) -> Double {
        let fps = min(60, max(1, settings.frameRate.isFinite ? settings.frameRate : 15))
        return max(2, (100 / fps).rounded()) / 100
    }
}
