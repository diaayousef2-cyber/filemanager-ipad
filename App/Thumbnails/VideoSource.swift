import AVFoundation
import FileManagerCore

/// A video to take frames from: a plain file or a private one read through the encrypted loader.
struct VideoSource {
    private let file: OpenFile
    let asset: AVURLAsset
    private let loader: EncryptedAssetLoader?
    /// As the player and the editor ask for frames, so that all of them get the same one.
    private static let timescale = LoopTimeline.timescale
    init?(_ file: OpenFile) {
        self.file = file
        if let url = file.url { asset = AVURLAsset(url: url); loader = nil }
        else if let reader = file.reader, let made = EncryptedAssetLoader(reader: reader, name: file.entry.name, sourceID: file.id) { loader = made; asset = made.asset }
        else { return nil }
    }
    func duration() async -> Double? {
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }
    /// The upright frame size.
    func size() async -> CGSize? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let loaded = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let size = CGRect(origin: .zero, size: loaded.0).applying(loaded.1).size
        return size.width > 0 && size.height > 0 ? CGSize(width: abs(size.width), height: abs(size.height)) : nil
    }
    /// Square frames at `times`, cropped and drawn at `side` pixels. `exact` decodes the very
    /// frames asked for; otherwise the nearest keyframe within a second will do. A frame that
    /// cannot be decoded repeats its neighbour, so a loop keeps its length; none when all fail.
    func frames(at times: [Double], crop: ThumbnailCrop?, side: Int, exact: Bool) async -> [CGImage] {
        let upright = await size() ?? CGSize(width: 16, height: 9)
        let display = crop == nil && MPEGInfo.accepts(file.entry.ext) ? await file.mpegInfo(timing: false)?.aspect : nil
        let aspect = display ?? (upright.width / upright.height)
        let crop = crop.flatMap { $0.valid ? $0 : nil } ?? ThumbnailCrop.centered(aspect: aspect)
        let longer = max(upright.width, upright.height)
        guard longer.isFinite, longer > 0, side > 0 else { return [] }
        let scale = min(1, Double(side) / max(1, crop.width * upright.width), 4096 / longer)
        return await decode(at: times, maximumSize: CGSize(width: max(1, ceil(upright.width * scale)), height: max(1, ceil(upright.height * scale))),
                            exact: exact) { SquareRenderer.render($0, crop: crop, side: side) }
    }
    private func decode(at times: [Double], maximumSize: CGSize, exact: Bool,
                        transform: (CGImage) -> CGImage?) async -> [CGImage] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        // Results carry a requested timestamp, not an ordering guarantee.
        // Deduplicate quantized times, then restore exact requested order.
        let requested = times.map { CMTime(seconds: $0, preferredTimescale: Self.timescale) }
        guard requested.allSatisfy({ $0.isNumeric && $0.value >= 0 }) else { return [] }
        let ticks = requested.map(\.value)
        let unique = Set(ticks).sorted().map { CMTime(value: $0, timescale: Self.timescale) }
        // Scrolling away or covering a slow file must cancel the native decode
        // while awaiting its first frame, not only after that frame arrives.
        let decoded = await withTaskCancellationHandler {
            var output: [Int64: CGImage] = [:]
            guard !Task.isCancelled else { return output }
            for await result in generator.images(for: unique) {
                guard !Task.isCancelled else { break }
                let tick = result.requestedTime.convertScale(Self.timescale, method: .default).value
                if let frame = (try? result.image).flatMap(transform) { output[tick] = frame }
            }
            return output
        } onCancel: { generator.cancelAllCGImageGeneration() }
        withExtendedLifetime(loader) {}
        guard !Task.isCancelled else { return [] }
        let frames = ticks.map { decoded[$0] }
        guard let first = frames.first(where: { $0 != nil }) ?? nil else { return [] }
        var previous = first
        return frames.map { frame in if let frame { previous = frame }; return frame ?? previous }
    }
}
