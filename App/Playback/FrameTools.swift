import UIKit
import AVFoundation
import FileManagerCore

/// Leave plenty of bytes for the suffix and FileNaming's collision number. A limit on
/// Character count alone still overflows a 255-byte filename made of emoji or other scripts.
enum MediaOutputName {
    static func stem(_ name: String, fallback: String) -> String {
        var result = "", used = 0
        for c in (name as NSString).deletingPathExtension {
            let n = String(c).utf8.count; guard n <= 180 - used else { break }
            result.append(c); used += n
        }
        return result.isEmpty ? fallback : result
    }
}

/// Saves frames, exactly as decoded (with the video's color, crop and rotation edits), as PNG
/// files in a "<video> Frames" folder beside the video, one at a time so memory stays flat.
@MainActor enum FrameExport {
    static let limit = 600
    /// A saved stream is no single file a frame could be read from.
    static func possible(_ playback: PlaybackController) -> Bool {
        playback.file.entry.kind == .video && !playback.streamed && (playback.asset != nil || playback.usingVLC)
    }

    static func save(_ frames: [Int], playback: PlaybackController, entry: ExplorerEntry, model: AppModel, failed: @escaping @MainActor (String) -> Void) {
        guard !frames.isEmpty, playback.duration > 0 else { return }
        // A file only VLC reads: it decodes each frame on its own.
        let asset = playback.usingVLC && !playback.applePlayable ? nil : playback.asset, file = playback.file
        let fps = playback.fps, duration = playback.duration, edits = playback.edits, session = model.privateAlbumSession
        let title = frames.count == 1 ? "Saving frame \(frames[0].formatted())" : "Saving \(frames.count.formatted()) frames"
        model.run(title, symbol: "photo.stack", weight: frames.count == 1 ? .light : .heavy, onError: { failed($0.localizedDescription) }) {
            let folder = try await model.frameFolder(for: entry, session: session)
            let generator = asset.map { AVAssetImageGenerator(asset: $0) }
            if let generator, let asset {
                generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 7680, height: 7680)
                generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
                if !edits.visualIdentity { generator.videoComposition = try await VideoRendering.composition(asset: asset, edits: edits) }
            }
            defer { generator?.cancelAllCGImageGeneration() }
            let stem = MediaOutputName.stem(entry.name, fallback: "Video")
            let digits = max(4, String(FrameMath.count(duration: duration, fps: fps)).count)
            for frame in frames.prefix(limit) {
                try Task.checkCancellation()
                let time = FrameMath.time(ofFrame: frame, fps: fps, duration: duration)
                let image: CGImage
                if let generator { image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: LoopTimeline.timescale)).image }
                else {
                    guard let plain = await VideoStill.image(of: file, asset: nil, at: time) else { try Task.checkCancellation(); throw FMError.unsupported("VLC could not decode this frame.") }
                    image = edits.visualIdentity ? plain : try await BackgroundWork.run { try VideoRendering.edited(plain, edits: edits) }
                }
                let data = try await BackgroundWork.run { guard let data = UIImage(cgImage: image).pngData() else { throw FMError.invalidData }; return data }
                let number = String(repeating: "0", count: max(0, digits - String(frame).count)) + String(frame)
                try await model.saveFrameImage(data, name: stem + " frame " + number + ".png", in: folder)
            }
            model.showToast(frames.count == 1 ? "Saved the frame in “\(stem) Frames”" : "Saved \(min(frames.count, limit).formatted()) frames in “\(stem) Frames”", symbol: "photo.stack")
        }
    }
}
