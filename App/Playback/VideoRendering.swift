import AVFoundation
import CoreImage
import FileManagerCore

enum VideoRendering {
    static let context = CIContext(options: [.cacheIntermediates: false])

    /// Upright size of the first video track and the output size after rotation and crop.
    static func sizes(asset: AVAsset, edits: VideoEdits, maxSide: Double) async throws -> (upright: CGSize, output: CGSize) {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw FMError.unsupported("This file has no video track supported by Apple's editor.") }
        let size = try await track.load(.naturalSize), transform = try await track.load(.preferredTransform)
        let upright = CGRect(origin: .zero, size: size).applying(transform).standardized.size
        return (upright, outputSize(upright: upright, edits: edits, maxSide: maxSide))
    }

    /// Pure geometry: rotation swaps the sides, the crop scales them, the result fits `maxSide`
    /// and both sides are even (encoders require it).
    static func outputSize(upright: CGSize, edits: VideoEdits, maxSide: Double) -> CGSize {
        let rotated = edits.quarterTurns % 2 == 0 ? upright : CGSize(width: upright.height, height: upright.width)
        let cropSize = CGSize(width: max(2, rotated.width * edits.cropWidth), height: max(2, rotated.height * edits.cropHeight))
        let scale = min(1, maxSide / max(cropSize.width, cropSize.height))
        return CGSize(width: max(2, floor(cropSize.width * scale / 2) * 2), height: max(2, floor(cropSize.height * scale / 2) * 2))
    }

    /// The edit chain applied to one upright frame: rotation, color, crop, then scale to `output`.
    static func render(_ source: CIImage, edits: VideoEdits, output: CGSize) -> CIImage {
        var image = source
        if edits.quarterTurns != 0 { image = image.oriented(forExifOrientation: [1, 6, 3, 8][edits.quarterTurns]) }
        let extent = image.extent
        let crop = CGRect(x: extent.minX + extent.width * edits.cropX, y: extent.minY + extent.height * edits.cropY, width: extent.width * edits.cropWidth, height: extent.height * edits.cropHeight).integral.intersection(extent)
        if edits.contrast != 1 || edits.brightness != 0 || edits.saturation != 1 {
            image = image.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: edits.contrast, kCIInputBrightnessKey: edits.brightness, kCIInputSaturationKey: edits.saturation])
        }
        return image.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: output.width / max(1, crop.width), y: output.height / max(1, crop.height)))
    }

    /// One decoded picture with the edits' look (files Apple's compositions cannot open).
    static func edited(_ image: CGImage, edits: VideoEdits, maxSide: Double = 7680) throws -> CGImage {
        let source = CIImage(cgImage: image), output = outputSize(upright: source.extent.size, edits: edits, maxSide: maxSide)
        let look = render(source, edits: edits, output: output)
        guard let made = context.createCGImage(look, from: CGRect(origin: .zero, size: output)) else { throw FMError.invalidData }
        return made
    }

    static func composition(asset: AVAsset, edits: VideoEdits, maxSide: Double = 3840) async throws -> AVVideoComposition {
        try await composition(asset: asset, output: sizes(asset: asset, edits: edits, maxSide: maxSide).output) { edits }
    }

    /// `look` is asked for every picture: an editor's sliders show at once, without a new composition.
    static func composition(asset: AVAsset, output: CGSize, look: @escaping @Sendable () -> VideoEdits) async throws -> AVVideoComposition {
        let base = try await AVVideoComposition(applyingFiltersTo: asset) { parameters in
            AVCIImageFilteringResult(resultImage: render(parameters.sourceImage, edits: look(), output: output), ciContext: context)
        }
        // The filter composition renders at the source size; the configuration sets ours.
        let configuration = AVVideoComposition.Configuration(
            colorPrimaries: base.colorPrimaries, colorTransferFunction: base.colorTransferFunction, colorYCbCrMatrix: base.colorYCbCrMatrix,
            customVideoCompositorClass: base.customVideoCompositorClass, frameDuration: base.frameDuration, instructions: base.instructions,
            renderScale: base.renderScale, renderSize: output, sourceTrackIDForFrameTiming: base.sourceTrackIDForFrameTiming)
        return AVVideoComposition(configuration: configuration)
    }

    /// An ordinary export uses one enabled program; additional tracks can be translations
    /// or commentary. Explicit Clip Studio mixes are handled separately.
    static func defaultProgram(_ tracks: [AVAssetTrack]) async throws -> AVAssetTrack? {
        guard tracks.count > 1 else { return tracks.first }
        for track in tracks where try await track.load(.isEnabled) { return track }
        return tracks.first
    }

    /// Place the part of a source track that exists inside a selected movie window. A
    /// late microphone track or a short audio program must leave silence, not shift
    /// earlier, fail the whole edit, or extend the cut. The selected window keeps its length.
    @discardableResult
    static func insertWindow(_ window: CMTimeRange, of source: AVAssetTrack, at start: CMTime,
                             into track: AVMutableCompositionTrack) async throws -> Bool {
        try Task.checkCancellation()
        let actual = try await source.load(.timeRange)
        guard actual.isValid, actual.duration.isNumeric, window.isValid, window.duration.isNumeric else { throw FMError.invalidData }
        let piece = window.intersection(actual)
        guard piece.isValid, piece.duration > .zero else { return false }
        let first = start + (piece.start - window.start), last = first + piece.duration, end = start + window.duration
        if first > start { track.insertEmptyTimeRange(CMTimeRange(start: start, end: first)) }
        try track.insertTimeRange(piece, of: source, at: first)
        if last < end { track.insertEmptyTimeRange(CMTimeRange(start: last, end: end)) }
        return true
    }

    static func trimmed(asset: AVAsset, edits: VideoEdits, audioOnly: Bool = false) async throws -> AVMutableComposition {
        let duration = try await asset.load(.duration).seconds; try edits.validate(duration: duration)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: CMTime(seconds: edits.trimStart, preferredTimescale: LoopTimeline.timescale), end: CMTime(seconds: edits.end(duration: duration), preferredTimescale: LoopTimeline.timescale))
        if !audioOnly, let source = try await asset.loadTracks(withMediaType: .video).first {
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
            if try await insertWindow(range, of: source, at: .zero, into: track) {
                track.preferredTransform = try await source.load(.preferredTransform)
            } else { composition.removeTrack(track) }
        }
        if audioOnly || !edits.muted, let source = try await defaultProgram(asset.loadTracks(withMediaType: .audio)) {
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
            if !(try await insertWindow(range, of: source, at: .zero, into: track)) { composition.removeTrack(track) }
        }
        guard !composition.tracks.isEmpty else { throw FMError.unsupported("This file has no compatible track for the selected output.") }
        if edits.speed != 1 { composition.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / edits.speed)) }
        return composition
    }

    /// The same composition at another frame rate (an export's choice).
    static func retimed(_ base: AVVideoComposition, fps: Double) -> AVVideoComposition {
        let duration = frameDuration(fps)
        guard duration != base.frameDuration || base.sourceTrackIDForFrameTiming != kCMPersistentTrackID_Invalid else { return base }
        return AVVideoComposition(configuration: AVVideoComposition.Configuration(
            colorPrimaries: base.colorPrimaries, colorTransferFunction: base.colorTransferFunction, colorYCbCrMatrix: base.colorYCbCrMatrix,
            customVideoCompositorClass: base.customVideoCompositorClass, frameDuration: duration, instructions: base.instructions,
            renderScale: base.renderScale, renderSize: base.renderSize, sourceTrackIDForFrameTiming: kCMPersistentTrackID_Invalid))
    }

    /// The same composition as another object: given to a paused item, it draws its picture again.
    static func again(_ base: AVVideoComposition) -> AVVideoComposition {
        colored(base, primaries: base.colorPrimaries, transfer: base.colorTransferFunction, matrix: base.colorYCbCrMatrix)
    }

    /// The same composition rendered in other colors.
    static func colored(_ base: AVVideoComposition, primaries: String?, transfer: String?, matrix: String?) -> AVVideoComposition {
        AVVideoComposition(configuration: AVVideoComposition.Configuration(
            colorPrimaries: primaries, colorTransferFunction: transfer, colorYCbCrMatrix: matrix,
            customVideoCompositorClass: base.customVideoCompositorClass, frameDuration: base.frameDuration, instructions: base.instructions,
            renderScale: base.renderScale, renderSize: base.renderSize, sourceTrackIDForFrameTiming: base.sourceTrackIDForFrameTiming))
    }

    /// Use an exact period for decimal and NTSC rates. Rounding a frame's *period*
    /// to 600,000 ticks before repeating it loses almost 180 ms/hour at 30.7 fps.
    static func frameDuration(_ fps: Double) -> CMTime {
        // Even one frame per day fits comfortably in the high-resolution fallback
        // clock. Subnormal inputs must not overflow when inverted.
        let rate = fps.isFinite && fps > 0 ? min(240, max(1.0 / 86_400, fps)) : 30
        for denominator: Int32 in [1, 10, 100, 1_000, 1_001] {
            let numerator = Int32((rate * Double(denominator)).rounded())
            // AVAssetTrack reports nominalFrameRate as a Float. Recover that rate's
            // rational even when the Double input came from its rounded Float value.
            if numerator > 0, Float(Double(numerator) / Double(denominator)) == Float(rate) {
                return CMTime(value: Int64(denominator), timescale: numerator)
            }
        }
        return CMTime(seconds: 1 / rate, preferredTimescale: 600_000_000)
    }

    /// An export of one file with the editor's changes: cut, re-timed, and (video and GIF) rotated,
    /// cropped, colored and sized for the chosen output.
    static func editedJob(asset: AVAsset, edits: VideoEdits, choice: ExportChoice) async throws -> MediaEncoder.Job {
        let duration = try await asset.load(.duration).seconds; try edits.validate(duration: duration)
        if choice.format == .audio, edits.muted { throw FMError.unsupported("Turn the sound back on before exporting audio.") }
        let composition = try await trimmed(asset: asset, edits: edits, audioOnly: choice.format == .audio)
        var job = MediaEncoder.Job(asset: composition, format: choice.format, video: choice.video, gif: choice.gif, silent: edits.muted || choice.format == .gif)
        if choice.format != .audio {
            let side = choice.format == .gif ? choice.gif.maxSide : (choice.video.maxSide ?? ExportPlanning.maxVideoSide)
            job.videoComposition = try await self.composition(asset: composition, edits: edits, maxSide: side)
        }
        return job
    }
}
