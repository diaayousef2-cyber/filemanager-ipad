import SwiftUI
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

/// Frame-by-frame mode's readout: the frame number of all of them, the timecode and the rate.
struct FrameReadout: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        let fps = playback.fps
        HStack(spacing: 10) {
            Label("Frame " + FrameMath.frame(at: clock.seconds, fps: fps).formatted() + " of " + max(0, playback.frameCount - 1).formatted(), systemImage: "film")
            Text(FrameMath.timecode(clock.seconds, fps: fps)).monospacedDigit()
            Text(fps.formatted(.number.precision(.fractionLength(0...3))) + " fps").foregroundStyle(.white.opacity(0.7))
            if playback.frameRate <= 0 { Image(systemName: "questionmark.circle").foregroundStyle(.orange).accessibilityLabel("Frame rate guessed") }
        }
        .font(.subheadline.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 7).background(.black.opacity(0.5), in: Capsule())
        .accessibilityElement(children: .combine).accessibilityIdentifier("frame.readout")
    }
}

/// Saves frames, exactly as decoded (with the video's color, crop and rotation edits), as PNG
/// files in a "<video> Frames" folder beside the video, one at a time so memory stays flat.
@MainActor enum FrameExport {
    static let limit = 600

    static func save(_ frames: [Int], playback: PlaybackController, entry: ExplorerEntry, model: AppModel, failed: @escaping @MainActor (String) -> Void) {
        guard let asset = playback.asset, !frames.isEmpty else { return }
        let fps = playback.fps, duration = playback.duration, edits = playback.edits, session = model.privateAlbumSession
        let title = frames.count == 1 ? "Saving frame \(frames[0].formatted())" : "Saving \(frames.count.formatted()) frames"
        model.run(title, symbol: "photo.stack", weight: frames.count == 1 ? .light : .heavy, onError: { failed($0.localizedDescription) }) {
            let folder = try await model.frameFolder(for: entry, session: session)
            let generator = AVAssetImageGenerator(asset: asset); generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 7680, height: 7680)
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            if !edits.visualIdentity { generator.videoComposition = try await VideoRendering.composition(asset: asset, edits: edits) }
            defer { generator.cancelAllCGImageGeneration() }
            let stem = MediaOutputName.stem(entry.name, fallback: "Video")
            let digits = max(4, String(FrameMath.count(duration: duration, fps: fps)).count)
            for frame in frames.prefix(limit) {
                try Task.checkCancellation()
                let time = FrameMath.time(ofFrame: frame, fps: fps, duration: duration)
                let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60_000)).image
                let data = try await BackgroundWork.run { guard let data = UIImage(cgImage: image).pngData() else { throw FMError.invalidData }; return data }
                let number = String(repeating: "0", count: max(0, digits - String(frame).count)) + String(frame)
                try await model.saveFrameImage(data, name: stem + " frame " + number + ".png", in: folder)
            }
            model.showToast(frames.count == 1 ? "Saved the frame in “\(stem) Frames”" : "Saved \(min(frames.count, limit).formatted()) frames in “\(stem) Frames”", symbol: "photo.stack")
        }
    }
}

/// Saves a run of frames: from one frame to another, every so many frames.
struct FrameRangeSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var playback: PlaybackController
    let entry: ExplorerEntry
    @State private var start = 0
    @State private var end = 0
    @State private var every = 1
    private var last: Int { max(0, playback.frameCount - 1) }
    private var requestedCount: Int { FrameMath.rangeCount(from: start, to: end, every: every) }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    bound("From frame", $start)
                    bound("To frame", $end)
                    Stepper(value: $every, in: 1...max(1, last)) { LabeledContent("Every", value: every == 1 ? "frame" : "\(every.formatted()) frames") }
                } footer: {
                    Text("\(min(requestedCount, FrameExport.limit).formatted()) PNG images in “\((entry.name as NSString).deletingPathExtension) Frames” beside the video" +
                         (requestedCount > FrameExport.limit ? ", the first \(FrameExport.limit) of the range." : ".") +
                         " " + FrameMath.timecode(FrameMath.time(ofFrame: min(start, end), fps: playback.fps, duration: playback.duration), fps: playback.fps) + " – " +
                         FrameMath.timecode(FrameMath.time(ofFrame: max(start, end), fps: playback.fps, duration: playback.duration), fps: playback.fps))
                }
                Section {
                    Button("Next 10 Seconds from Here") { start = playback.currentFrame; end = min(last, start + Int((playback.fps * 10).rounded())) }
                    Button("Whole Video, One per Second") { start = 0; end = last; every = max(1, Int(playback.fps.rounded())) }
                }
            }
            .appNavigationTitle("Save Frames").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let frames = FrameMath.frames(from: start, to: end, every: every, limit: FrameExport.limit)
                        FrameExport.save(frames, playback: playback, entry: entry, model: model) { model.showToast($0, symbol: "exclamationmark.triangle") }
                        dismiss()
                    }.disabled(playback.frameCount == 0)
                }
            }
        }
        .onAppear { start = playback.currentFrame; end = min(last, start + 23) }
        .presentationDetents([.medium, .large])
    }
    private func bound(_ title: String, _ value: Binding<Int>) -> some View {
        HStack {
            Stepper(value: value, in: 0...last) { LabeledContent(title, value: value.wrappedValue.formatted()) }
            Button("Here") { value.wrappedValue = playback.currentFrame }.buttonStyle(.bordered)
        }
    }
}
