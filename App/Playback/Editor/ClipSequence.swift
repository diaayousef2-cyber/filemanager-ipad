import AVFoundation
import FileManagerCore

/// The resource loader keeps its own vault reader. A split, duplication, rebuilding preview
/// or export owns the same lease; the last consumer closes the reader, independent of the
/// lifetime of the editor. The vault still invalidates every live reader immediately on lock.
final class ClipSourceLease: Sendable {
    let loader: EncryptedAssetLoader
    private let vault: VaultStore
    init(loader: EncryptedAssetLoader, vault: VaultStore) { self.loader = loader; self.vault = vault }
    deinit {
        let reader = loader.reader, vault = self.vault
        reader.revoke()
        Task { await vault.release(reader) }
    }
}

/// One clip of a Clip Studio project: a range of a source video at a speed.
struct ClipSpec: @unchecked Sendable {
    let asset: AVURLAsset
    let start: Double
    let end: Double
    let speed: Double
    let muted: Bool
}

/// The shape of a Clip Studio result.
enum ClipShape: String, CaseIterable, Codable {
    case first, wide, tall, square, classic
    var title: String {
        switch self { case .first: return "Like the First Clip"; case .wide: return "Wide 16:9"; case .tall: return "Tall 9:16"; case .square: return "Square 1:1"; case .classic: return "Classic 4:3" }
    }
    var aspect: Double? {
        switch self { case .first: return nil; case .wide: return 16.0 / 9; case .tall: return 9.0 / 16; case .square: return 1; case .classic: return 4.0 / 3 }
    }
}

/// How clips are put together: the shape, fit or fill, transitions, fades and the sound mix.
struct ClipStyle: Equatable, Codable {
    var shape = ClipShape.first
    /// Fill the frame (cropping) instead of fitting inside it (with bars).
    var fill = false
    /// Seconds of cross-fade between clips; 0 cuts.
    var transition = 0.0
    var fadeIn = false
    var fadeOut = false
    /// The clips' own sound under a soundtrack (otherwise the soundtrack replaces it).
    var keepClipSound = false
    var clipVolume: Float = 1
    var musicVolume: Float = 1
}

extension VideoRendering {
    struct SequenceResult {
        let composition: AVMutableComposition
        let video: AVVideoComposition
        let mix: AVAudioMix?
        let duration: CMTime
        let fullSize: CGSize
    }

    /// Preview and full export use the same geometry from the first actual track.
    /// Computing the full-size estimate never builds a second composition.
    static func sequenceSize(first: CGSize, shape: ClipShape, maxSide: Double) -> CGSize {
        guard let aspect = shape.aspect else { return outputSize(upright: first, edits: VideoEdits(), maxSide: maxSide) }
        let long = min(maxSide, max(first.width, first.height))
        let size = ExportPlanning.size(width: aspect >= 1 ? long : long * aspect,
                                       height: aspect >= 1 ? long / aspect : long, maxSide: maxSide)
        return CGSize(width: size.width, height: size.height)
    }

    /// Joins clips one after another (each trimmed and re-timed) on two alternating tracks, so
    /// neighbours can cross-fade; every clip is fitted (or cropped) into the chosen shape; an optional
    /// soundtrack loops under the whole edit. Returns the composition, its picture and its sound mix.
    static func sequence(_ clips: [ClipSpec], soundtrack: AVURLAsset?, style: ClipStyle, maxSide: Double) async throws -> SequenceResult {
        guard !clips.isEmpty, clips.count <= 100 else { throw FMError.unsupported("Add between 1 and 100 clips.") }
        let composition = AVMutableComposition()
        func track(_ type: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
            return track
        }
        let videos = [try track(.video), try track(.video)], sounds = [try track(.audio), try track(.audio)]
        struct Placed { var range: CMTimeRange; var lane: Int; var transform: CGAffineTransform; var upright: CGSize; var fadeIn: CMTime; var sound: Bool }
        var placed: [Placed] = []
        var cursor = CMTime.zero
        var fps = 0.0
        for (index, clip) in clips.enumerated() {
            try Task.checkCancellation()
            guard clip.start.isFinite, clip.end.isFinite, clip.end - clip.start >= 0.05, (0.25...4).contains(clip.speed),
                  let source = try await clip.asset.loadTracks(withMediaType: .video).first else { throw FMError.unsupported("Every clip needs a video track Apple's editor supports.") }
            let range = CMTimeRange(start: CMTime(seconds: clip.start, preferredTimescale: LoopTimeline.timescale), end: CMTime(seconds: clip.end, preferredTimescale: LoopTimeline.timescale))
            let length = clip.speed == 1 ? range.duration : CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / clip.speed)
            // A cross-fade takes at most half of either clip.
            var overlap = CMTime.zero
            if index > 0, style.transition > 0, let previous = placed.last {
                overlap = CMTimeMinimum(CMTime(seconds: style.transition, preferredTimescale: 600), CMTimeMinimum(CMTimeMultiplyByFloat64(previous.range.duration, multiplier: 0.5), CMTimeMultiplyByFloat64(length, multiplier: 0.5)))
            }
            let start = cursor - overlap, lane = index % 2
            guard try await insertWindow(range, of: source, at: start, into: videos[lane]) else {
                throw FMError.unsupported("The selected part of a clip contains no picture.")
            }
            if clip.speed != 1 { videos[lane].scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: length) }
            var sound = false
            if !clip.muted, soundtrack == nil || style.keepClipSound, let audio = try await defaultProgram(clip.asset.loadTracks(withMediaType: .audio)),
               try await insertWindow(range, of: audio, at: start, into: sounds[lane]) {
                if clip.speed != 1 { sounds[lane].scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: length) }
                sound = true
            }
            let natural = try await source.load(.naturalSize), transform = try await source.load(.preferredTransform)
            let sourceRate = Double(try await source.load(.nominalFrameRate))
            // A 12 fps source played at 2× has 24 distinct frames per output second.
            let rate = (sourceRate.isFinite && sourceRate > 0 ? sourceRate : 30) * clip.speed
            fps = max(fps, min(60, rate))
            let upright = CGRect(origin: .zero, size: natural).applying(transform).standardized
            placed.append(Placed(range: CMTimeRange(start: start, duration: length), lane: lane,
                                 transform: transform.concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY)), upright: upright.size, fadeIn: overlap, sound: sound))
            cursor = start + length
        }
        let total = cursor
        var mixes: [AVMutableAudioMixInputParameters] = []
        if let soundtrack {
            guard let music = try await defaultProgram(soundtrack.loadTracks(withMediaType: .audio)) else {
                throw FMError.unsupported("The soundtrack has no readable audio.")
            }
            let available = try await music.load(.timeRange)
            guard available.isValid, available.duration.seconds.isFinite, available.duration.seconds >= 0.1,
                  ceil(total.seconds / available.duration.seconds) <= 16_384 else {
                throw FMError.unsupported("Choose a longer soundtrack for a project of this length.")
            }
            let track = try track(.audio)
            var at = CMTime.zero
            while at < total {
                try Task.checkCancellation()
                let piece = CMTimeMinimum(available.duration, total - at)
                try track.insertTimeRange(CMTimeRange(start: available.start, duration: piece), of: music, at: at)
                at = at + piece
            }
            let mix = AVMutableAudioMixInputParameters(track: track)
            mix.setVolume(style.musicVolume, at: .zero)
            if style.fadeOut { fade(mix, from: style.musicVolume, to: 0, ending: total, seconds: 2) }
            if style.fadeIn { mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: style.musicVolume, timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: min(1.5, total.seconds / 4), preferredTimescale: 600))) }
            mixes.append(mix)
        }
        // The clips' own sound: cross-fades follow the pictures; fades at the ends.
        for lane in 0..<2 where placed.contains(where: { $0.lane == lane && $0.sound }) {
            let mix = AVMutableAudioMixInputParameters(track: sounds[lane])
            mix.setVolume(style.clipVolume, at: .zero)
            for (index, clip) in placed.enumerated() where clip.lane == lane && clip.sound {
                let out = index + 1 < placed.count ? placed[index + 1].fadeIn : .zero
                if clip.fadeIn > .zero { mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: style.clipVolume, timeRange: CMTimeRange(start: clip.range.start, duration: clip.fadeIn)) }
                else if index == 0, style.fadeIn { mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: style.clipVolume, timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: min(0.8, clip.range.duration.seconds / 3), preferredTimescale: 600))) }
                if out > .zero { mix.setVolumeRamp(fromStartVolume: style.clipVolume, toEndVolume: 0, timeRange: CMTimeRange(start: clip.range.end - out, duration: out)) }
                else if index == placed.count - 1, style.fadeOut { fade(mix, from: style.clipVolume, to: 0, ending: clip.range.end, seconds: min(1, clip.range.duration.seconds / 3)) }
            }
            mixes.append(mix)
        }
        for track in videos + sounds where track.segments.isEmpty { composition.removeTrack(track) }

        // The frame: the chosen shape, at most `maxSide` and never larger than the first clip.
        let first = placed[0].upright
        let render = sequenceSize(first: first, shape: style.shape, maxSide: maxSide)
        let fullSize = maxSide == ExportPlanning.maxVideoSide ? render
            : sequenceSize(first: first, shape: style.shape, maxSide: ExportPlanning.maxVideoSide)
        func fitted(_ clip: Placed) -> CGAffineTransform {
            let sx = render.width / max(1, clip.upright.width), sy = render.height / max(1, clip.upright.height)
            let scale = style.fill ? max(sx, sy) : min(sx, sy)
            return clip.transform.concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: (render.width - clip.upright.width * scale) / 2, y: (render.height - clip.upright.height * scale) / 2))
        }
        func layer(_ clip: Placed, at time: CMTime) -> AVMutableVideoCompositionLayerInstruction {
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videos[clip.lane])
            layer.setTransform(fitted(clip), at: time)
            return layer
        }
        var instructions: [AVMutableVideoCompositionInstruction] = []
        func add(_ range: CMTimeRange, _ layers: [AVMutableVideoCompositionLayerInstruction]) {
            guard range.duration > .zero else { return }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = range; instruction.layerInstructions = layers; instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instructions.append(instruction)
        }
        for (index, clip) in placed.enumerated() {
            let out = index + 1 < placed.count ? placed[index + 1].fadeIn : .zero
            let solo = CMTimeRange(start: clip.range.start + clip.fadeIn, end: clip.range.end - out)
            let alone = layer(clip, at: solo.start)
            if index == 0, style.fadeIn {
                alone.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1, timeRange: CMTimeRange(start: solo.start, duration: CMTime(seconds: min(0.8, solo.duration.seconds / 2), preferredTimescale: 600)))
            }
            if index == placed.count - 1, style.fadeOut {
                let length = CMTime(seconds: min(1, solo.duration.seconds / 2), preferredTimescale: 600)
                alone.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: CMTimeRange(start: solo.end - length, duration: length))
            }
            add(solo, [alone])
            if out > .zero {
                // The outgoing clip fades away over the incoming one.
                let range = CMTimeRange(start: clip.range.end - out, duration: out)
                let leaving = layer(clip, at: range.start)
                leaving.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: range)
                add(range, [leaving, layer(placed[index + 1], at: range.start)])
            }
        }
        let video = AVMutableVideoComposition()
        video.renderSize = render
        video.frameDuration = frameDuration(fps)
        video.instructions = instructions
        let audioMix: AVMutableAudioMix? = mixes.isEmpty ? nil : { let mix = AVMutableAudioMix(); mix.inputParameters = mixes; return mix }()
        return SequenceResult(composition: composition, video: video, mix: audioMix, duration: total, fullSize: fullSize)
    }

    private static func fade(_ mix: AVMutableAudioMixInputParameters, from: Float, to: Float, ending: CMTime, seconds: Double) {
        let length = CMTime(seconds: min(ending.seconds, max(0, seconds)), preferredTimescale: LoopTimeline.timescale)
        guard length > .zero else { return }
        mix.setVolumeRamp(fromStartVolume: from, toEndVolume: to, timeRange: CMTimeRange(start: ending - length, duration: length))
    }
}
