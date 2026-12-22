import SwiftUI
import AVFoundation
import VLCKit
import FileManagerCore

/// The editor's own preview: an `AVPlayer` on the trimmed, re-timed composition with the
/// color, crop and rotation applied, rebuilt 150 ms after a change. A second decoder lives
/// only while the original is actually visible in before/after or touch-and-hold.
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
    private var stillSource: (time: Double, image: CIImage)?
    private var stillMaker: VLCStillMaker?
    private var stopped = false

    init(playback: PlaybackController) {
        kind = playback.file.entry.kind
        sourceDuration = playback.duration
        if !playback.usingVLC, !playback.streamed, let asset = playback.asset {
            source = asset
        } else {
            source = nil
            problem = playback.streamed ? "Saved streams cannot be edited yet. Play them here, or export them once they are saved as a single video." :
                "Motion preview and export need a format Apple's decoder supports. Colors, crop and rotation are previewed on a still frame."
            if kind == .video, !playback.streamed { stillMaker = VLCStillMaker(playback: playback) }
        }
    }

    var canCompare: Bool { !stopped && kind == .video && source != nil }
    func setComparing(_ wanted: Bool) {
        if wanted, canCompare, let source {
            guard original == nil else { return }
            let player = AVPlayer(playerItem: AVPlayerItem(asset: source))
            player.isMuted = true; original = player; syncOriginal(force: true)
        } else if let previous = original {
            previous.pause(); previous.replaceCurrentItem(with: nil); original = nil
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
                try Task.checkCancellation()
                guard !self.stopped, player.currentItem === item else { return }
                self.syncOriginal(force: true)
                if self.playing { player.playImmediately(atRate: 1) }
                self.problem = nil
            } catch is CancellationError {} catch { if !Task.isCancelled && !self.stopped { self.problem = error.localizedDescription } }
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
        if force || drift > (playing ? 0.15 : 1.0 / 120) {
            original.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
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
        let edits = self.edits, requested = time.isFinite ? min(max(0, time), max(0, sourceDuration)) : 0
        stillTask?.cancel()
        stillTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !self.stopped, !Task.isCancelled else { return }
            let source: CIImage
            if let cached = self.stillSource, cached.time == requested { source = cached.image }
            else {
                guard let fresh = await stillMaker.frame(at: requested), !Task.isCancelled, !self.stopped else { return }
                source = fresh; self.stillSource = (requested, fresh)
            }
            // On the fallback path a real Core Image render can otherwise block gestures on
            // the main actor. Filters share the export context; only one rendered still is kept.
            let cg = try? await BackgroundWork.run {
                try Task.checkCancellation()
                let output = VideoRendering.outputSize(upright: source.extent.size, edits: edits, maxSide: 1280)
                let rendered = VideoRendering.render(source, edits: edits, output: output)
                return VideoRendering.context.createCGImage(rendered, from: CGRect(origin: .zero, size: output))
            }
            if let cg, !Task.isCancelled, !self.stopped { self.still = UIImage(cgImage: cg) }
        }
    }

    func stop() {
        stopped = true; build?.cancel(); stillTask?.cancel(); stillMaker?.cancel()
        if let observer, let observed { observed.removeTimeObserver(observer) }
        observer = nil; observed = nil
        edited?.pause(); edited?.replaceCurrentItem(with: nil); setComparing(false)
        edited = nil; still = nil; stillSource = nil
    }
}

/// One frame of a VLC-only video, in memory, for the still-frame editor preview.
@MainActor final class VLCStillMaker {
    private let make: () -> VLCMedia?
    private var thumbnailer: VLCMediaThumbnailer?
    private var relay: ThumbnailRelay?
    private var request: UUID?
    private let duration: Double
    private let width: CGFloat
    init(playback: PlaybackController, width: CGFloat = 1280) {
        duration = playback.duration; self.width = width
        if let reader = playback.file.reader { make = { VLCMedia(stream: EncryptedInputStream(reader: reader)) } }
        else if let url = playback.file.url { make = { VLCMedia(url: url) } }
        else { make = { nil } }
    }
    func frame(at time: Double) async -> CIImage? { await image(at: time).map { CIImage(cgImage: $0) } }
    func image(at time: Double) async -> CGImage? {
        cancel()
        guard !Task.isCancelled, let media = make() else { return nil }
        let id = UUID(); request = id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let relay = ThumbnailRelay { [weak self] image in
                    if self?.request == id { self?.detach() }
                    continuation.resume(returning: image)
                }
                let thumbnailer = VLCMediaThumbnailer(media: media, delegate: relay, andVLCLibrary: nil)
                thumbnailer.thumbnailWidth = width; thumbnailer.thumbnailHeight = 0
                thumbnailer.snapshotPosition = Float(duration > 0 ? min(1, max(0, time / duration)) : 0.1)
                self.relay = relay; self.thumbnailer = thumbnailer
                thumbnailer.fetchThumbnail()
            }
        } onCancel: {
            Task { @MainActor [weak self] in if self?.request == id { self?.cancel() } }
        }
    }
    private func detach() { request = nil; thumbnailer?.delegate = nil; thumbnailer = nil; relay = nil }
    func cancel() { let current = relay; detach(); current?.cancel() }
}

/// Before/after: the original on the left of the line, the edit on the right; hold to see
/// the original alone.
private struct PreviewStage: View {
    @ObservedObject var preview: EditorPreview
    let compare: Bool
    @Binding var split: Double
    @GestureState private var holding = false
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
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("editor.preview")).onChanged { split = min(0.95, max(0.05, $0.location.x / max(1, width))) })
                        .accessibilityLabel("Before and after divider")
                        .accessibilityValue(split.formatted(.percent.precision(.fractionLength(0))))
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: split = min(0.95, split + 0.05)
                            case .decrement: split = max(0.05, split - 0.05)
                            @unknown default: break
                            }
                        }
                    HStack { tag("Before"); Spacer(); tag("After") }.padding(10).frame(maxHeight: .infinity, alignment: .top)
                }
                if holding { tag("Original").padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
                if preview.building { ProgressView().tint(.white).padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing) }
            }
            .coordinateSpace(name: "editor.preview")
            .contentShape(Rectangle())
            // GestureState resets on every release *and* cancellation. A late
            // recognition callback cannot switch the original decoder back on.
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.25, maximumDistance: 30)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($holding) { phase, held, _ in
                        if case .second(true, _) = phase, !compare, preview.canCompare { held = true }
                    }
            )
        }
        .onChange(of: compare || holding, initial: true) { _, shown in preview.setComparing(shown) }
        .onDisappear { preview.setComparing(false) }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain).accessibilityLabel("Edited preview").accessibilityHint("Touch and hold to see the original.")
    }
    private func tag(_ text: String) -> some View { Text(text).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.55), in: Capsule()).foregroundStyle(.white) }
}

struct EditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var playback: PlaybackController
    let file: OpenFile
    @StateObject private var preview: EditorPreview
    @State private var edits: VideoEdits
    @State private var compare = false
    @State private var split = 0.5
    @State private var choice: ExportChoice
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var exportID = UUID()
    @State private var exportJob: FileJob?
    @State private var result: String?
    @State private var problem: String?

    init(playback: PlaybackController, file: OpenFile) {
        self.playback = playback; self.file = file
        _preview = StateObject(wrappedValue: EditorPreview(playback: playback))
        _edits = State(initialValue: playback.edits)
        var choice = ExportChoice.remembered
        if file.entry.kind == .audio { choice.format = .audio }
        _choice = State(initialValue: choice)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PreviewStage(preview: preview, compare: compare, split: $split).frame(height: 300).listRowInsets(EdgeInsets())
                    if preview.duration > 0 {
                        EditorTimeline(preview: preview, clock: preview.clock)
                    }
                    if preview.canCompare {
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
            .appNavigationTitle(file.entry.kind == .audio ? "Audio tools" : "Edit video").navigationBarTitleDisplayMode(.inline)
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
        let length = EditTimeMap(edits: edits, duration: playback.duration)?.duration ?? 0
        let upright = playback.videoSize
        let output = upright.width > 0 ? VideoRendering.outputSize(upright: upright, edits: edits, maxSide: ExportPlanning.maxVideoSide) : .zero
        return Group {
            ExportOptionsSection(choice: $choice, formats: file.entry.kind == .audio ? [.audio] : ExportFormat.allCases, duration: length,
                                 sourceSize: output, sourceFPS: playback.fps, hasSound: !edits.muted)
            Section {
                if exporting { ProgressView(value: progress > 0 ? progress : nil); Button("Cancel export", role: .cancel) { exportJob?.cancel() } }
                else { Button("Save New \(choice.format.ext.uppercased())", systemImage: "square.and.arrow.down", action: export).disabled(playback.duration <= 0 || preview.source == nil) }
            }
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
        let edits = self.edits, choice = self.choice, session = model.privateAlbumSession
        let name = generatedName(suffix: choice.format == .gif ? "-gif" : "-edited", ext: choice.format.ext)
        let job = UUID(); exportID = job; exporting = true; progress = 0; result = nil
        exportJob = model.run("Exporting “" + name + "”", symbol: "film", onError: { problem = $0.localizedDescription; if exportID == job { exporting = false } }) {
            defer { if exportID == job { exporting = false } }
            let directory = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: directory) }
            let pending = directory.appendingPathComponent("Output." + choice.format.ext)
            let work = try await VideoRendering.editedJob(asset: asset, edits: edits, choice: choice)
            try await MediaEncoder.export(work, to: pending) { fraction in Task { @MainActor in if exportID == job && exporting { progress = fraction } } }
            let size = (try? pending.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map { " (" + ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) + ")" } ?? ""
            try await model.saveGeneratedFile(pending, name: name, source: file.entry, session: session)
            result = (file.entry.vaultID == nil ? "Saved a new file beside the original" : "Saved a new file beside the original in your private library") + size + "."
        }
    }

    private func saveFrame() {
        guard let asset = preview.source else { return }
        let seconds = preview.sourceTime, edits = self.edits, session = model.privateAlbumSession
        model.run("Saving frame", symbol: "camera", weight: .light, onError: { problem = $0.localizedDescription }) {
            let generator = AVAssetImageGenerator(asset: asset); generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 3840, height: 3840)
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            generator.videoComposition = try await VideoRendering.composition(asset: asset, edits: edits)
            defer { generator.cancelAllCGImageGeneration() }
            let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            let data = try await BackgroundWork.run { guard let data = UIImage(cgImage: image).pngData() else { throw FMError.invalidData }; return data }
            try await model.saveGeneratedData(data, name: generatedName(suffix: "-frame", ext: "png"), source: file.entry, session: session)
            result = "Saved the frame as a new PNG."
        }
    }

    private func generatedName(suffix: String, ext: String) -> String {
        MediaOutputName.stem(file.entry.name, fallback: "Media") + suffix + "." + ext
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
