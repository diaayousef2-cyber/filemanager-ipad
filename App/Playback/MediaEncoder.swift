import AVFoundation
import VideoToolbox
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import FileManagerCore

/// Writes exports with real compression: video at a chosen codec, size, frame rate and bit rate
/// (an export session only offers a few fixed qualities), audio at a chosen bit rate, and GIFs
/// with fewer shades and merged repeated frames. Everything streams from the source to the file:
/// no export is held in memory.
enum MediaEncoder {
    /// What to write and how; `videoComposition` sets the picture (render size, edits, layout).
    struct Job: @unchecked Sendable {
        var asset: AVAsset
        var videoComposition: AVVideoComposition?
        var audioMix: AVAudioMix?
        var format: ExportFormat
        var video = VideoExportSettings()
        var gif = GIFExportSettings()
        /// Without sound (muted clips, Remove Sound).
        var silent = false
    }

    /// Writes `job` to `url` (a fresh path in a protected staging folder). `progress` gets 0…1.
    static func export(_ job: Job, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch job.format {
        case .gif: try await gif(job, to: url, progress: progress)
        case .video, .audio: try await movie(job, to: url, progress: progress)
        }
    }

    // MARK: Video and audio

    private static func movie(_ job: Job, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = job.asset
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0 else { throw FMError.unsupported("There is nothing to export.") }
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: url, fileType: job.format == .audio ? .m4a : .mp4)
        writer.shouldOptimizeForNetworkUse = true
        writer.metadata = []
        var pumps: [Pump] = []

        if job.format == .video {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard !tracks.isEmpty, let composition = job.videoComposition else { throw FMError.unsupported("This file has no video Apple's encoder can read.") }
            let sourceRate = 1 / max(0.001, composition.frameDuration.seconds)
            let fps = ExportPlanning.frameRate(source: sourceRate, chosen: job.video.frameRate)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            output.videoComposition = VideoRendering.retimed(composition, fps: fps)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw FMError.unsupported("This video cannot be read for export.") }
            reader.add(output)
            let width = Int(composition.renderSize.width), height = Int(composition.renderSize.height)
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: ExportPlanning.videoBitrate(width: width, height: height, fps: fps, settings: job.video),
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps * 2).rounded())),
                AVVideoAllowFrameReorderingKey: true,
            ]
            if job.video.codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel; compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC }
            else { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String }
            let settings: [String: Any] = [AVVideoCodecKey: job.video.codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
                                           AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: compression]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw FMError.unsupported("This size or codec is not available on this iPad.") }
            writer.add(input)
            pumps.append(Pump(output: output, input: input))
        }
        if !job.silent {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            if !tracks.isEmpty {
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                ])
                output.audioMix = job.audioMix
                if reader.canAdd(output) {
                    reader.add(output)
                    let kbps = min(320, max(32, job.video.audioKbps))
                    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: kbps * 1000,
                    ])
                    input.expectsMediaDataInRealTime = false
                    if writer.canAdd(input) { writer.add(input); pumps.append(Pump(output: output, input: input)) }
                }
            }
        }
        guard !pumps.isEmpty else { throw FMError.unsupported(job.format == .audio ? "There is no sound to export. Turn on a clip's sound or add a soundtrack." : "There is nothing to export.") }
        guard writer.startWriting() else { throw writer.error ?? FMError.unsupported("The export could not start.") }
        guard reader.startReading() else { writer.cancelWriting(); throw reader.error ?? FMError.unsupported("The source could not be read.") }
        writer.startSession(atSourceTime: .zero)
        let session = Session(reader: reader, writer: writer, total: duration.seconds, progress: progress)
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for pump in pumps { group.addTask { try await pump.run(session) } }
                try await group.waitForAll()
            }
        } onCancel: { session.cancel() }
        try Task.checkCancellation()
        if reader.status == .failed { writer.cancelWriting(); throw reader.error ?? FMError.invalidData }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? FMError.unsupported("The export could not be finished.") }
        progress(1)
    }

    /// Reader, writer and progress shared by the pumps of one export.
    private final class Session: @unchecked Sendable {
        let reader: AVAssetReader
        let writer: AVAssetWriter
        let total: Double
        let progress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var reported = 0.0
        init(reader: AVAssetReader, writer: AVAssetWriter, total: Double, progress: @escaping @Sendable (Double) -> Void) {
            self.reader = reader; self.writer = writer; self.total = total; self.progress = progress
        }
        func advanced(to seconds: Double) {
            guard seconds.isFinite else { return }
            let fraction = min(0.99, max(0, seconds / max(0.001, total)))
            lock.lock(); let report = fraction - reported >= 0.01; if report { reported = fraction }; lock.unlock()
            if report { progress(fraction) }
        }
        func cancel() { reader.cancelReading(); writer.cancelWriting() }
    }

    /// Moves samples from one reader output to one writer input as fast as the writer takes them.
    private final class Pump: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        private let queue = DispatchQueue(label: "FileManager.encoder", qos: .userInitiated)
        /// Touched only on `queue`.
        private var finished = false
        init(output: AVAssetReaderOutput, input: AVAssetWriterInput) { self.output = output; self.input = input }
        func run(_ session: Session) async throws {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    guard !finished else { return }
                    while input.isReadyForMoreMediaData {
                        guard session.reader.status == .reading, session.writer.status == .writing, let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                            finished = true
                            // A cancelled or failed writer takes no more calls.
                            if session.writer.status == .writing { input.markAsFinished() }
                            continuation.resume(); return
                        }
                        session.advanced(to: CMSampleBufferGetPresentationTimeStamp(sample).seconds)
                    }
                }
            }
            if session.writer.status == .failed { throw session.writer.error ?? FMError.invalidData }
        }
    }

    // MARK: GIF

    private static func gif(_ job: Job, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let duration = try await job.asset.load(.duration).seconds
        let settings = job.gif
        let times = ExportPlanning.gifTimes(duration: duration, settings: settings)
        guard !times.isEmpty else { throw FMError.unsupported("There is nothing to make a GIF of.") }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, times.count, nil) else { throw FMError.invalidData }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: max(0, settings.loops)]] as CFDictionary)
        let generator = AVAssetImageGenerator(asset: job.asset)
        generator.videoComposition = job.videoComposition
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: settings.maxSide, height: settings.maxSide)
        // A frame within half a GIF frame is as good as the exact one, and much faster to find.
        let slack = CMTime(seconds: settings.speed / max(1, settings.frameRate) / 2, preferredTimescale: 6000)
        generator.requestedTimeToleranceBefore = slack; generator.requestedTimeToleranceAfter = slack
        defer { generator.cancelAllCGImageGeneration() }
        let delay = ExportPlanning.gifDelay(settings: settings)
        let shrink = GIFShrinker(compression: settings.compression)
        var pending: (image: CGImage, delay: Double, signature: [UInt8])?
        func flush() {
            guard let held = pending else { return }
            CGImageDestinationAddImage(destination, held.image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: held.delay, kCGImagePropertyGIFUnclampedDelayTime: held.delay]] as CFDictionary)
            pending = nil
        }
        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 6000)).image
            let image = shrink.prepare(frame)
            let signature = shrink.signature(image)
            // A frame (almost) the same as the one before only lengthens it.
            if let held = pending, shrink.same(held.signature, signature) { pending = (held.image, held.delay + delay, held.signature) }
            else { flush(); pending = (image, delay, signature) }
            progress(Double(index + 1) / Double(times.count) * 0.97)
        }
        flush()
        guard CGImageDestinationFinalize(destination) else { throw FMError.unsupported("The GIF could not be written.") }
        progress(1)
    }
}

/// Fewer shades per color before ImageIO makes each frame's palette (smaller, steadier GIFs), and
/// a quick look at whether two frames differ.
private final class GIFShrinker {
    let compression: GIFCompression
    private let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any])
    init(compression: GIFCompression) { self.compression = compression }

    func prepare(_ image: CGImage) -> CGImage {
        guard compression.levels > 0 else { return image }
        let source = CIImage(cgImage: image)
        let reduced = source.applyingFilter("CIColorPosterize", parameters: ["inputLevels": compression.levels])
        return context.createCGImage(reduced, from: source.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) ?? image
    }

    /// Whether two frames look the same: their 16 × 16 gray samples differ less than the threshold.
    func same(_ first: [UInt8], _ second: [UInt8]) -> Bool {
        guard compression.mergeThreshold > 0, first.count == second.count, !first.isEmpty else { return false }
        let difference = zip(first, second).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(difference) / Double(first.count) < compression.mergeThreshold
    }

    func signature(_ image: CGImage) -> [UInt8] {
        guard compression.mergeThreshold > 0 else { return [] }
        var pixels = [UInt8](repeating: 0, count: 256)
        let made = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        return made ? pixels : []
    }
}
