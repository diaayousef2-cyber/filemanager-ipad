import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import FileManagerCore

enum VideoOutput: String, CaseIterable {
    case h264 = "MP4 · H.264", hevc = "MP4 · HEVC", gif = "Animated GIF", audio = "Audio · M4A"
    var ext: String { switch self { case .h264, .hevc: return "mp4"; case .gif: return "gif"; case .audio: return "m4a" } }
}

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

    static func export(asset: AVAsset, edits: VideoEdits, format: VideoOutput, maxSide: Double, to output: URL) async throws {
        if format == .audio && edits.muted { throw FMError.unsupported("Enable sound before exporting audio.") }
        let composition = try await trimmed(asset: asset, edits: edits, audioOnly: format == .audio)
        let preset = format == .audio ? AVAssetExportPresetAppleM4A : (format == .hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality)
        guard let export = AVAssetExportSession(asset: composition, presetName: preset) else { throw FMError.unsupported("The selected export format is unavailable for this file.") }
        if format != .audio { export.videoComposition = try await self.composition(asset: composition, edits: edits, maxSide: maxSide) }
        export.metadata = []; export.shouldOptimizeForNetworkUse = true
        try Task.checkCancellation()
        try await export.export(to: output, as: format == .audio ? .m4a : .mp4)
        try Task.checkCancellation()
    }

    /// Rough size of a GIF before making it (GIF compresses video frames to about a third
    /// of a byte per pixel).
    static func gifEstimate(duration: Double, width: Double, aspect: Double, fps: Int) -> Int64 {
        guard duration.isFinite, duration > 0, width > 0, aspect.isFinite, aspect > 0 else { return 0 }
        let height = width / aspect
        return Int64(duration * Double(fps) * width * height * 0.35)
    }

    static func gif(asset: AVAsset, edits: VideoEdits, width: Double, fps: Int, loops: Int = 0, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let composition = try await trimmed(asset: asset, edits: edits)
        let duration = try await composition.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration <= 20, (5...15).contains(fps), (240...960).contains(width), (0...100).contains(loops) else { throw FMError.unsupported("GIF exports support a selection of up to 20 seconds, 5–15 fps, and up to 960 pixels.") }
        let count = max(1, Int(ceil(duration * Double(fps))))
        let generator = AVAssetImageGenerator(asset: composition)
        generator.videoComposition = try await self.composition(asset: composition, edits: edits, maxSide: width)
        generator.maximumSize = CGSize(width: width, height: width); generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        defer { generator.cancelAllCGImageGeneration() }
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.gif.identifier as CFString, count, nil) else { throw FMError.invalidData }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: loops]] as CFDictionary)
        for frame in 0..<count {
            try Task.checkCancellation()
            let image = try await generator.image(at: CMTime(seconds: Double(frame) / Double(fps), preferredTimescale: 600)).image
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / Double(fps)]] as CFDictionary)
            guard buffer.length <= 96 * 1_048_576 else { throw FMError.tooLarge }
            progress(Double(frame + 1) / Double(count))
        }
        guard CGImageDestinationFinalize(destination), buffer.length <= 96 * 1_048_576 else { throw FMError.tooLarge }
        return buffer as Data
    }
}
