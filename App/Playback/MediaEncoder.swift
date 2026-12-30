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
        /// Written into the file (capture date, place): only where the copy stands in for its original.
        var metadata: [AVMetadataItem] = []
        /// Private Clip Studio input loaders, shared with any live preview.
        var sourceLeases: [ClipSourceLease] = []
    }

    /// Writes `job` to `url` (a fresh path in a protected staging folder). `progress` gets 0…1.
    static func export(_ job: Job, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        // AVFoundation uses weak loader delegates and can request late samples.
        defer { withExtendedLifetime(job.sourceLeases) {} }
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
        writer.metadata = job.metadata
        var pumps: [Pump] = []

        if job.format == .video {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard !tracks.isEmpty, let composition = job.videoComposition else { throw FMError.unsupported("This file has no video Apple’s encoder can read.") }
            let sourceRate = 1 / max(0.001, composition.frameDuration.seconds)
            let fps = ExportPlanning.frameRate(source: sourceRate, chosen: job.video.frameRate)
            let color = try await ColorPlan(tracks: tracks, codec: job.video.codec)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: color.keepsHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            let fixedCadence = job.video.frameRate != nil || sourceRate > 60
            let rendered = color.applied(to: fixedCadence ? VideoRendering.retimed(composition, fps: fps) : composition)
            output.videoComposition = rendered
            guard reader.canAdd(output) else { throw FMError.unsupported("This video cannot be read for export.") }
            let width = Int(composition.renderSize.width), height = Int(composition.renderSize.height)
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: ExportPlanning.videoBitrate(width: width, height: height, fps: fps, settings: job.video),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps * 2).rounded())),
                AVVideoAllowFrameReorderingKey: true,
            ]
            if job.video.codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel; compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC }
            else { compression[AVVideoProfileLevelKey] = (color.keepsHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String }
            var settings: [String: Any] = [AVVideoCodecKey: job.video.codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
                                           AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: compression]
            if let properties = color.properties { settings[AVVideoColorPropertiesKey] = properties }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            if fixedCadence {
                // Give MP4 an integer number of ticks per frame, but retain sub-frame
                // precision for a trim ending between frames. Leave source-timed VFR alone.
                let scale = Int64(rendered.frameDuration.timescale)
                input.mediaTimeScale = CMTimeScale(scale * max(1, (60_000 + scale - 1) / scale))
            }
            guard writer.canAdd(input) else { throw FMError.unsupported("This size or codec is not available on this iPad.") }
            pumps.append(Pump(reader: reader, output: output, writer: writer, input: input))
        }
        if !job.silent {
            let available = try await asset.loadTracks(withMediaType: .audio)
            // Alternative languages/commentary in an ordinary movie are programs, not stems to
            // mix together. Clip Studio supplies an explicit mix when multiple stems are wanted.
            let tracks: [AVAssetTrack]
            if job.audioMix != nil { tracks = available }
            else if let program = try await VideoRendering.defaultProgram(available) { tracks = [program] }
            else { tracks = [] }
            if !tracks.isEmpty {
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                ])
                output.audioMix = job.audioMix
                guard reader.canAdd(output) else { throw FMError.unsupported("The selected audio track cannot be read for export.") }
                let kbps = min(320, max(32, job.video.audioKbps))
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: kbps * 1000,
                ])
                guard writer.canAdd(input) else { throw FMError.unsupported("The selected audio cannot be written. No silent substitute was made.") }
                pumps.append(Pump(reader: reader, output: output, writer: writer, input: input))
            }
        }
        guard !pumps.isEmpty else { throw FMError.unsupported(job.format == .audio ? "There is no sound to export. Turn on a clip’s sound or add a soundtrack." : "There is nothing to export.") }
        try Task.checkCancellation()
        try writer.start()
        do { try reader.start() } catch { writer.cancelWriting(); throw error }
        writer.startSession(atSourceTime: .zero)
        let session = Session(reader: reader, writer: writer, total: duration.seconds, progress: progress)
        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for pump in pumps { group.addTask { try await pump.run(session) } }
                    do {
                        // React to the FIRST failed stream before the task group joins its
                        // siblings. The other input may be suspended awaiting writer capacity.
                        while try await group.next() != nil {}
                    } catch {
                        session.cancel(); group.cancelAll(); throw error
                    }
                }
                try Task.checkCancellation()
                guard reader.status == .completed else { throw reader.error ?? FMError.invalidData }
                // A partial final frame must end at the cut, not at the next frame tick.
                if job.format == .video { try session.endVideoSession(at: duration) }
                await writer.finishWriting()
                try Task.checkCancellation()
                guard writer.status == .completed else { throw writer.error ?? FMError.unsupported("The export could not be finished.") }
            } onCancel: { session.cancel() }
            await session.drainProgress()
        } catch {
            session.cancel()
            await session.drainCancellation()
            await session.drainProgress()
            try Task.checkCancellation()
            throw error
        }
        progress(1)
    }

    /// An HDR recording (HLG or PQ) stays HDR in HEVC and becomes ordinary Rec. 709 in H.264. Left to
    /// itself its picture would be written with the values of one and the look of the other: washed out.
    private struct ColorPlan {
        private(set) var keepsHDR = false
        private(set) var properties: [String: String]?

        init(tracks: [AVAssetTrack], codec: VideoCodecChoice) async throws {
            var transfers: Set<String> = []
            for track in tracks {
                // A single editable track can change format between segments. Never tag the
                // whole result as HDR merely because its *first* segment has an HDR transfer.
                let descriptions = try await track.load(.formatDescriptions)
                if descriptions.isEmpty { transfers.insert("") }
                for description in descriptions {
                    transfers.insert(CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? "")
                }
            }
            let hlg = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String, pq = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
            guard transfers.contains(hlg) || transfers.contains(pq) else { return }
            if codec == .hevc, transfers.count == 1 {
                keepsHDR = true
                properties = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
                              AVVideoTransferFunctionKey: transfers.contains(hlg) ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ]
            } else {
                properties = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                              AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2]
            }
        }
        func applied(to base: AVVideoComposition) -> AVVideoComposition {
            guard let properties else { return base }
            return VideoRendering.colored(base, primaries: properties[AVVideoColorPrimariesKey], transfer: properties[AVVideoTransferFunctionKey], matrix: properties[AVVideoYCbCrMatrixKey])
        }
    }

    /// Whether `url` holds what `source` does, so that it may stand in for it: the same length, a
    /// picture, and sound where there was some.
    static func verify(_ url: URL, against source: AVAsset) async throws {
        let made = AVURLAsset(url: url)
        let length = try await made.load(.duration).seconds, wanted = try await source.load(.duration).seconds
        let video = try await made.loadTracks(withMediaType: .video), audio = try await made.loadTracks(withMediaType: .audio)
        let silent = try await source.loadTracks(withMediaType: .audio).isEmpty
        guard length.isFinite, abs(length - wanted) <= max(0.5, wanted * 0.01), !video.isEmpty, silent || !audio.isEmpty else {
            throw FMError.unsupported("The new video did not come out complete, so the original was left alone. Try again.")
        }
    }

    /// Reader, writer and progress shared by the pumps of one export.
    private final class Session: @unchecked Sendable {
        let reader: AVAssetReader
        let writer: AVAssetWriter
        let total: Double
        let progress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private let delivery = DispatchQueue(label: "FileManager.export.progress")
        private var reported = 0.0
        private var cancelling = false
        private let cancellationQueue = DispatchQueue(label: "FileManager.export.cancel", qos: .userInitiated)
        init(reader: AVAssetReader, writer: AVAssetWriter, total: Double, progress: @escaping @Sendable (Double) -> Void) {
            self.reader = reader; self.writer = writer; self.total = total; self.progress = progress
        }
        func advanced(to seconds: Double) {
            guard seconds.isFinite else { return }
            let fraction = min(0.99, max(0, seconds / total))
            lock.lock(); defer { lock.unlock() }
            guard !cancelling, fraction - reported >= 0.01 else { return }
            reported = fraction
            // Enqueue in order, but never call client code with a lock held (it may cancel).
            delivery.async { [progress] in progress(fraction) }
        }
        func drainProgress() async {
            await withCheckedContinuation { continuation in delivery.async { continuation.resume() } }
        }
        func endVideoSession(at end: CMTime) throws {
            lock.lock(); defer { lock.unlock() }
            // cancel() changes the writer state on another queue. Do not ask a
            // cancelled writer to end its session (an AVFoundation precondition).
            guard !cancelling else { throw CancellationError() }
            guard writer.status == .writing else { throw writer.error ?? FMError.invalidData }
            writer.endSession(atSourceTime: end)
        }
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            guard !cancelling else { return }
            cancelling = true
            // Keep one synchronized owner alive until its cancellation barrier drains;
            // do not send individual AVFoundation handles to another queue.
            cancellationQueue.async { [self] in
                if reader.status == .reading { reader.cancelReading() }
                if writer.status == .writing { writer.cancelWriting() }
            }
        }
        func drainCancellation() async {
            await withCheckedContinuation { continuation in cancellationQueue.async { continuation.resume() } }
        }
    }

    /// Each pump owns one provider and one receiver, accessed from exactly one child task.
    /// Native async back-pressure waits without polling, and reports write errors instead of
    /// silently treating them as end-of-stream.
    private final class Pump: @unchecked Sendable {
        private let provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        private let receiver: AVAssetWriterInput.SampleBufferReceiver
        init(reader: AVAssetReader, output: AVAssetReaderOutput, writer: AVAssetWriter, input: AVAssetWriterInput) {
            provider = reader.outputProvider(for: output)
            receiver = writer.inputReceiver(for: input)
        }
        func run(_ session: Session) async throws {
            while let sample = try await provider.next() {
                try Task.checkCancellation()
                let time = sample.presentationTimeStamp.seconds
                try await receiver.append(sample)
                session.advanced(to: time)
            }
            try Task.checkCancellation()
            receiver.finish()
        }
    }

    // MARK: GIF

    private static func gif(_ job: Job, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let duration = try await job.asset.load(.duration).seconds
        let settings = job.gif
        guard let frames = ExportPlanning.GIFFramePlan(duration: duration, settings: settings) else {
            throw FMError.unsupported("This selection is empty or too long to represent as a GIF. Choose a shorter range.")
        }
        let generator = AVAssetImageGenerator(asset: job.asset)
        generator.videoComposition = job.videoComposition
        generator.appliesPreferredTrackTransform = true
        let side = min(1080, max(2, settings.maxSide.isFinite ? settings.maxSide : 540))
        generator.maximumSize = CGSize(width: side, height: side)
        // Bound tolerance by the *source* sampling interval. A heavily downsampled export
        // may jump several seconds; don't let a nearby keyframe replace the intended scene.
        let gap = frames.forwardCount > 1 ? frames[1].sourceTime : 0
        let slack = CMTime(seconds: min(0.12, max(0, gap / 2)), preferredTimescale: 60_000)
        generator.requestedTimeToleranceBefore = slack; generator.requestedTimeToleranceAfter = slack

        try Task.checkCancellation()
        // Only the final animation hits disk. An individual palette-compressed image is encoded
        // in RAM, then appended as one image block. The frame count may shrink during capture.
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            let file = try FileHandle(forWritingTo: url)
            do {
                var writer = GIFAnimationWriter(loops: settings.loops) { try file.write(contentsOf: $0) }
                let shrink = GIFShrinker(compression: settings.compression)
                var pending: (image: CGImage, ticks: Int, signature: [UInt8])?
                func flush() throws {
                    guard let held = pending else { return }
                    let bytes = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.gif.identifier as CFString, 1, nil) else { throw FMError.invalidData }
                    CGImageDestinationAddImage(dest, shrink.prepare(held.image), nil)
                    guard CGImageDestinationFinalize(dest) else { throw FMError.unsupported("A GIF image could not be encoded.") }
                    try writer.append(bytes as Data, hundredths: held.ticks)
                    pending = nil
                }
                var lastReported = 0
                try await withTaskCancellationHandler {
                    for (index, request) in frames.enumerated() {
                        try Task.checkCancellation()
                        let image = try await generator.image(at: CMTime(seconds: request.sourceTime, preferredTimescale: 600_000)).image
                        let signature = shrink.signature(image)
                        if let held = pending, shrink.same(held.signature, signature) {
                            pending?.ticks += request.hundredths
                        } else {
                            try autoreleasepool { try flush() }
                            pending = (image, request.hundredths, signature)
                        }
                        let percent = (index + 1) * 98 / frames.count
                        if percent > lastReported { lastReported = percent; progress(Double(percent) / 100) }
                    }
                    try Task.checkCancellation()
                    try autoreleasepool { try flush() }; try writer.finish()
                } onCancel: { generator.cancelAllCGImageGeneration() }
                try file.close()
            } catch {
                try? file.close()
                try Task.checkCancellation(); throw error
            }
        } catch {
            // .withoutOverwriting succeeded before this scope, so never remove someone else's file.
            try? FileManager.default.removeItem(at: url); throw error
        }
        progress(1)
    }
}

/// Fewer shades per color before ImageIO makes each frame's palette (smaller, steadier GIFs), and
/// a quick look at whether two frames differ.
private final class GIFShrinker {
    let compression: GIFCompression
    private let color = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private lazy var context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: color])
    init(compression: GIFCompression) { self.compression = compression }

    func prepare(_ image: CGImage) -> CGImage {
        guard compression.levels > 0 else { return image }
        let source = CIImage(cgImage: image)
        let reduced = source.applyingFilter("CIColorPosterize", parameters: ["inputLevels": compression.levels])
        return context.createCGImage(reduced, from: source.extent, format: .RGBA8, colorSpace: color) ?? image
    }

    /// Compare color, not luminance alone: two entirely different hues can have the same
    /// gray signature. A small region of strong motion should not disappear in the mean.
    func same(_ first: [UInt8], _ second: [UInt8]) -> Bool {
        guard compression.mergeThreshold > 0, first.count == second.count, !first.isEmpty else { return false }
        var difference = 0, strong = 0
        for i in stride(from: 0, to: first.count, by: 4) {
            var d = 0
            for j in i..<(i + 4) { d = max(d, abs(Int(first[j]) - Int(second[j]))) }
            difference += d
            if d >= 32 { strong += 1; if strong >= 3 { return false } }
        }
        return Double(difference) / Double(first.count / 4) < compression.mergeThreshold
    }

    func signature(_ image: CGImage) -> [UInt8] {
        guard compression.mergeThreshold > 0 else { return [] }
        var pixels = [UInt8](repeating: 0, count: 12 * 12 * 4)
        let made = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 12 * 4,
                                          space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low; context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 12))
            return true
        }
        return made ? pixels : []
    }
}
