import AVFoundation
import FileManagerCore

/// Apple's decoder's loop: one composition of the file up to the loop's end, then the loop again
/// and again. Video, the audio chosen and the subtitles chosen go in with the same ranges, so no
/// track ends before another at a turn (sound that is shorter leaves silence, never a wait; a
/// picture that is shorter stays, never a black gap).
enum LoopComposer {
    /// A recording edited after it was made: two players take turns instead.
    struct Edited: Error {}

    /// Snapshot the choice before leaving the main actor. Several tracks can
    /// share a language, and some files have no language tags at all.
    struct Selection: Sendable {
        let language: String?
        let index: Int?
    }

    nonisolated(unsafe) private static var copyKey: UInt8 = 0

    /// `backward` holds the pictures of the timeline's way back, which is silent.
    static func make(asset: AVURLAsset, timeline: LoopTimeline, audio: Selection?, legible: Selection?, backward: BackwardCopy? = nil) async throws -> AVComposition {
        var sources: [AVAssetTrack] = []
        if let video = try await asset.loadTracks(withMediaType: .video).first {
            // A trimmed or retimed recording (Photos keeps what was cut away and plays a window of it;
            // slow motion stretches parts of it) does not repeat as pieces: its picture stalls while
            // the clock runs. It plays as it is, and a second player takes the loop's turns. (A short
            // offset at the start is only the encoder's own delay.)
            guard EditedRecording.plain(try await video.load(.segments).map(times)) else { throw Edited() }
            sources.append(video)
        }
        if let sound = try await pick(try await asset.loadTracks(withMediaType: .audio), matching: audio) { sources.append(sound) }
        if let legible {
            var candidates: [AVAssetTrack] = []
            for type in [AVMediaType.subtitle, .text, .closedCaption] { candidates += try await asset.loadTracks(withMediaType: type) }
            if let text = try await pick(candidates, matching: legible, fallback: false) { sources.append(text) }
        }
        guard !sources.isEmpty else { throw FMError.unsupported("Nothing to loop in this file.") }
        let composition = AVMutableComposition()
        let start = CMTime(seconds: timeline.start, preferredTimescale: LoopTimeline.timescale)
        let end = CMTime(seconds: timeline.end, preferredTimescale: LoopTimeline.timescale)
        // Where this copy begins in the media: its time 0 is the media at `lead` (the timeline's
        // own mapping, so the picture and the clock always agree).
        let lead = CMTime(seconds: timeline.lead, preferredTimescale: LoopTimeline.timescale)
        let length = end - start
        var way: (source: AVAssetTrack, range: CMTimeRange)?
        if let back = timeline.back {
            guard let backward, let source = try await backward.movie.asset.loadTracks(withMediaType: .video).first else { throw FMError.invalidData }
            // Cut a hair inside its first picture: rounding must not show the one before it.
            way = (source, CMTimeRange(start: CMTime(seconds: backward.pictures.place(of: back.upperBound) + LoopTimeline.inside, preferredTimescale: LoopTimeline.timescale),
                                       duration: CMTime(seconds: timeline.backLength, preferredTimescale: LoopTimeline.timescale)))
        }
        for source in sources {
            guard let track = composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            track.naturalTimeScale = LoopTimeline.timescale
            let available = try await source.load(.timeRange), picture = source.mediaType == .video
            var filled = CMTime.zero
            /// Nothing until `to`; a picture instead stays on the moment of the media at `moment`.
            func wait(until to: CMTime, moment: CMTime) throws {
                guard to > filled else { return }
                let glimpse = CMTime(value: 1, timescale: 600)
                if picture, to - filled > glimpse {
                    try track.insertTimeRange(CMTimeRange(start: moment, duration: glimpse), of: source, at: filled)
                    track.scaleTimeRange(CMTimeRange(start: filled, duration: glimpse), toDuration: to - filled)
                } else { track.insertEmptyTimeRange(CMTimeRange(start: filled, end: to)) }
                filled = to
            }
            // The part of `from..<to` the source has, placed at `at`.
            func place(_ from: CMTime, _ to: CMTime, at: CMTime) throws {
                let range = CMTimeRange(start: from, end: to).intersection(available)
                guard range.duration > .zero else { return }
                let target = at + (range.start - from)
                try wait(until: target, moment: range.start)
                try track.insertTimeRange(range, of: source, at: target)
                filled = target + range.duration
                if picture, range.end < to { try wait(until: at + (to - from), moment: range.end - CMTime(value: 1, timescale: 600)) }
            }
            try place(lead, end, at: .zero)
            var at = end - lead
            func goBack() throws {
                guard let way else { return }
                if picture {
                    try wait(until: at, moment: end - CMTime(value: 1, timescale: 600))
                    try track.insertTimeRange(way.range, of: way.source, at: at)
                    filled = at + way.range.duration
                }
                at = at + way.range.duration
            }
            for _ in 0..<timeline.repeats {
                try Task.checkCancellation()
                try goBack()
                try place(start, end, at: at)
                at = at + length
            }
            try goBack()
            if filled < at { track.insertEmptyTimeRange(CMTimeRange(start: filled, end: at)) }
            if picture { track.preferredTransform = try await source.load(.preferredTransform) }
            try Task.checkCancellation()
        }
        guard let frozen = composition.copy() as? AVComposition else { throw FMError.invalidData }
        // The copy lives as long as anything plays it.
        if let backward, timeline.back != nil { objc_setAssociatedObject(frozen, &copyKey, backward, .OBJC_ASSOCIATION_RETAIN) }
        return frozen
    }

    /// Whether `asset` is a recording edited after it was made (see `EditedRecording`).
    static func isEdited(_ asset: AVAsset) async -> Bool {
        guard let video = try? await asset.loadTracks(withMediaType: .video).first, let segments = try? await video.load(.segments) else { return false }
        return !EditedRecording.plain(segments.map(times))
    }

    /// Where the picture ends (sound often goes on for a few hundredths of a second), and its frames
    /// per second.
    static func picture(_ asset: AVAsset) async -> (end: Double, rate: Double)? {
        guard let video = try? await asset.loadTracks(withMediaType: .video).first,
              let (range, rate) = try? await video.load(.timeRange, .nominalFrameRate) else { return nil }
        return (range.end.seconds.isFinite ? range.end.seconds : 0, rate.isFinite && rate > 0 ? Double(rate) : 0)
    }

    private static func times(_ segment: AVAssetTrackSegment) -> TrackSegmentTimes {
        let mapping = segment.timeMapping
        return TrackSegmentTimes(sourceStart: mapping.source.start.seconds, sourceDuration: mapping.source.duration.seconds,
                                 targetStart: mapping.target.start.seconds, targetDuration: mapping.target.duration.seconds, empty: segment.isEmpty)
    }

    /// The track playing `option` (by language), else the first enabled one (`fallback`).
    private static func pick(_ tracks: [AVAssetTrack], matching option: Selection?, fallback: Bool = true) async throws -> AVAssetTrack? {
        if let option, let wanted = option.language {
            var match: AVAssetTrack?
            for (index, track) in tracks.enumerated() {
                let tag = try await track.load(.extendedLanguageTag), code = try await track.load(.languageCode)
                if wanted == tag || (code.map { wanted.hasPrefix($0) } ?? false) {
                    if index == option.index { return track }
                    if match == nil { match = track }
                }
            }
            if let match { return match }
        }
        if let index = option?.index, tracks.indices.contains(index) { return tracks[index] }
        guard fallback else { return nil }
        for track in tracks {
            if try await track.load(.isEnabled) { return track }
        }
        return tracks.first
    }
}
