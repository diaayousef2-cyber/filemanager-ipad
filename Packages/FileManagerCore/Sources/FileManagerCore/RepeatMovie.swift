import Foundation

/// Many consecutive passes of one short clip as a single seekable file, so a decoder that plays it
/// never meets an end, a seek or a second input: one timeline, one decoder, no switch.
///
/// One pass is kept in memory, still compressed, and addressed again and again; only the small
/// index before it is written out for every pass. Nothing is re-encoded and nothing reaches disk.
///
/// The clip's own tables are read into plain samples and written again, so what players tolerate
/// but a strict copy would not is fine here: sound a little longer or shorter than the picture,
/// data and timecode tracks, several media blocks, extra index boxes. What would show something
/// other than the clip (a trimmed recording, a first picture that is not a clean start) is refused.
public struct RepeatMovie: Sendable {
    /// Clips up to this long play as one timeline.
    public static let longest = 30.0
    /// The whole clip stays in memory while it plays.
    public static let byteLimit = 64 * 1_048_576
    /// Sound may end this much before or after the picture without changing the length of a pass.
    static let slack = 0.15
    static let maxSamples = 1_000_000
    static let headerLimit = 16 * 1_048_576

    public let header: Data
    public let payload: Data
    /// One pass, in seconds of the picture's own clock.
    public let duration: Double
    /// The whole file's length, restored when playback returns to the file itself.
    public let sourceDuration: Double
    public let repeats: Int
    /// The clip has sound that is not in this source (only when that was asked for).
    public let omitsAudio: Bool
    public var length: UInt64 { UInt64(header.count) + UInt64(payload.count) * UInt64(repeats) }

    /// A big-endian 8-byte time inside the payload that moves on by `step` with every pass
    /// (Matroska keeps its times beside the pictures; MP4 keeps them in the index).
    struct Stamp: Sendable { let offset: Int; let first: UInt64 }
    let stamps: [Stamp]
    let stampStep: UInt64

    init(header: Data, payload: Data, duration: Double, sourceDuration: Double, repeats: Int, omitsAudio: Bool, stamps: [Stamp] = [], stampStep: UInt64 = 0) {
        self.header = header; self.payload = payload; self.duration = duration; self.sourceDuration = sourceDuration
        self.repeats = repeats; self.omitsAudio = omitsAudio; self.stamps = stamps; self.stampStep = stampStep
    }

    /// The sound of the whole file, decoded with its edits applied: 16-bit little-endian samples
    /// from the file's start. Compressed sound begins and ends with padding, which would be heard
    /// (or force a seek) at every turn.
    public struct PCM: Sendable {
        public let bytes: Data
        public let rate: Int
        public let channels: Int
        public init?(bytes: Data, rate: Int, channels: Int) {
            guard (8_000...48_000).contains(rate), (1...2).contains(channels),
                  !bytes.isEmpty, bytes.count % (channels * 2) == 0,
                  bytes.count <= (Int(RepeatMovie.longest) * rate + rate) * channels * 2 else { return nil }
            self.bytes = bytes; self.rate = rate; self.channels = channels
        }
    }

    static func invalid() -> FMError { .invalidData }

    /// Copies across header and virtual media boundaries without allocating a slice or
    /// materializing the repeated movie.
    public func read(offset: UInt64, into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard count > 0, offset < length else { return 0 }
        var at = offset, done = 0
        let wanted = Int(min(UInt64(count), length - offset))
        while done < wanted {
            let bytes: Data, index: Int
            var pass: UInt64?
            if at < UInt64(header.count) { bytes = header; index = Int(at) }
            else {
                let place = (at - UInt64(header.count)).quotientAndRemainder(dividingBy: UInt64(payload.count))
                bytes = payload; index = Int(place.remainder); pass = place.quotient
            }
            let take = min(wanted - done, bytes.count - index), target = buffer.advanced(by: done)
            bytes.withUnsafeBytes { raw in target.update(from: raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: index), count: take) }
            if let pass, !stamps.isEmpty { stamp(pass, from: index, count: take, into: target) }
            done += take; at += UInt64(take)
        }
        return done
    }

    /// Writes the times of `pass` over the bytes just copied (payload `from..<from + count`).
    private func stamp(_ pass: UInt64, from: Int, count: Int, into target: UnsafeMutablePointer<UInt8>) {
        var low = 0, high = stamps.count
        while low < high { let mid = (low + high) / 2; if stamps[mid].offset + 8 <= from { low = mid + 1 } else { high = mid } }
        while low < stamps.count, stamps[low].offset < from + count {
            let value = stamps[low].first + pass * stampStep
            for i in 0..<8 {
                let place = stamps[low].offset + i - from
                if place >= 0, place < count { target[place] = UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * i)) }
            }
            low += 1
        }
    }
}
