import SwiftUI
import AVFoundation
import FileManagerCore

/// One clip of a multi-clip edit: a range of a source video at a speed.
struct ClipSpec: Sendable {
    let asset: AVURLAsset
    let start: Double
    let end: Double
    let speed: Double
    let muted: Bool
}

extension VideoRendering {
    /// Joins clips one after another (each trimmed and re-timed), fits every clip into the
    /// first clip's frame, and lays an optional soundtrack (looped) under the whole edit.
    static func sequence(_ clips: [ClipSpec], soundtrack: AVURLAsset?, maxSide: Double) async throws -> (AVMutableComposition, AVVideoComposition) {
        guard !clips.isEmpty, clips.count <= 100 else { throw FMError.unsupported("Add between 1 and 100 clips.") }
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
        var cursor = CMTime.zero
        var segments: [(range: CMTimeRange, transform: CGAffineTransform, upright: CGSize)] = []
        var hasAudio = false
        for clip in clips {
            guard clip.start.isFinite, clip.end.isFinite, clip.end - clip.start >= 0.05, (0.25...2).contains(clip.speed),
                  let source = try await clip.asset.loadTracks(withMediaType: .video).first else { throw FMError.unsupported("Every clip needs a video track Apple's editor supports.") }
            let range = CMTimeRange(start: CMTime(seconds: clip.start, preferredTimescale: 600), end: CMTime(seconds: clip.end, preferredTimescale: 600))
            try video.insertTimeRange(range, of: source, at: cursor)
            if soundtrack == nil, !clip.muted, let sound = try await clip.asset.loadTracks(withMediaType: .audio).first {
                try audio.insertTimeRange(range, of: sound, at: cursor); hasAudio = true
            }
            var length = range.duration
            if clip.speed != 1 {
                let scaled = CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / clip.speed)
                composition.scaleTimeRange(CMTimeRange(start: cursor, duration: range.duration), toDuration: scaled)
                length = scaled
            }
            let natural = try await source.load(.naturalSize), transform = try await source.load(.preferredTransform)
            let upright = CGRect(origin: .zero, size: natural).applying(transform).standardized
            segments.append((CMTimeRange(start: cursor, duration: length), transform.concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY)), upright.size))
            cursor = cursor + length
        }
        if let soundtrack, let sound = try await soundtrack.loadTracks(withMediaType: .audio).first {
            let length = try await soundtrack.load(.duration)
            var at = CMTime.zero
            while at < cursor, length.seconds > 0.1 {
                let piece = CMTimeMinimum(length, cursor - at)
                try audio.insertTimeRange(CMTimeRange(start: .zero, duration: piece), of: sound, at: at)
                at = at + piece
            }
            hasAudio = true
        }
        if !hasAudio { composition.removeTrack(audio) }
        let first = segments[0].upright
        let render = outputSize(upright: first, edits: VideoEdits(), maxSide: maxSide)
        let instructions = segments.map { segment -> AVVideoCompositionInstruction in
            let scale = min(render.width / max(1, segment.upright.width), render.height / max(1, segment.upright.height))
            let fitted = segment.transform.concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: (render.width - segment.upright.width * scale) / 2, y: (render.height - segment.upright.height * scale) / 2))
            var layer = AVVideoCompositionLayerInstruction.Configuration(trackID: video.trackID)
            layer.setTransform(fitted, at: segment.range.start)
            return AVVideoCompositionInstruction(configuration: .init(backgroundColor: CGColor(gray: 0, alpha: 1), layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)], timeRange: segment.range))
        }
        let configuration = AVVideoComposition.Configuration(frameDuration: CMTime(value: 1, timescale: 30), instructions: instructions, renderSize: render)
        return (composition, AVVideoComposition(configuration: configuration))
    }
}

enum ClipPreset: String, CaseIterable, Identifiable {
    case hd = "1080p · H.264", uhd = "4K · HEVC", hevc = "Best quality · HEVC (keeps HDR)", prores = "ProRes 422", audio = "Audio only · M4A"
    var id: String { rawValue }
    var preset: String {
        switch self {
        case .hd: return AVAssetExportPreset1920x1080
        case .uhd: return AVAssetExportPresetHEVC3840x2160
        case .hevc: return AVAssetExportPresetHEVCHighestQuality
        case .prores: return AVAssetExportPresetAppleProRes422LPCM
        case .audio: return AVAssetExportPresetAppleM4A
        }
    }
    var fileType: AVFileType { self == .prores ? .mov : (self == .audio ? .m4a : .mp4) }
    var ext: String { self == .prores ? "mov" : (self == .audio ? "m4a" : "mp4") }
    var maxSide: Double { self == .hd ? 1920 : 3840 }
    var note: String? { self == .prores ? "ProRes files are very large: about 1 GB per minute of 4K." : nil }
}

@MainActor final class ClipProject: ObservableObject {
    struct Clip: Identifiable {
        let id = UUID()
        let entry: ExplorerEntry
        let asset: AVURLAsset
        let duration: Double
        var start: Double
        var end: Double
        var speed = 1.0
        var muted = false
        var thumbnails: [UIImage] = []
        var length: Double { (end - start) / speed }
    }
    @Published var clips: [Clip] = []
    @Published private(set) var soundtrack: (entry: ExplorerEntry, asset: AVURLAsset)?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var building = false
    @Published private(set) var playing = false
    @Published var problem: String?
    @Published var presets: [ClipPreset] = []
    let clock = PlaybackClock()
    let privateLibrary: Bool
    private weak var model: AppModel?
    private var readers: [CryptoReader] = []
    private var loaders: [EncryptedAssetLoader] = []
    private var rebuild: Task<Void, Never>?
    private var observer: Any?
    private var stopped = false
    var total: Double { clips.reduce(0) { $0 + $1.length } }

    init(model: AppModel, privateLibrary: Bool) { self.model = model; self.privateLibrary = privateLibrary }

    func add(_ entry: ExplorerEntry) async {
        guard let model, entry.kind == .video, (entry.vaultID != nil) == privateLibrary, clips.count < 100, !stopped else { return }
        do {
            let file = try await model.open(entry)
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url) }
            else if let reader = file.reader { let loader = EncryptedAssetLoader(reader: reader, name: entry.name); loaders.append(loader); readers.append(reader); asset = loader.asset }
            else { return }
            guard try await asset.load(.isPlayable), !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
                throw FMError.unsupported("“\(entry.name)” uses a format Apple's editor cannot cut. Play it with VLC instead.")
            }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0.1, !stopped else { return }
            var clip = Clip(entry: entry, asset: asset, duration: duration, start: 0, end: duration)
            clips.append(clip); schedule()
            clip.thumbnails = await Self.thumbnails(asset, duration: duration)
            if let index = clips.firstIndex(where: { $0.id == clip.id }) { clips[index].thumbnails = clip.thumbnails }
            if presets.isEmpty { await refreshPresets() }
        } catch { problem = error.localizedDescription }
    }

    func setSoundtrack(_ entry: ExplorerEntry?) async {
        guard let model else { return }
        guard let entry else { soundtrack = nil; schedule(); return }
        do {
            let file = try await model.open(entry)
            let asset: AVURLAsset
            if let url = file.url { asset = AVURLAsset(url: url) }
            else if let reader = file.reader { let loader = EncryptedAssetLoader(reader: reader, name: entry.name); loaders.append(loader); readers.append(reader); asset = loader.asset }
            else { return }
            soundtrack = (entry, asset); schedule()
        } catch { problem = error.localizedDescription }
    }

    /// Splits the clip under the playhead into two at the playhead.
    func splitAtPlayhead() {
        var offset = 0.0
        for (index, clip) in clips.enumerated() {
            if clock.seconds < offset + clip.length || index == clips.count - 1 {
                let at = clip.start + (clock.seconds - offset) * clip.speed
                guard at - clip.start >= 0.1, clip.end - at >= 0.1 else { return }
                var second = Clip(entry: clip.entry, asset: clip.asset, duration: clip.duration, start: at, end: clip.end)
                second.speed = clip.speed; second.muted = clip.muted; second.thumbnails = clip.thumbnails
                clips[index].end = at
                clips.insert(second, at: index + 1); schedule(); return
            }
            offset += clip.length
        }
    }

    func schedule() {
        rebuild?.cancel()
        guard !clips.isEmpty else { player?.replaceCurrentItem(with: nil); return }
        building = true
        let specs = clips.map { ClipSpec(asset: $0.asset, start: $0.start, end: $0.end, speed: $0.speed, muted: $0.muted) }
        let music = soundtrack?.asset
        rebuild = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled, !self.stopped else { return }
            do {
                let (composition, video) = try await VideoRendering.sequence(specs, soundtrack: music, maxSide: 1280)
                try Task.checkCancellation()
                let item = AVPlayerItem(asset: composition); item.videoComposition = video; item.audioTimePitchAlgorithm = .spectral
                let keep = self.clock.seconds
                if let player = self.player { player.replaceCurrentItem(with: item) } else { let player = AVPlayer(playerItem: item); self.player = player; self.observe(player) }
                await self.player?.seek(to: CMTime(seconds: min(keep, self.total), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                self.problem = nil
            } catch is CancellationError {} catch { self.problem = error.localizedDescription }
            if !Task.isCancelled { self.building = false }
        }
    }

    private func observe(_ player: AVPlayer) {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, time.seconds.isFinite else { return }
                self.clock.seconds = time.seconds
                if self.playing, time.seconds >= self.total - 0.05 { self.playing = false; player.pause() }
            }
        }
    }

    func toggle() {
        guard let player else { return }
        if playing { player.pause(); playing = false }
        else { if clock.seconds >= total - 0.05 { seek(0) }; player.play(); playing = true }
    }
    func seek(_ time: Double) {
        clock.seconds = min(total, max(0, time))
        player?.seek(to: CMTime(seconds: clock.seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func refreshPresets() async {
        guard let first = clips.first else { return }
        var available: [ClipPreset] = []
        for preset in ClipPreset.allCases where await AVAssetExportSession.compatibility(ofExportPreset: preset.preset, with: first.asset, outputFileType: preset.fileType) {
            available.append(preset)
        }
        presets = available
    }

    /// Renders the edit into a protected temporary file the caller publishes and removes.
    func export(_ preset: ClipPreset, to url: URL) async throws {
        let specs = clips.map { ClipSpec(asset: $0.asset, start: $0.start, end: $0.end, speed: $0.speed, muted: $0.muted) }
        let (composition, video) = try await VideoRendering.sequence(specs, soundtrack: soundtrack?.asset, maxSide: preset.maxSide)
        if preset == .audio, composition.tracks(withMediaType: .audio).isEmpty { throw FMError.unsupported("Every clip is muted. Turn on a clip's sound or add a soundtrack to export audio.") }
        guard let session = AVAssetExportSession(asset: composition, presetName: preset.preset) else { throw FMError.unsupported("This export format is not available on this iPad.") }
        if preset != .audio { session.videoComposition = video }
        session.metadata = []; session.shouldOptimizeForNetworkUse = preset != .prores
        try await session.export(to: url, as: preset.fileType)
    }

    func stop() {
        stopped = true; rebuild?.cancel()
        if let observer, let player { player.removeTimeObserver(observer) }
        observer = nil; player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        loaders = []
        for reader in readers { reader.revoke(); if let model { Task { await model.vault.release(reader) } } }
        readers = []; clips = []; soundtrack = nil
    }

    private static func thumbnails(_ asset: AVURLAsset, duration: Double) async -> [UIImage] {
        let generator = AVAssetImageGenerator(asset: asset); generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 160, height: 160)
        var images: [UIImage] = []
        for index in 0..<6 {
            if let image = try? await generator.image(at: CMTime(seconds: duration * (Double(index) + 0.5) / 6, preferredTimescale: 600)).image { images.append(UIImage(cgImage: image)) }
        }
        return images
    }
}

/// Several clips of the same library joined into one new video.
struct ClipEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var project: ClipProject
    let first: ExplorerEntry
    @State private var choosing = false
    @State private var choosingMusic = false
    @State private var exporting: ClipPreset?
    @State private var exportJob: FileJob?
    @State private var result: String?

    init(model: AppModel, first: ExplorerEntry) {
        self.first = first
        _project = StateObject(wrappedValue: ClipProject(model: model, privateLibrary: first.vaultID != nil))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ZStack {
                        Color.black
                        if let player = project.player { PlayerSurface(player: player) }
                        if project.building { ProgressView().tint(.white) }
                    }.frame(height: 260).clipShape(RoundedRectangle(cornerRadius: 14)).listRowInsets(EdgeInsets())
                    ClipTransport(project: project, clock: project.clock)
                    if let problem = project.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                }
                Section {
                    ForEach($project.clips) { $clip in ClipRow(clip: $clip) { project.schedule() } }
                        .onMove { project.clips.move(fromOffsets: $0, toOffset: $1); project.schedule() }
                        .onDelete { project.clips.remove(atOffsets: $0); project.schedule() }
                    Button("Add Clip", systemImage: "plus") { choosing = true }.disabled(project.clips.count >= 100)
                } header: { Text("Clips · \(project.clips.count) · " + PlayerTime.text(project.total)) } footer: {
                    Text("Drag to reorder. Every clip is fitted into the first clip's frame. Nothing changes the originals: export saves a new file beside the first clip.")
                }
                Section("Sound") {
                    Button { choosingMusic = true } label: { LabeledContent("Soundtrack", value: project.soundtrack?.entry.name ?? "Clips' own sound") }
                    if project.soundtrack != nil { Button("Use the clips' own sound", role: .destructive) { Task { await project.setSoundtrack(nil) } } }
                }
                Section("Export") {
                    ForEach(project.presets) { preset in
                        Button { export(preset) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label(preset.rawValue, systemImage: preset == .audio ? "waveform" : "film")
                                if let note = preset.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                            }
                        }.disabled(exporting != nil || project.clips.isEmpty || project.building)
                    }
                    if exporting != nil { HStack { ProgressView(); Text("Exporting…"); Spacer(); Button("Cancel") { exportJob?.cancel() } } }
                }
            }
            .navigationTitle("Combine Clips").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
            .sheet(isPresented: $choosing) { ClipPicker(kind: .video) { entry in Task { await project.add(entry) } } }
            .sheet(isPresented: $choosingMusic) { ClipPicker(kind: .audio) { entry in Task { await project.setSoundtrack(entry) } } }
            .alert("Combine Clips", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) { Button("OK") { result = nil } } message: { Text(result ?? "") }
        }
        .task { await project.add(first) }
        .onDisappear { project.stop() }
    }

    private func export(_ preset: ClipPreset) {
        guard let source = project.clips.first?.entry else { return }
        exporting = preset
        exportJob = model.run("Combining clips", symbol: "film.stack", onError: { result = $0.localizedDescription; exporting = nil }) {
            defer { exporting = nil }
            let directory = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: directory) }
            let pending = directory.appendingPathComponent("Output." + preset.ext)
            try await project.export(preset, to: pending)
            let stem = String((source.name as NSString).deletingPathExtension.prefix(160))
            try await model.saveGeneratedFile(pending, name: (stem.isEmpty ? "Clips" : stem) + "-combined." + preset.ext, source: source)
            result = "Saved a new file beside “\(source.name)”."
        }
    }
}

private struct ClipTransport: View {
    @ObservedObject var project: ClipProject
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        HStack(spacing: 12) {
            Button(action: project.toggle) { Image(systemName: project.playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44) }.buttonStyle(.plain).foregroundStyle(Design.accent)
                .accessibilityLabel(project.playing ? "Pause" : "Play")
            PrecisionTimeline(seconds: clock.seconds, duration: project.total, began: { if project.playing { project.toggle() } }, changed: { time, _ in project.seek(time) }, ended: {}).frame(height: 40)
            Text(PlayerTime.text(clock.seconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button("Split", systemImage: "scissors", action: project.splitAtPlayhead).buttonStyle(.bordered).disabled(project.clips.isEmpty)
        }
    }
}

private struct ClipRow: View {
    @Binding var clip: ClipProject.Clip
    let changed: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                ForEach(Array(clip.thumbnails.enumerated()), id: \.offset) { _, image in Image(uiImage: image).resizable().scaledToFill().frame(width: 52, height: 34).clipped() }
            }.clipShape(RoundedRectangle(cornerRadius: 6)).frame(height: 34)
            HStack { Text(clip.entry.name).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer(); Text(PlayerTime.text(clip.length)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            HStack { Text("In").font(.caption); Slider(value: $clip.start, in: 0...max(0.01, clip.end - 0.1)) { _ in changed() } }
            HStack { Text("Out").font(.caption); Slider(value: $clip.end, in: min(clip.duration, clip.start + 0.1)...max(0.11, clip.duration)) { _ in changed() } }
            HStack {
                Picker("Speed", selection: $clip.speed) { ForEach([0.25, 0.5, 1, 1.5, 2], id: \.self) { Text("\($0.formatted())×").tag($0) } }.pickerStyle(.segmented)
                Toggle("Mute", isOn: $clip.muted).fixedSize()
            }
            .onChange(of: clip.speed) { _, _ in changed() }
            .onChange(of: clip.muted) { _, _ in changed() }
        }.padding(.vertical, 4)
    }
}

/// Videos (or audio) of the open library to add to a multi-clip edit.
private struct ClipPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let kind: FileKind
    let chosen: (ExplorerEntry) -> Void
    @State private var items: [ExplorerEntry] = []
    @State private var query = ""
    var body: some View {
        NavigationStack {
            List(items.filter { query.isEmpty || $0.name.localizedStandardContains(query) }) { item in
                Button { chosen(item); dismiss() } label: { Label(item.name, systemImage: item.kind.symbol) }
            }
            .searchable(text: $query).navigationTitle(kind == .video ? "Add Clip" : "Choose Soundtrack").toolbar { Button("Cancel") { dismiss() } }
            .task { items = ((try? await model.mediaLibrary()) ?? []).map(\.entry).filter { $0.kind == kind } }
        }
    }
}
