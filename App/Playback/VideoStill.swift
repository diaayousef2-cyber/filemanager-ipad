import AVFoundation
import VLCKit
import FileManagerCore

/// One exact frame of a video as an upright picture, in memory, whichever decoder reads the file.
@MainActor enum VideoStill {
    /// `asset`: the file as Apple's decoder has it open; nil where only VLC can read it. `maxSide` 0: full size.
    static func image(of file: OpenFile, asset: AVAsset?, at seconds: Double, maxSide: CGFloat = 0) async -> CGImage? {
        guard seconds.isFinite, !Task.isCancelled else { return nil }
        if let asset {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            if maxSide > 0 { generator.maximumSize = CGSize(width: maxSide, height: maxSide) }
            return try? await withTaskCancellationHandler {
                try Task.checkCancellation()
                let picture = try await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: LoopTimeline.timescale)).image
                try Task.checkCancellation()
                return picture
            } onCancel: { generator.cancelAllCGImageGeneration() }
        }
        return await VLCStill(file: file, width: maxSide).image(at: seconds)
    }
}

/// VLC decodes one frame of the file on its own, away from any player.
@MainActor private final class VLCStill {
    private let file: OpenFile
    private let width: CGFloat
    private var thumbnailer: VLCMediaThumbnailer?
    private var relay: ThumbnailRelay?
    private var stream: MediaInputStream?
    init(file: OpenFile, width: CGFloat) { self.file = file; self.width = width }

    /// VLCKit draws into exactly the size asked for, 320 × 240 where a side is left out, whatever the picture's shape.
    func image(at seconds: Double) async -> CGImage? {
        let mpeg = await file.mpegInfo(timing: false)
        if let aspect = mpeg?.aspect, let height = mpeg?.height { return await draw(at: seconds, size(aspect, height), mpeg)?.picture }
        // Any other file: VLC knows the shape once it has read the file.
        let first = CGSize(width: width > 0 ? width : 640, height: ((width > 0 ? width : 640) * 9 / 16).rounded(.up))
        guard let drawn = await draw(at: seconds, first, mpeg) else { return nil }
        guard let track = drawn.media.tracksInformation.lazy.compactMap(\.video).first, track.width > 0, track.height > 0 else { return drawn.picture }
        let wanted = size(Double(track.width) / Double(track.height) * (drawn.media.pointShape ?? 1), Int(track.height))
        if width <= 0, !Task.isCancelled { return await draw(at: seconds, wanted, mpeg)?.picture }
        guard abs(wanted.height - first.height) > 1 else { return drawn.picture }
        let context = SquareRenderer.context(width: Int(wanted.width), height: Int(wanted.height))
        context?.interpolationQuality = .high
        context?.draw(drawn.picture, in: CGRect(origin: .zero, size: wanted))
        return context?.makeImage()
    }

    private func size(_ aspect: Double, _ height: Int) -> CGSize {
        let wide = width > 0 ? width : (Double(height) * aspect).rounded()
        return CGSize(width: min(4096, max(1, wide.rounded(.up))), height: min(4096, max(1, (min(4096, wide) / aspect).rounded())))
    }

    private func draw(at seconds: Double, _ size: CGSize, _ mpeg: MPEGInfo?) async -> (picture: CGImage, media: VLCMedia)? {
        let opened = file.vlcMedia(mpeg); stream = opened.stream
        defer { stream?.retire(); stream = nil; thumbnailer?.delegate = nil; thumbnailer = nil; relay = nil }
        guard let media = opened.media, !Task.isCancelled else { return nil }
        let picture = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                let relay = ThumbnailRelay { continuation.resume(returning: $0) }
                let thumbnailer = VLCMediaThumbnailer(media: media, delegate: relay, andVLCLibrary: nil)
                thumbnailer.thumbnailWidth = size.width; thumbnailer.thumbnailHeight = size.height
                thumbnailer.snapshotTime = PlaybackController.vlcTime(seconds)
                thumbnailer.preciseSeek = true
                self.relay = relay; self.thumbnailer = thumbnailer
                thumbnailer.fetchThumbnail()
            }
        } onCancel: { Task { @MainActor [weak self] in self?.relay?.cancel() } }
        return picture.map { ($0, media) }
    }
}

/// The answer of one VLC thumbnailer, given exactly once.
final class ThumbnailRelay: NSObject, VLCMediaThumbnailerDelegate, @unchecked Sendable {
    private let done: @MainActor @Sendable (CGImage?) -> Void
    private let once = OnceFlag()
    init(done: @escaping @MainActor @Sendable (CGImage?) -> Void) { self.done = done }
    /// A cancelled thumbnailer never calls back: finish with no image so no waiter hangs.
    deinit { finish(nil) }
    func cancel() { finish(nil) }
    func mediaThumbnailerDidTimeOut(_ mediaThumbnailer: VLCMediaThumbnailer) { finish(nil) }
    func mediaThumbnailer(_ mediaThumbnailer: VLCMediaThumbnailer, didFinishThumbnail thumbnail: CGImage) { finish(thumbnail) }
    private func finish(_ image: CGImage?) {
        guard once.claim() else { return }
        let done = self.done
        DispatchQueue.main.async { MainActor.assumeIsolated { done(image) } }
    }
}
