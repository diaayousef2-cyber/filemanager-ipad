import Foundation

/// A square window in normalized upright-frame coordinates. A window wider or taller than the
/// image includes letterbox space, never padding both axes. Square in
/// pixels: `width * frameWidth == height * frameHeight`.
public struct ThumbnailCrop: Hashable, Sendable {
    public enum Matte: String, Hashable, Sendable { case adaptive, black }
    public var matte: Matte
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double, y: Double, width: Double, height: Double, matte: Matte = .adaptive) {
        self.x = x; self.y = y; self.width = width; self.height = height; self.matte = matte
    }

    /// The largest square in the middle of a frame of this width-to-height ratio (aspect fill).
    public static func centered(aspect: Double) -> ThumbnailCrop {
        guard aspect.isFinite, aspect > 0 else { return ThumbnailCrop(x: 0, y: 0, width: 1, height: 1) }
        if aspect >= 1 { let width = 1 / aspect; return ThumbnailCrop(x: (1 - width) / 2, y: 0, width: width, height: 1) }
        return ThumbnailCrop(x: 0, y: (1 - aspect) / 2, width: 1, height: aspect)
    }
    /// The largest square at the top of a frame (documents: the start of the first page).
    public static func top(aspect: Double) -> ThumbnailCrop {
        var crop = centered(aspect: aspect); crop.y = 0; return crop
    }
    public var padded: Bool { width > 1 + 1e-6 || height > 1 + 1e-6 }

    public var valid: Bool {
        // In a filled axis the window stays inside the media; in a padded
        // axis the media stays inside the window. Bound untrusted transforms.
        func inside(_ coordinate: Double, _ extent: Double) -> Bool {
            guard coordinate.isFinite, extent.isFinite, (1.0 / (131_072 * 12)...131_072).contains(extent) else { return false }
            return coordinate >= min(0, 1 - extent) - 1e-6 && coordinate <= max(0, 1 - extent) + 1e-6
        }
        return inside(x, width) && inside(y, height) && min(width, height) <= 1 + 1e-6
    }
}

/// What a video's thumbnail is, chosen by the person in the thumbnail editor and stored with the
/// file (the private library's record, a public file's extended attribute), so it follows renames
/// and moves and goes with the file. No choice means a still a moment in, cropped to the middle.
public struct ThumbnailChoice: Hashable, Sendable {
    public enum Mode: UInt8, Sendable { case still = 1, live = 2 }
    public var mode: Mode
    /// New with every save: rendered images of an older choice are never shown again.
    public var revision: UUID
    /// Still: the frame. Live: the segment's first frame.
    public var start: Double
    /// Live: the segment's last frame. Still: equal to `start`.
    public var end: Double
    /// Live: frames in the loop (at least two). Still: 1.
    public var frames: Int
    /// The square shown; nil is the middle square.
    public var crop: ThumbnailCrop?
    /// Live: how the frames take turns.
    public var motion: LiveMotion

    public init(mode: Mode, revision: UUID = UUID(), start: Double, end: Double? = nil, frames: Int = 1, crop: ThumbnailCrop? = nil, motion: LiveMotion = LiveMotion()) {
        self.mode = mode; self.revision = revision; self.start = start; self.end = end ?? start
        self.frames = mode == .still ? 1 : frames; self.crop = crop; self.motion = mode == .still ? LiveMotion() : motion
    }
    public static func still(at seconds: Double, crop: ThumbnailCrop? = nil) -> ThumbnailChoice { ThumbnailChoice(mode: .still, start: seconds, crop: crop) }
    /// The revision of a bare poster time from older records (flag 0x10).
    public static let legacy = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    /// Names everything that changes the rendered images. The motion does not: it shows the same ones.
    public var variant: String {
        var images = self
        images.motion = LiveMotion()
        return images.encoded().base64EncodedString()
    }

    /// Nothing about it would look different.
    public func samePresentation(as other: ThumbnailChoice) -> Bool { sameImages(as: other) && motion == other.motion }
    /// The same rendered images, whatever the motion.
    public func sameImages(as other: ThumbnailChoice) -> Bool {
        mode == other.mode && start == other.start && end == other.end && frames == other.frames && crop == other.crop
    }
    /// Under the revision of `other` when both have the same images, so that those already made stay in use.
    public func keepingImages(of other: ThumbnailChoice?) -> ThumbnailChoice {
        guard let other, sameImages(as: other) else { return self }
        var kept = self
        kept.revision = other.revision
        return kept
    }

    public var valid: Bool {
        guard start.isFinite, end.isFinite, start >= 0, end >= start, crop?.valid ?? true else { return false }
        switch mode {
        case .still: return frames == 1 && motion == LiveMotion()
        case .live: return (LiveFramePlan.minimumFrames...LiveFramePlan.maximumFrames).contains(frames) && end - start >= LiveFramePlan.minimumLength - 1e-9
        }
    }

    // MARK: Encoding

    /// Version 1: version, mode, flags (bit 0: crop; bit 1: black matte; bits 2 to 5: `LiveMotion`), revision, start, end, frames (u16), crop
    /// (four Float64). 37 or 69 bytes, little-endian.
    public func encoded() -> Data {
        var writer = ByteWriter(capacity: 69)
        writer.u8(1); writer.u8(mode.rawValue); writer.u8((crop.map { $0.matte == .black ? 3 : 1 } ?? 0) | motion.bits)
        writer.uuid(revision); writer.f64(start); writer.f64(end); writer.u16(UInt16(clamping: frames))
        if let crop { writer.f64(crop.x); writer.f64(crop.y); writer.f64(crop.width); writer.f64(crop.height) }
        return writer.data
    }
    /// Nil for anything that is not a valid version-1 choice.
    public init?(encoded data: Data) {
        guard data.count == 37 || data.count == 69 else { return nil }
        let decoded: ThumbnailChoice? = data.withUnsafeBytes { raw in
            var reader = ByteReader(raw)
            guard (try? reader.u8()) == 1, let rawMode = try? reader.u8(), let mode = Mode(rawValue: rawMode), let flags = try? reader.u8(),
                  [0, 1, 3].contains(flags & ~LiveMotion.mask), let motion = LiveMotion(bits: flags),
                  let revision = try? reader.uuid(), let start = try? reader.f64(), let end = try? reader.f64(), let frames = try? reader.u16() else { return nil }
            var crop: ThumbnailCrop?
            if flags & 1 != 0 {
                guard let x = try? reader.f64(), let y = try? reader.f64(), let width = try? reader.f64(), let height = try? reader.f64() else { return nil }
                crop = ThumbnailCrop(x: x, y: y, width: width, height: height, matte: flags & 2 != 0 ? .black : .adaptive)
            }
            guard reader.remaining == 0 else { return nil }
            var choice = ThumbnailChoice(mode: mode, revision: revision, start: start, end: end, frames: Int(frames), crop: crop)
            choice.frames = Int(frames); choice.motion = motion
            return choice
        }
        guard let decoded, decoded.valid else { return nil }
        self = decoded
    }
}

/// Frame times of a live thumbnail: `count` frames from `start` to `end`, evenly spaced, the first
/// and last always included (a 4-second segment with 5 frames: 0, 1, 2, 3 and 4 seconds in).
public enum LiveFramePlan {
    public static let minimumFrames = 2
    public static let maximumFrames = 300
    /// What the slider covers in fine steps; more can be typed.
    public static let usualFrames = 60
    /// The shortest time a frame shows, in seconds.
    public static let shortestFrame = 1.0 / 30
    /// The shortest segment, in seconds.
    public static let minimumLength = 0.1
    /// Frames stop this far before the end of the video, where a picture still exists.
    public static let tail = 1.0 / 120

    public static func clampedCount(_ count: Int) -> Int { min(max(minimumFrames, count), maximumFrames) }

    /// Ascending times inside the video (when its length is known).
    public static func times(start: Double, end: Double, count: Int, duration: Double?) -> [Double] {
        let count = clampedCount(count)
        var from = start.isFinite ? max(0, start) : 0
        var to = end.isFinite ? max(from, end) : from
        if let duration, duration.isFinite, duration > 0 {
            let last = max(0, duration - tail)
            to = min(to, last); from = min(from, to)
        }
        let step = (to - from) / Double(count - 1)
        return (0..<count).map { index in index == count - 1 ? to : from + step * Double(index) }
    }
    /// How long each frame shows: the real spacing of the frames, kept between a 30th of a second
    /// and one second so long segments still move and short ones do not flicker.
    public static func interval(start: Double, end: Double, count: Int) -> Double {
        let spacing = (end - start) / Double(clampedCount(count) - 1)
        guard spacing.isFinite else { return 1 }
        return min(1, max(shortestFrame, spacing))
    }
    /// A segment inside a video of `duration` seconds, at least `minimumLength` long when the
    /// video allows it.
    public static func segment(start: Double, end: Double, duration: Double) -> (start: Double, end: Double) {
        guard duration.isFinite, duration > 0 else { return (0, 0) }
        let length = min(duration, max(minimumLength, (end.isFinite ? end : 0) - (start.isFinite ? start : 0)))
        let from = min(max(0, start.isFinite ? start : 0), duration - length)
        return (from, from + length)
    }
}

/// The still a video shows when nothing was chosen, and the sizes thumbnails are rendered at.
public enum ThumbnailPlan {
    /// A moment in (opening frames are often black): a tenth of the way, at most ten seconds.
    public static func defaultStillTime(duration: Double?) -> Double {
        guard let duration, duration.isFinite, duration > 0 else { return 0 }
        return min(duration * 0.1, 10)
    }
    /// A chosen time kept inside the video.
    public static func stillTime(_ chosen: Double, duration: Double?) -> Double {
        guard chosen.isFinite, chosen >= 0 else { return defaultStillTime(duration: duration) }
        guard let duration, duration.isFinite, duration > 0 else { return chosen }
        return min(chosen, max(0, duration - LiveFramePlan.tail))
    }
    /// Square sizes in pixels. A cell renders at the smallest that covers it, so a few files per
    /// item serve every tile size.
    public static let buckets = [128, 256, 384, 512, 768, 1024]
    public static func bucket(pixels: Double) -> Int {
        guard pixels.isFinite else { return buckets[3] }
        return buckets.first { Double($0) >= pixels - 0.5 } ?? buckets[buckets.count - 1]
    }
    /// What may stand in for a picture of `bucket` pixels that is not at hand, the best first: the next larger ones,
    /// which hold everything it shows, then the smaller ones from the largest down.
    public static func standIns(for bucket: Int) -> [Int] { buckets.filter { $0 > bucket } + buckets.filter { $0 < bucket }.reversed() }
    /// A picture of `side` pixels is as good as one of `bucket`: large enough, and not so large that drawing it small would flicker.
    public static func satisfies(_ side: Int, bucket: Int) -> Bool { side >= bucket && side <= bucket * 3 }

    /// All of the chosen moments are kept: what does not fit the memory is taken from the size of the pictures, never
    /// from their number. With the roomy budget a loop of 60 frames has 320 pixels and one of 40 has 384; past 170
    /// frames, 192 pixels are kept with two bytes each. The small budget is for processes with little memory.
    public static let livePixelBudget = 24 * 1_048_576
    public static let smallLivePixelBudget = 9 * 1_048_576
    public static func liveBucket(pixels: Double, frames: Int, budget: Int = livePixelBudget) -> Int {
        // A short loop on a large tile is as sharp as the still it takes the place of.
        let requested = bucket(pixels: pixels), count = LiveFramePlan.clampedCount(frames)
        let sides = [1024, 768, 512, 384, 320, 256, 192].filter { $0 <= requested }
        if let side = sides.first(where: { $0 * $0 * 4 * count <= budget }) { return side }
        return requested >= 192 && 192 * 192 * 2 * count <= budget ? 192 : 128
    }
}

extension ThumbnailPlan {
    /// Bytes for each decoded pixel of a loop of this many frames at its `liveBucket`.
    public static func liveBytesPerPixel(side: Int, frames: Int, budget: Int = livePixelBudget) -> Int {
        side * side * 4 * LiveFramePlan.clampedCount(frames) <= budget ? 4 : 2
    }
}

/// Where a square crop box sits on a frame in the thumbnail editor. Lengths are in crop-box
/// sides: at zoom 1 the frame's shorter side equals the box. The offset moves the frame's center
/// away from the box's center.
public struct CropPlacement: Hashable, Sendable {
    public var zoom: Double
    public var offsetX: Double
    public var offsetY: Double
    public init(zoom: Double = 1, offsetX: Double = 0, offsetY: Double = 0) { self.zoom = zoom; self.offsetX = offsetX; self.offsetY = offsetY }

    public static let maximumZoom = 12.0

    private static func ratio(_ aspect: Double) -> Double {
        guard aspect.isFinite, aspect > 0 else { return 1 }
        return min(131_072, max(1.0 / 131_072, aspect))
    }
    /// At full fit the long side meets the crop boundary, even for panoramas.
    public static func minimumZoom(aspect: Double) -> Double {
        let aspect = ratio(aspect)
        return min(aspect, 1 / aspect)
    }
    /// The frame's drawn size, in box sides.
    public static func size(aspect: Double, zoom: Double) -> (width: Double, height: Double) {
        let aspect = Self.ratio(aspect)
        return aspect >= 1 ? (aspect * zoom, zoom) : (zoom, zoom / aspect)
    }
    /// In a letterboxed axis, pan between its two edges without losing any pixels.
    public func clamped(aspect: Double) -> CropPlacement {
        let zoom = min(Self.maximumZoom, max(Self.minimumZoom(aspect: aspect), zoom.isFinite ? zoom : 1))
        let size = Self.size(aspect: aspect, zoom: zoom)
        let limitX = abs(size.width - 1) / 2, limitY = abs(size.height - 1) / 2
        func clamp(_ value: Double, _ limit: Double) -> Double { value.isFinite ? min(limit, max(-limit, value)) : 0 }
        return CropPlacement(zoom: zoom, offsetX: clamp(offsetX, limitX), offsetY: clamp(offsetY, limitY))
    }
    /// The part of the frame inside the box.
    public func crop(aspect: Double, matte: ThumbnailCrop.Matte = .adaptive) -> ThumbnailCrop {
        let placed = clamped(aspect: aspect)
        let size = Self.size(aspect: aspect, zoom: placed.zoom)
        let width = 1 / size.width, height = 1 / size.height
        let x = (size.width / 2 - placed.offsetX - 0.5) / size.width
        let y = (size.height / 2 - placed.offsetY - 0.5) / size.height
        return ThumbnailCrop(x: x, y: y, width: width, height: height, matte: matte)
    }
    /// The placement that shows `crop` in the box (the middle square for nil or an invalid crop).
    public init(crop: ThumbnailCrop?, aspect: Double) {
        guard let crop, crop.valid else { self.init(); return }
        let aspect = Self.ratio(aspect)
        let base = Self.size(aspect: aspect, zoom: 1)
        let zoom = 1 / (crop.width * base.width)
        let size = Self.size(aspect: aspect, zoom: zoom)
        self = CropPlacement(zoom: zoom, offsetX: size.width / 2 - 0.5 - crop.x * size.width, offsetY: size.height / 2 - 0.5 - crop.y * size.height).clamped(aspect: aspect)
    }
}

extension ThumbnailChoice: Codable {
    /// Coded as its binary form, so every store keeps one format.
    public init(from decoder: Decoder) throws {
        let data = try decoder.singleValueContainer().decode(Data.self)
        guard let choice = ThumbnailChoice(encoded: data) else { throw FMError.invalidData }
        self = choice
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(encoded())
    }
}
