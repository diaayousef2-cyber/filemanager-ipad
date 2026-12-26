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
    private var stream: EncryptedInputStream?
    init(file: OpenFile, width: CGFloat) { self.file = file; self.width = width }

    func image(at seconds: Double) async -> CGImage? {
        let media: VLCMedia?
        if let reader = file.reader {
            let stream = EncryptedInputStream(reader: reader)
            self.stream = stream; media = VLCMedia(stream: stream)
        } else { media = file.url.flatMap { VLCMedia(url: $0) } }
        defer { stream?.retire(); stream = nil; thumbnailer?.delegate = nil; thumbnailer = nil; relay = nil }
        guard let media, !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                let relay = ThumbnailRelay { continuation.resume(returning: $0) }
                let thumbnailer = VLCMediaThumbnailer(media: media, delegate: relay, andVLCLibrary: nil)
                thumbnailer.thumbnailWidth = width; thumbnailer.thumbnailHeight = 0
                thumbnailer.snapshotTime = PlaybackController.vlcTime(seconds)
                thumbnailer.preciseSeek = true
                self.relay = relay; self.thumbnailer = thumbnailer
                thumbnailer.fetchThumbnail()
            }
        } onCancel: { Task { @MainActor [weak self] in self?.relay?.cancel() } }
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
