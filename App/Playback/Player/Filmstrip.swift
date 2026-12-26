import UIKit
import AVFoundation
import FileManagerCore

/// Small pictures spread over a recording, for its timeline. In memory only, made one after another from
/// nearby key frames, so they cost little beside a playing video.
@MainActor enum Filmstrip {
    /// `each` gets a picture's place and the picture, in no particular order. `asset` nil: only VLC reads the file.
    static func make(_ file: OpenFile, asset: AVAsset?, duration: Double, count: Int, side: CGFloat, each: (Int, UIImage) -> Void) async {
        guard count > 0, duration.isFinite, duration > 0, !Task.isCancelled else { return }
        let times = (0..<count).map { duration * (Double($0) + 0.5) / Double(count) }
        guard let asset else {
            for (index, time) in times.enumerated() {
                guard !Task.isCancelled else { return }
                if let image = await VideoStill.image(of: file, asset: nil, at: time, maxSide: side), !Task.isCancelled { each(index, UIImage(cgImage: image)) }
            }
            return
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: side, height: side)
        let slack = CMTime(seconds: max(0.05, duration / Double(count) / 2), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = slack; generator.requestedTimeToleranceAfter = slack
        // Abandoning a scrub/editor cancels the native decoder even while
        // it seeks a distant key frame, and cannot publish another late image.
        await withTaskCancellationHandler {
            for (index, time) in times.enumerated() {
                guard !Task.isCancelled else { return }
                if let image = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image,
                   !Task.isCancelled { each(index, UIImage(cgImage: image)) }
            }
        } onCancel: { generator.cancelAllCGImageGeneration() }
    }
}

/// Stand-ins for the picture under the finger while the decoder is behind it: a long film's strip, made at
/// its first scrub and let go with its player.
@MainActor final class ScrubFilm: ObservableObject {
    private var frames: [Int: UIImage] = [:]
    private var task: Task<Void, Never>?
    private var duration = 0.0
    private static let count = 60

    /// Short clips never fall behind; streams would have to be fetched.
    func prepare(_ playback: PlaybackController) {
        guard task == nil, playback.file.entry.kind == .video, playback.duration > 120, !playback.streamed,
              let asset = playback.asset, !playback.usingVLC || playback.applePlayable else { return }
        duration = playback.duration
        let file = playback.file, length = duration
        task = Task { [weak self] in
            await Filmstrip.make(file, asset: asset, duration: length, count: Self.count, side: 200) { index, image in self?.frames[index] = image }
        }
    }
    func frame(at seconds: Double) -> UIImage? {
        guard duration > 0, seconds.isFinite, !frames.isEmpty else { return nil }
        let ratio = min(1, max(0, seconds / duration))
        let index = min(Self.count - 1, Int(ratio * Double(Self.count)))
        return frames[index] ?? frames[index - 1] ?? frames[index + 1]
    }
    deinit { task?.cancel() }
}
