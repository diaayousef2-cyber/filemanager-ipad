import Foundation

/// Transport streams and fragmented MP4 files have no index to repeat. Their packets are put, as they
/// are, into a plain MP4 in memory first; `make` then repeats that.
extension RepeatMovie {
    /// The clip as a plain MP4 and its length, or nil when it is one already or cannot be made into one
    /// (a codec the muxer does not know).
    public static func plainMovie(_ data: Data) -> (data: Data, duration: Double)? {
        guard data.startIndex == 0, data.count <= byteLimit, !Task.isCancelled else { return nil }
        let open: () throws -> MediaSampleSource
        if isTransportStream(data) { open = { TSSampleSource(DataByteSource(data)) } }
        else if isFragmented(data) { open = { FragmentSampleSource(DataByteSource(data)) } }
        else { return nil }
        let muxer = MP4Muxer(inputs: [MP4Muxer.Input(open: open)])
        guard let summary = try? muxer.prepare(), summary.duration > 0, summary.duration <= longest + 1, summary.videoCodec != nil,
              summary.length > 0, summary.length <= Int64(byteLimit), let reader = try? muxer.reader() else { return nil }
        var movie = Data(); movie.reserveCapacity(Int(summary.length))
        while true {
            guard !Task.isCancelled, let piece = try? reader.read(1_048_576) else { return nil }
            if piece.isEmpty { break }
            movie.append(piece)
            guard movie.count <= Int(summary.length) else { return nil }
        }
        return movie.count == Int(summary.length) ? (movie, summary.duration) : nil
    }

    static func isTransportStream(_ data: Data) -> Bool {
        data.count >= 188 * 3 && (0..<3).allSatisfy { data[$0 * 188] == 0x47 }
    }

    /// An MP4 whose pictures are listed in fragments: a `moof` at the top level.
    static func isFragmented(_ data: Data) -> Bool {
        var at = 0, movie = false
        while at + 8 <= data.count {
            var size = data[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: data[(at + 4)..<(at + 8)], as: UTF8.self)
            if at == 0, !["ftyp", "styp", "moov"].contains(type) { return false }
            if type == "moov" { movie = true }
            if type == "moof" { return movie }
            if size == 1 {
                guard at + 16 <= data.count else { return false }
                size = data[(at + 8)..<(at + 16)].reduce(0) { $0 > Int.max >> 8 ? Int.max : $0 << 8 | Int($1) }
            }
            guard size >= 8, size <= data.count - at else { return false }
            at += size
        }
        return false
    }
}
