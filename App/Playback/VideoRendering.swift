import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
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

    static func composition(asset: AVAsset, edits: VideoEdits, maxSide: Double = 3840) async throws -> AVVideoComposition {
        let output = try await sizes(asset: asset, edits: edits, maxSide: maxSide).output
        let base = try await AVVideoComposition(applyingFiltersTo: asset) { parameters in
            AVCIImageFilteringResult(resultImage: render(parameters.sourceImage, edits: edits, output: output), ciContext: context)
        }
        // The filter composition renders at the source size; the configuration sets ours.
        let configuration = AVVideoComposition.Configuration(
            colorPrimaries: base.colorPrimaries, colorTransferFunction: base.colorTransferFunction, colorYCbCrMatrix: base.colorYCbCrMatrix,
            customVideoCompositorClass: base.customVideoCompositorClass, frameDuration: base.frameDuration, instructions: base.instructions,
            renderScale: base.renderScale, renderSize: output, sourceTrackIDForFrameTiming: base.sourceTrackIDForFrameTiming)
        return AVVideoComposition(configuration: configuration)
    }

    static func trimmed(asset: AVAsset, edits: VideoEdits, audioOnly: Bool = false) async throws -> AVMutableComposition {
        let duration = try await asset.load(.duration).seconds; try edits.validate(duration: duration)
        let composition = AVMutableComposition()
        let range = CMTimeRange(start: CMTime(seconds: edits.trimStart, preferredTimescale: 600), end: CMTime(seconds: edits.end(duration: duration), preferredTimescale: 600))
        if !audioOnly, let source = try await asset.loadTracks(withMediaType: .video).first {
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
            try track.insertTimeRange(range, of: source, at: .zero); track.preferredTransform = try await source.load(.preferredTransform)
        }
        if audioOnly || !edits.muted, let source = try await asset.loadTracks(withMediaType: .audio).first {
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
            try track.insertTimeRange(range, of: source, at: .zero)
        }
        guard !composition.tracks.isEmpty else { throw FMError.unsupported("This file has no compatible track for the selected output.") }
        if edits.speed != 1 { composition.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / edits.speed)) }
        return composition
    }

    /// The same composition at another frame rate (an export's choice).
    static func retimed(_ base: AVVideoComposition, fps: Double) -> AVVideoComposition {
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, min(240, fps.rounded()))))
        guard duration != base.frameDuration else { return base }
        return AVVideoComposition(configuration: AVVideoComposition.Configuration(
            colorPrimaries: base.colorPrimaries, colorTransferFunction: base.colorTransferFunction, colorYCbCrMatrix: base.colorYCbCrMatrix,
            customVideoCompositorClass: base.customVideoCompositorClass, frameDuration: duration, instructions: base.instructions,
            renderScale: base.renderScale, renderSize: base.renderSize, sourceTrackIDForFrameTiming: base.sourceTrackIDForFrameTiming))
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
