import Foundation

/// The durable subtitle spool has one [UInt32 length, UInt32 region, bytes] record per downloaded
/// piece. Decode in one sequential pass. A separate MP4 initialization record must remain in effect
/// for later media records, and the rendered output must use the region of its sample, not read-ahead.
public enum FramedCaptions {
    public static func document(_ source: MediaByteSource, hls: Bool, shifts: [Int: Double]) throws -> String? {
        let frames = Frames(source)
        var cues: [SubtitleMerge.Cue] = [], textBytes = 0, recognized = false
        func add(_ cue: SubtitleMerge.Cue) throws {
            let n = cue.text.utf8.count + cue.settings.utf8.count
            guard cues.count < SubtitleMerge.maximumCues, n <= 32 * 1_048_576 - textBytes else { throw FMError.tooLarge }
            textBytes += n; cues.append(cue)
        }
        while let piece = try frames.peek() {
            try Task.checkCancellation()
            switch piece.kind {
            case .fragmentedMP4:
                let bytes = JoinedFragments(frames)
                let media = FragmentSampleSource(bytes, kinds: [.text], regionAtPosition: { bytes.region(at: $0) })
                var hasSample = false
                while let sample = try media.next() {
                    hasSample = true
                    try Task.checkCancellation()
                    let track = media.tracks[sample.track], scale = Double(track.timescale)
                    let shift = shifts[sample.region] ?? shifts[0] ?? 0
                    guard track.descriptions.indices.contains(sample.description) else { throw FMError.invalidData }
                    let entry = track.descriptions[sample.description]
                    guard entry.count >= 8 else { throw FMError.invalidData }
                    let codec = String(decoding: entry.dropFirst(4).prefix(4), as: UTF8.self)
                    if codec == "wvtt" {
                        let start = (Double(sample.dts) + Double(sample.cts)) / scale + shift
                        try SubtitleMerge.checkedWVTT(sample.data, start: start, end: start + Double(sample.duration) / scale).forEach(add)
                    } else if codec == "stpp" {
                        // In an MP4 track, TTML document times are relative to the track origin,
                        // not to each individual sample. Apply the period's shift once.
                        try SubtitleMerge.checkedTTML(sample.data, offset: shift).forEach(add)
                    } else { throw FMError.unsupported("This subtitle track uses an unsupported MP4 text format.") }
                }
                guard hasSample else { throw FMError.invalidData }
            default:
                guard piece.remaining <= (piece.kind == .ttml ? 32 : 16) * 1_048_576 else { throw FMError.tooLarge }
                try SubtitleMerge.checkedText(frames.take(piece.remaining), kind: piece.kind, region: piece.region, shifts: shifts, hls: hls, yield: add)
            }
            recognized = true
        }
        // An empty, valid text track is a completed selection, unlike corrupt bytes or a missing track.
        return recognized ? SubtitleMerge.document(cues) : nil
    }

    private struct Piece { var remaining: Int; let kind: StreamPayload, region: Int }
    private final class Frames {
        let input: BufferedByteSource
        var current: Piece?
        var count = 0
        init(_ source: MediaByteSource) { input = BufferedByteSource(source) }
        func peek() throws -> Piece? {
            if let current { return current }
            while true {
                let header = try input.read(8)
                if header.isEmpty { return nil }
                guard header.count == 8 else { throw FMError.invalidData }
                var r = MP4ByteReader(header)
                let length = Int(try r.u32()), region = Int(try r.u32())
                count += 1
                guard length <= 512 * 1_048_576, count <= 200_000 else { throw FMError.tooLarge }
                if length == 0 { continue }
                let prefix = try input.peek(min(length, 512))
                let item = Piece(remaining: length, kind: StreamPayload.sniff(prefix).kind, region: region)
                current = item; return item
            }
        }
        func take(_ count: Int) throws -> Data {
            guard let item = current, count > 0, count <= item.remaining else { throw FMError.invalidData }
            let data = try input.read(count)
            guard data.count == count else { throw FMError.invalidData }
            if item.remaining == count { current = nil } else { current?.remaining -= count }
            return data
        }
    }

    /// Provides one logical movie across contiguous fMP4 records without holding their payload.
    /// Seeing the next text format is an end-of-stream for this movie, not a consumed record.
    private final class JoinedFragments: MediaByteSource {
        let frames: Frames
        var position: Int64 = 0, changes: [(at: Int64, region: Int)] = []
        init(_ frames: Frames) { self.frames = frames }
        func read(_ count: Int) throws -> Data {
            var result = Data()
            while result.count < count, let piece = try frames.peek(), piece.kind == .fragmentedMP4 {
                try Task.checkCancellation()
                if changes.last?.region != piece.region { changes.append((position, piece.region)) }
                let bytes = try frames.take(min(count - result.count, piece.remaining))
                position += Int64(bytes.count)
                if result.isEmpty { result = bytes } else { result.append(bytes) }
            }
            return result
        }
        func region(at offset: Int64) -> Int {
            var low = 0, high = changes.count
            while low < high { let mid = (low + high) / 2; if changes[mid].at <= offset { low = mid + 1 } else { high = mid } }
            return low > 0 ? changes[low-1].region : 0
        }
    }
}
