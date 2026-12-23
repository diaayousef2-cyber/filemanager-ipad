import SwiftUI
import FileManagerCore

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
            if playback.frameRate <= 0 { Image(systemName: "questionmark.circle").foregroundStyle(Design.warning).accessibilityLabel("Frame rate guessed") }
        }
        .font(.subheadline.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
        .padding(.horizontal, 14).padding(.vertical, 7).background(.black.opacity(0.5), in: Capsule())
        .accessibilityElement(children: .combine).accessibilityIdentifier("frame.readout")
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
    private var requested: Int { FrameMath.rangeCount(from: start, to: end, every: every) }

    var body: some View {
        PanelSheet("Save Frames", size: .standard, close: .cancel, confirm: PanelAction("Save", enabled: playback.frameCount > 0) { save() }) {
            Form {
                Section {
                    bound("From frame", $start)
                    bound("To frame", $end)
                    Stepper(value: $every, in: 1...max(1, last)) { LabeledContent("Every", value: every == 1 ? "frame" : "\(every.formatted()) frames") }
                } footer: { Text(summary) }
                Section {
                    Button("Next 10 Seconds from Here") { start = playback.currentFrame; end = min(last, start + Int((playback.fps * 10).rounded())) }
                    Button("Whole Video, One per Second") { start = 0; end = last; every = max(1, Int(playback.fps.rounded())) }
                }
            }
        }
        .onAppear { start = playback.currentFrame; end = min(last, start + 23) }
    }

    private var summary: String {
        let folder = (entry.name as NSString).deletingPathExtension, saved = min(requested, FrameExport.limit)
        let more = requested > FrameExport.limit ? ", the first \(FrameExport.limit) of the range." : "."
        return saved.formatted() + " PNG images in “" + folder + " Frames” beside the video" + more + " " + timecode(min(start, end)) + " – " + timecode(max(start, end))
    }
    private func timecode(_ frame: Int) -> String {
        FrameMath.timecode(FrameMath.time(ofFrame: frame, fps: playback.fps, duration: playback.duration), fps: playback.fps)
    }
    private func save() {
        let frames = FrameMath.frames(from: start, to: end, every: every, limit: FrameExport.limit)
        FrameExport.save(frames, playback: playback, entry: entry, model: model) { model.showToast($0, symbol: "exclamationmark.triangle") }
        dismiss()
    }
    private func bound(_ title: String, _ value: Binding<Int>) -> some View {
        HStack {
            Stepper(value: value, in: 0...last) { LabeledContent(title, value: value.wrappedValue.formatted()) }
            Button("Here") { value.wrappedValue = playback.currentFrame }.rowAction()
        }
    }
}
