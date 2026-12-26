import Foundation

/// Metadata belongs to the same cache slot as the picture(s), including private
/// sealing, variant invalidation, atomic replacement and eviction. No sidecar or
/// launch-time rewrite is necessary. Old frame-only packets remain ordinary hits.
public struct ThumbnailPacket: Sendable {
    public let frames: [Data]
    public let duration: Double?
    public init(frames: [Data], duration: Double?) {
        self.frames = frames
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }
    public var parts: [Data] {
        guard let duration else { return frames }
        var trailer = ByteWriter(capacity: 12)
        trailer.bytes(Self.tag); trailer.f64(duration)
        return frames + [trailer.data]
    }
    private static let tag = Array("DUR1".utf8)
    public init?(parts: [Data], expectedFrames: Int) {
        guard (1...LiveFramePlan.maximumFrames).contains(expectedFrames) else { return nil }
        if parts.count == expectedFrames { self.init(frames: parts, duration: nil); return }
        guard parts.count == expectedFrames + 1, let trailer = parts.last, trailer.count == 12 else { return nil }
        let duration = trailer.withUnsafeBytes { bytes -> Double? in
            var reader = ByteReader(bytes)
            guard let tag = try? reader.bytes(4), tag.elementsEqual(Self.tag),
                  let value = try? reader.f64(), value.isFinite, value > 0 else { return nil }
            return value
        }
        guard let duration else { return nil }
        self.init(frames: Array(parts.dropLast()), duration: duration)
    }
}
