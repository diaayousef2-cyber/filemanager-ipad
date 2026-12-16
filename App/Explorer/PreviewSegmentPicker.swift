import SwiftUI
import AVFoundation
import FileManagerCore

/// Choose which part of a video its animated tile shows: drag to the moment, see the frames
/// the tile will use, save. "Whole Video" spreads the frames across the video again. The start
/// is the item's thumbnail time (also its still poster); frames are made in memory only.
struct PreviewSegmentPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entry: ExplorerEntry
    @State private var file: OpenFile?
    @State private var loader: EncryptedAssetLoader?
    @State private var asset: AVURLAsset?
    @State private var duration: Double?
    @State private var start = 0.0
    @State private var frames: [UIImage] = []
    @State private var failed: String?
    var body: some View {
        NavigationStack {
            VStack(spacing: Design.Space.l) {
                stage
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .background(.black, in: RoundedRectangle(cornerRadius: Design.Radius.panel, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: Design.Radius.panel, style: .continuous))
                if let duration {
                    VStack(spacing: Design.Space.s) {
                        Slider(value: $start, in: 0...max(0.1, duration - model.previewSeconds)) { Text("Preview start") }
                            .accessibilityValue(PlayerTime.text(start))
                        HStack {
                            Text(PlayerTime.text(start) + " – " + PlayerTime.text(min(duration, start + model.previewSeconds)))
                                .font(.subheadline.monospacedDigit().weight(.medium))
                            Spacer()
                            Text("\(model.previewFrames) frames · \(Int(model.previewSeconds)) s").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    strip
                } else if failed == nil {
                    ProgressView("Reading the video…")
                }
                if let failed { ContentUnavailableView("Preview unavailable", systemImage: "film", description: Text(failed)) }
                Spacer(minLength: 0)
            }
            .padding(Design.Space.xl)
            .navigationTitle("Choose Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { model.setPoster(entry, seconds: max(0.01, start)); dismiss() }.disabled(duration == nil).fontWeight(.semibold)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Use Frames from the Whole Video", systemImage: "film.stack") { model.setPoster(entry, seconds: 0); dismiss() }
                        .disabled(entry.thumbnailTime <= 0)
                }
            }
        }
        .task { await open() }
        .task(id: start) { await render() }
        .onDisappear(perform: close)
    }
    @ViewBuilder private var stage: some View {
        if frames.count > 1, !reduceMotion {
            let interval = max(0.15, model.previewSeconds / Double(frames.count))
            TimelineView(.periodic(from: .now, by: interval)) { context in
                Image(uiImage: frames[Int(context.date.timeIntervalSinceReferenceDate / interval) % frames.count]).resizable().scaledToFit()
            }
        } else if let first = frames.first {
            Image(uiImage: first).resizable().scaledToFit()
        } else {
            ProgressView().tint(.white)
        }
    }
    private var strip: some View {
        HStack(spacing: Design.Space.xs) {
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                Image(uiImage: frame).resizable().scaledToFill()
                    .frame(maxWidth: .infinity).frame(height: 56).clipped()
                    .clipShape(RoundedRectangle(cornerRadius: Design.Radius.small, style: .continuous))
            }
        }
        .accessibilityHidden(true)
    }
    private func open() async {
        do {
            let opened = try await model.open(entry)
            file = opened
            if let url = opened.url { asset = AVURLAsset(url: url) }
            else if let reader = opened.reader { let made = EncryptedAssetLoader(reader: reader, name: entry.name); loader = made; asset = made.asset }
            guard let asset else { throw FMError.invalidData }
            let seconds = try await asset.load(.duration).seconds
            guard seconds.isFinite, seconds > 0 else { throw FMError.unsupported("This video does not report its length.") }
            duration = seconds
            start = entry.thumbnailTime > 0 ? min(entry.thumbnailTime, max(0, seconds - model.previewSeconds)) : 0
            await render()
        } catch { failed = error.localizedDescription }
    }
    /// Frames for the current start, a quarter second after the finger rests.
    private func render() async {
        guard let asset, let duration else { return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let times = PreviewPlan.times(duration: duration, start: max(0.01, start), segment: model.previewSeconds, count: model.previewFrames)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        var made: [UIImage] = []
        for await result in generator.images(for: times.map { CMTime(seconds: $0, preferredTimescale: 600) }) {
            if Task.isCancelled { generator.cancelAllCGImageGeneration(); return }
            if let image = (try? result.image) { made.append(UIImage(cgImage: image)) }
        }
        frames = made
    }
    private func close() {
        if let reader = file?.reader { reader.revoke(); Task { await model.vault.release(reader) } }
        file = nil; asset = nil; loader = nil; frames = []
    }
}
