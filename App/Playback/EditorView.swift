import SwiftUI
import AVFoundation
import VLCKit
import FileManagerCore

/// The editor's own preview: an `AVPlayer` on the trimmed, re-timed composition with the
/// color, crop and rotation applied, rebuilt 150 ms after a change. A second, muted player
/// shows the original at the same moment for the before/after view. Nothing touches the file
/// until Export.
@MainActor final class EditorPreview: ObservableObject {
    let source: AVURLAsset?
    let sourceDuration: Double
    let kind: FileKind
    let clock = PlaybackClock()
    @Published private(set) var edited: AVPlayer?
    @Published private(set) var original: AVPlayer?
    @Published private(set) var duration = 0.0
    @Published private(set) var playing = false
    @Published private(set) var building = false
    @Published var problem: String?
    /// VLC-only media: a still frame through the same filter chain.
    @Published private(set) var still: UIImage?
    private var map: EditTimeMap?
    private var edits = VideoEdits()
    private var build: Task<Void, Never>?
    private var observer: Any?
    private var observed: AVPlayer?
    private var stillTask: Task<Void, Never>?
    private var stillSource: CIImage?
    private var stillMaker: VLCStillMaker?
    private var stopped = false

    init(playback: PlaybackController) {
        kind = playback.file.entry.kind
        sourceDuration = playback.duration
        if !playback.usingVLC, !playback.streamed, let asset = playback.asset {
            source = asset
            if kind == .video { let player = AVPlayer(playerItem: AVPlayerItem(asset: asset)); player.isMuted = true; original = player }
        } else {
            source = nil
            problem = playback.streamed ? "Saved streams cannot be edited yet. Play them here, or export them once they are saved as a single video." :
                "Motion preview and export need a format Apple's decoder supports. Colors, crop and rotation are previewed on a still frame."
            if kind == .video, !playback.streamed { stillMaker = VLCStillMaker(playback: playback) }
        }
    }

    func update(_ next: VideoEdits, at sourceTime: Double) {
        guard !stopped else { return }
        edits = next
        build?.cancel()
        if source == nil { refreshStill(at: sourceTime); return }
        building = true
        build = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, !self.stopped, let source = self.source else { return }
            do {
                try next.validate(duration: self.sourceDuration)
                let composition = try await VideoRendering.trimmed(asset: source, edits: next)
                let video = self.kind == .video && !next.visualIdentity ? try await VideoRendering.composition(asset: composition, edits: next, maxSide: 1920) : nil
                try Task.checkCancellation(); guard !self.stopped else { return }
                let item = AVPlayerItem(asset: composition)
                item.videoComposition = video; item.audioTimePitchAlgorithm = .spectral
                let previous = self.map.map { $0.source(fromEdited: self.clock.seconds) } ?? sourceTime
                let map = EditTimeMap(edits: next, duration: self.sourceDuration)
                self.map = map; self.duration = map?.duration ?? 0
                let player: AVPlayer
                if let edited = self.edited { edited.replaceCurrentItem(with: item); player = edited } else { player = AVPlayer(playerItem: item); self.edited = player; self.observe(player) }
                let target = map?.edited(fromSource: previous) ?? 0
                self.clock.seconds = target
                await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                self.syncOriginal(force: true)
                if self.playing { player.playImmediately(atRate: 1) }
                self.problem = nil
            } catch is CancellationError {} catch { self.problem = error.localizedDescription }
            if !Task.isCancelled { self.building = false }
        }
    }

    private func observe(_ player: AVPlayer) {
        observed = player
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, time.seconds.isFinite else { return }
                self.clock.seconds = time.seconds
                if self.playing, self.duration > 0, time.seconds >= self.duration - 0.05 { self.pause() }
                self.syncOriginal(force: false)
            }
        }
    }

    /// Keeps the original at the same source moment; while playing it runs at the edit's speed.
    private func syncOriginal(force: Bool) {
        guard let original, let map else { return }
        let target = map.source(fromEdited: clock.seconds)
        let drift = abs(original.currentTime().seconds - target)
        if force || !playing || drift > 0.15 { original.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        if playing { if original.rate != Float(map.speed) { original.rate = Float(map.speed) } } else if original.rate != 0 { original.pause() }
    }

    func toggle() { playing ? pause() : play() }
    func play() {
        guard let edited else { return }
        if duration > 0, clock.seconds >= duration - 0.05 { seek(0) }
        playing = true; edited.playImmediately(atRate: 1); syncOriginal(force: true)
    }
    func pause() { playing = false; edited?.pause(); original?.pause() }
    func seek(_ time: Double) {
        guard duration > 0 else { if source == nil { refreshStill(at: time) }; return }
        let target = min(duration, max(0, time))
        clock.seconds = target
        edited?.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        syncOriginal(force: true)
    }
    /// The source time shown now (for "Use playhead").
    var sourceTime: Double { map?.source(fromEdited: clock.seconds) ?? clock.seconds }

    private func refreshStill(at time: Double) {
        guard let stillMaker else { return }
        let edits = self.edits
        stillTask?.cancel()
        stillTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            if self.stillSource == nil { self.stillSource = await stillMaker.frame(at: time) }
            guard let source = self.stillSource, !Task.isCancelled else { return }
            let upright = source.extent.size
            let output = VideoRendering.outputSize(upright: upright, edits: edits, maxSide: 1280)
            let rendered = VideoRendering.render(source, edits: edits, output: output)
            if let cg = VideoRendering.context.createCGImage(rendered, from: CGRect(origin: .zero, size: output)) { self.still = UIImage(cgImage: cg) }
        }
    }

    func stop() {
        stopped = true; build?.cancel(); stillTask?.cancel(); stillMaker?.cancel()
        if let observer, let observed { observed.removeTimeObserver(observer) }
        observer = nil; observed = nil
        edited?.pause(); edited?.replaceCurrentItem(with: nil); original?.pause(); original?.replaceCurrentItem(with: nil)
        edited = nil; original = nil; still = nil; stillSource = nil
    }
}

/// One frame of a VLC-only video, in memory, for the still-frame editor preview.
@MainActor final class VLCStillMaker {
    private let make: () -> VLCMedia?
    private var thumbnailer: VLCMediaThumbnailer?
    private var relay: ThumbnailRelay?
    private let duration: Double
    init(playback: PlaybackController) {
        duration = playback.duration
        if let reader = playback.file.reader { make = { VLCMedia(stream: EncryptedInputStream(reader: reader)) } }
        else if let url = playback.file.url { make = { VLCMedia(url: url) } }
        else { make = { nil } }
    }
    func frame(at time: Double) async -> CIImage? {
        guard let media = make() else { return nil }
        return await withCheckedContinuation { continuation in
            let relay = ThumbnailRelay { image in continuation.resume(returning: image.map { CIImage(cgImage: $0) }) }
            let thumbnailer = VLCMediaThumbnailer(media: media, delegate: relay, andVLCLibrary: nil)
            thumbnailer.thumbnailWidth = 1280; thumbnailer.thumbnailHeight = 0
            thumbnailer.snapshotPosition = Float(duration > 0 ? min(0.98, max(0.02, time / duration)) : 0.1)
            self.relay = relay; self.thumbnailer = thumbnailer
            thumbnailer.fetchThumbnail()
        }
    }
    func cancel() { thumbnailer?.delegate = nil; thumbnailer = nil; relay = nil }
}

/// Before/after: the original on the left of the line, the edit on the right; hold to see
/// the original alone.
private struct PreviewStage: View {
    @ObservedObject var preview: EditorPreview
    let compare: Bool
    @Binding var split: Double
    @State private var holding = false
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack {
                Color.black
                if let still = preview.still { Image(uiImage: still).resizable().scaledToFit() }
                else if preview.kind == .audio { Image(systemName: "waveform").font(.system(size: 64, weight: .ultraLight)).foregroundStyle(.indigo.gradient) }
                else if let edited = preview.edited {
                    PlayerSurface(player: edited)
                    if let original = preview.original, compare || holding {
                        PlayerSurface(player: original)
                            .mask(alignment: .leading) { Rectangle().frame(width: holding ? width : width * split) }
                    }
                }
                if compare && !holding && preview.original != nil {
                    Rectangle().fill(.white).frame(width: 2).shadow(radius: 2).position(x: width * split, y: geometry.size.height / 2)
                    Image(systemName: "arrow.left.and.right.circle.fill").font(.title).foregroundStyle(.white, .black.opacity(0.5))
                        .position(x: width * split, y: geometry.size.height / 2)
                        .gesture(DragGesture(minimumDistance: 0).onChanged { split = min(0.95, max(0.05, $0.location.x / max(1, width))) })
                        .accessibilityLabel("Before and after divider")
                    HStack { tag("Before"); Spacer(); tag("After") }.padding(10).frame(maxHeight: .infinity, alignment: .top)
                }
                if holding { tag("Original").padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
                if preview.building { ProgressView().tint(.white).padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing) }
            }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 30, perform: {}, onPressingChanged: { holding = $0 && preview.original != nil })
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain).accessibilityLabel("Edited preview").accessibilityHint("Touch and hold to see the original.")
    }
    private func tag(_ text: String) -> some View { Text(text).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white) }
}

struct EditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var playback: PlaybackController
    let workspace: MediaWorkspaceController
    let pane: MediaPane
    @StateObject private var preview: EditorPreview
    @State private var edits: VideoEdits
    @State private var compare = false
    @State private var split = 0.5
    @State private var output: VideoOutput
    @State private var resolution = 1920.0
    @State private var gifWidth = 640.0
    @State private var gifFPS = 10
    @State private var gifLoops = 0
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var exportID = UUID()
    @State private var exportJob: FileJob?
    @State private var result: String?
    @State private var problem: String?
    private var file: OpenFile { pane.file }

    init(playback: PlaybackController, workspace: MediaWorkspaceController, pane: MediaPane) {
        self.playback = playback; self.workspace = workspace; self.pane = pane
        _preview = StateObject(wrappedValue: EditorPreview(playback: playback))
        _edits = State(initialValue: playback.edits)
        _output = State(initialValue: pane.file.entry.kind == .audio ? .audio : .h264)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PreviewStage(preview: preview, compare: compare, split: $split).frame(height: 300).listRowInsets(EdgeInsets())
                    if preview.duration > 0 {
                        EditorTimeline(preview: preview, clock: preview.clock)
                    }
                    if file.entry.kind == .video, preview.original != nil {
                        Picker("View", selection: $compare) { Text("Edited").tag(false); Text("Before / After").tag(true) }.pickerStyle(.segmented)
                    }
                    if let message = preview.problem { Label(message, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
                } footer: { Text("Changes never replace the original: export saves a new file beside it. Touch and hold the preview to see the original.") }
                if file.entry.kind == .video {
                    Section {
                        adjustment("Contrast", value: $edits.contrast, range: 0.25...2.5)
                        adjustment("Brightness", value: $edits.brightness, range: -0.5...0.5)
                        adjustment("Color saturation", value: $edits.saturation, range: 0...2)
                    } header: { sectionHeader("Color") { edits.contrast = 1; edits.brightness = 0; edits.saturation = 1 } }
                    Section {
                        Picker("Rotate", selection: $edits.quarterTurns) { ForEach(0..<4) { Text("\($0 * 90)°").tag($0) } }.pickerStyle(.segmented)
                        adjustment("Crop width", value: $edits.cropWidth, range: 0.1...1)
                        adjustment("Crop height", value: $edits.cropHeight, range: 0.1...1)
                        adjustment("Horizontal position", value: $edits.cropX, range: 0...max(0.001, 1 - edits.cropWidth))
                        adjustment("Vertical position", value: $edits.cropY, range: 0...max(0.001, 1 - edits.cropHeight))
                        Button("Center crop") { edits.cropX = (1 - edits.cropWidth) / 2; edits.cropY = (1 - edits.cropHeight) / 2 }
                    } header: { sectionHeader("Frame") { edits.quarterTurns = 0; edits.cropX = 0; edits.cropY = 0; edits.cropWidth = 1; edits.cropHeight = 1 } }
                }
                Section {
                    let duration = playback.duration
                    HStack { Text("Start"); Spacer(); Text(PlayerTime.text(edits.trimStart)).monospacedDigit(); Button("Use playhead") { edits.trimStart = min(preview.sourceTime, max(0, edits.end(duration: duration) - 0.05)) }.buttonStyle(.bordered) }
                    Slider(value: $edits.trimStart, in: 0...max(0.001, edits.end(duration: duration) - 0.05)).disabled(duration < 0.05)
                    HStack { Text("End"); Spacer(); Text(PlayerTime.text(edits.end(duration: duration))).monospacedDigit(); Button("Use playhead") { edits.trimEnd = min(duration, max(edits.trimStart + 0.05, preview.sourceTime)) }.buttonStyle(.bordered) }
                    Slider(value: Binding(get: { edits.end(duration: duration) }, set: { edits.trimEnd = $0 }), in: min(duration, edits.trimStart + 0.05)...max(0.001, duration)).disabled(duration < 0.05)
                    Picker("Speed", selection: $edits.speed) { ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { Text("\($0.formatted())×").tag($0) } }
                    Toggle("Remove sound", isOn: $edits.muted)
                } header: { sectionHeader("Cut & sound") { edits.trimStart = 0; edits.trimEnd = 0; edits.speed = 1; edits.muted = false } }
                exportSection
                Section { Button("Reset all adjustments", role: .destructive) { edits = VideoEdits() } }
            }
            .navigationTitle(file.entry.kind == .audio ? "Audio tools" : "Edit video").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if file.entry.kind == .video, preview.source != nil {
                    ToolbarItem(placement: .primaryAction) { Button("Save Frame", systemImage: "camera", action: saveFrame).disabled(exporting) }
                }
            }
        }
        .presentationDetents([.large])
        .onAppear { preview.update(edits, at: playback.seconds) }
        .onChange(of: edits) { _, value in
            var bounded = value
            bounded.cropX = min(bounded.cropX, 1 - bounded.cropWidth); bounded.cropY = min(bounded.cropY, 1 - bounded.cropHeight)
            if bounded != value { edits = bounded; return }
            // The pane keeps the look too (its own playback previews color, crop and rotation).
            playback.edits = value; playback.applyEdits()
            preview.update(value, at: preview.sourceTime)
        }
        .onDisappear { preview.stop(); if exporting { exportJob?.cancel() } }
        .alert("Media export", isPresented: Binding(get: { problem != nil || result != nil }, set: { if !$0 { problem = nil; result = nil } })) {
            Button("OK") { problem = nil; result = nil }
        } message: { Text(problem ?? result ?? "") }
    }

    private var exportSection: some View {
        Section("Export") {
            Picker("Format", selection: $output) { ForEach(file.entry.kind == .audio ? [.audio] : VideoOutput.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            if output == .gif {
                Picker("Maximum dimension", selection: $gifWidth) { ForEach([320.0, 480, 640, 960], id: \.self) { Text("\(Int($0)) px").tag($0) } }
                Picker("Frame rate", selection: $gifFPS) { ForEach([5, 10, 15], id: \.self) { Text("\($0) fps").tag($0) } }
                Picker("Repeats", selection: $gifLoops) { Text("Forever").tag(0); Text("Once").tag(1); Text("3 times").tag(3) }
                let length = EditTimeMap(edits: edits, duration: playback.duration)?.duration ?? 0
                let aspect = playback.videoSize.height > 0 ? playback.videoSize.width * edits.cropWidth / (playback.videoSize.height * edits.cropHeight) : 16.0 / 9
                LabeledContent("Estimated size", value: length > 20 ? "Choose 20 s or less" : "about " + ByteCountFormatter.string(fromByteCount: VideoRendering.gifEstimate(duration: length, width: gifWidth, aspect: edits.quarterTurns % 2 == 0 ? aspect : 1 / aspect, fps: gifFPS), countStyle: .file))
            } else if output != .audio {
                Picker("Maximum dimension", selection: $resolution) { ForEach([1280.0, 1920, 3840], id: \.self) { Text("\(Int($0)) px").tag($0) } }
            }
            if exporting { ProgressView(value: progress > 0 ? progress : nil); Button("Cancel export", role: .cancel) { exportJob?.cancel() } }
            else { Button("Save New \(output.ext.uppercased())", systemImage: "square.and.arrow.down", action: export).disabled(playback.duration <= 0 || preview.source == nil) }
        }
    }

    private func sectionHeader(_ title: String, reset: @escaping () -> Void) -> some View {
        HStack { Text(title); Spacer(); Button("Reset", action: reset).font(.caption).textCase(nil) }
    }
    private func adjustment(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            HStack { Text(title); Spacer(); Text(value.wrappedValue.formatted(.number.precision(.fractionLength(2)))).foregroundStyle(.secondary).monospacedDigit() }
            Slider(value: value, in: range)
        }.accessibilityElement(children: .contain)
    }

    private func export() {
        guard let asset = preview.source else { return }
        let edits = self.edits, format = output, maxSide = resolution, width = gifWidth, fps = gifFPS, loops = gifLoops, duration = playback.duration
        let name = generatedName(suffix: "-edited", ext: format.ext)
        let job = UUID(); exportID = job; exporting = true; progress = 0; result = nil
        exportJob = model.run("Exporting “" + name + "”", symbol: "film", onError: { problem = $0.localizedDescription; if exportID == job { exporting = false } }) {
            defer { if exportID == job { exporting = false } }
            try edits.validate(duration: duration)
            if format == .gif {
                let data = try await VideoRendering.gif(asset: asset, edits: edits, width: width, fps: fps, loops: loops) { fraction in Task { @MainActor in if exportID == job && exporting { progress = fraction } } }
                try await model.saveGeneratedData(data, name: name, source: file.entry)
            } else {
                let directory = try StagingArea.freshURL()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                defer { try? FileManager.default.removeItem(at: directory) }
                let pending = directory.appendingPathComponent("Output." + format.ext)
                try await VideoRendering.export(asset: asset, edits: edits, format: format, maxSide: maxSide, to: pending)
                try await model.saveGeneratedFile(pending, name: name, source: file.entry)
            }
            result = file.entry.vaultID == nil ? "Saved a new file beside the original." : "Saved a new file beside the original in your private library."
        }
    }

    private func saveFrame() {
        guard let asset = preview.source else { return }
        let seconds = preview.sourceTime, edits = self.edits
        model.run("Saving frame", symbol: "camera", weight: .light, onError: { problem = $0.localizedDescription }) {
            let generator = AVAssetImageGenerator(asset: asset); generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 3840, height: 3840)
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            generator.videoComposition = try await VideoRendering.composition(asset: asset, edits: edits)
            defer { generator.cancelAllCGImageGeneration() }
            let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            let data = try await BackgroundWork.run { guard let data = UIImage(cgImage: image).pngData() else { throw FMError.invalidData }; return data }
            try await model.saveGeneratedData(data, name: generatedName(suffix: "-frame", ext: "png"), source: file.entry)
            result = "Saved the frame as a new PNG."
        }
    }

    private func generatedName(suffix: String, ext: String) -> String {
        var stem = ""
        for character in (file.entry.name as NSString).deletingPathExtension { if stem.utf8.count + String(character).utf8.count > 180 { break }; stem.append(character) }
        return (stem.isEmpty ? "Media" : stem) + suffix + "." + ext
    }
}

private struct EditorTimeline: View {
    @ObservedObject var preview: EditorPreview
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        HStack(spacing: 12) {
            Button(action: preview.toggle) { Image(systemName: preview.playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44) }
                .buttonStyle(.plain).foregroundStyle(Design.accent).accessibilityLabel(preview.playing ? "Pause preview" : "Play preview")
            PrecisionTimeline(seconds: clock.seconds, duration: preview.duration, began: preview.pause, changed: { time, _ in preview.seek(time) }, ended: {}).frame(height: 40)
            Text(PlayerTime.text(clock.seconds) + " / " + PlayerTime.text(preview.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}
