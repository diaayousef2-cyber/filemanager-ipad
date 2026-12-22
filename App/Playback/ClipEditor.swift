import SwiftUI
import AVFoundation
import FileManagerCore

/// The resource loader keeps its own vault reader. A split, duplication, rebuilding preview
/// or export owns the same lease; the last consumer closes the reader, independent of the
/// lifetime of the editor. The vault still invalidates every live reader immediately on lock.
final class ClipSourceLease: Sendable {
    let loader: EncryptedAssetLoader
    private let vault: VaultStore
    init(loader: EncryptedAssetLoader, vault: VaultStore) { self.loader = loader; self.vault = vault }
    deinit {
        let reader = loader.reader, vault = self.vault
        reader.revoke()
        Task { await vault.release(reader) }
    }
}

/// One clip of a Clip Studio project: a range of a source video at a speed.
struct ClipSpec: @unchecked Sendable {
    let asset: AVURLAsset
    let start: Double
    let end: Double
    let speed: Double
    let muted: Bool
}

/// The shape of a Clip Studio result.
enum ClipShape: String, CaseIterable, Codable {
    case first, wide, tall, square, classic
    var title: String {
        switch self { case .first: return "Like the First Clip"; case .wide: return "Wide 16:9"; case .tall: return "Tall 9:16"; case .square: return "Square 1:1"; case .classic: return "Classic 4:3" }
    }
    var aspect: Double? {
        switch self { case .first: return nil; case .wide: return 16.0 / 9; case .tall: return 9.0 / 16; case .square: return 1; case .classic: return 4.0 / 3 }
    }
}

/// How clips are put together: the shape, fit or fill, transitions, fades and the sound mix.
struct ClipStyle: Equatable, Codable {
    var shape = ClipShape.first
    /// Fill the frame (cropping) instead of fitting inside it (with bars).
    var fill = false
    /// Seconds of cross-fade between clips; 0 cuts.
    var transition = 0.0
    var fadeIn = false
    var fadeOut = false
    /// The clips' own sound under a soundtrack (otherwise the soundtrack replaces it).
    var keepClipSound = false
    var clipVolume: Float = 1
    var musicVolume: Float = 1
}

extension VideoRendering {
    struct SequenceResult {
        let composition: AVMutableComposition
        let video: AVVideoComposition
        let mix: AVAudioMix?
        let duration: CMTime
        let fullSize: CGSize
    }

    /// Preview and full export use the same geometry from the first actual track.
    /// Computing the full-size estimate never builds a second composition.
    static func sequenceSize(first: CGSize, shape: ClipShape, maxSide: Double) -> CGSize {
        guard let aspect = shape.aspect else { return outputSize(upright: first, edits: VideoEdits(), maxSide: maxSide) }
        let long = min(maxSide, max(first.width, first.height))
        let size = ExportPlanning.size(width: aspect >= 1 ? long : long * aspect,
                                       height: aspect >= 1 ? long / aspect : long, maxSide: maxSide)
        return CGSize(width: size.width, height: size.height)
    }

    /// Joins clips one after another (each trimmed and re-timed) on two alternating tracks, so
    /// neighbours can cross-fade; every clip is fitted (or cropped) into the chosen shape; an optional
    /// soundtrack loops under the whole edit. Returns the composition, its picture and its sound mix.
    static func sequence(_ clips: [ClipSpec], soundtrack: AVURLAsset?, style: ClipStyle, maxSide: Double) async throws -> SequenceResult {
        guard !clips.isEmpty, clips.count <= 100 else { throw FMError.unsupported("Add between 1 and 100 clips.") }
        let composition = AVMutableComposition()
        func track(_ type: AVMediaType) throws -> AVMutableCompositionTrack {
            guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw FMError.invalidData }
            return track
        }
        let videos = [try track(.video), try track(.video)], sounds = [try track(.audio), try track(.audio)]
        struct Placed { var range: CMTimeRange; var lane: Int; var transform: CGAffineTransform; var upright: CGSize; var fadeIn: CMTime; var sound: Bool }
        var placed: [Placed] = []
        var cursor = CMTime.zero
        var fps = 0.0
        for (index, clip) in clips.enumerated() {
            try Task.checkCancellation()
            guard clip.start.isFinite, clip.end.isFinite, clip.end - clip.start >= 0.05, (0.25...4).contains(clip.speed),
                  let source = try await clip.asset.loadTracks(withMediaType: .video).first else { throw FMError.unsupported("Every clip needs a video track Apple's editor supports.") }
            let range = CMTimeRange(start: CMTime(seconds: clip.start, preferredTimescale: LoopTimeline.timescale), end: CMTime(seconds: clip.end, preferredTimescale: LoopTimeline.timescale))
            let length = clip.speed == 1 ? range.duration : CMTimeMultiplyByFloat64(range.duration, multiplier: 1 / clip.speed)
            // A cross-fade takes at most half of either clip.
            var overlap = CMTime.zero
            if index > 0, style.transition > 0, let previous = placed.last {
                overlap = CMTimeMinimum(CMTime(seconds: style.transition, preferredTimescale: 600), CMTimeMinimum(CMTimeMultiplyByFloat64(previous.range.duration, multiplier: 0.5), CMTimeMultiplyByFloat64(length, multiplier: 0.5)))
            }
            let start = cursor - overlap, lane = index % 2
            guard try await insertWindow(range, of: source, at: start, into: videos[lane]) else {
                throw FMError.unsupported("The selected part of a clip contains no picture.")
            }
            if clip.speed != 1 { videos[lane].scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: length) }
            var sound = false
            if !clip.muted, soundtrack == nil || style.keepClipSound, let audio = try await defaultProgram(clip.asset.loadTracks(withMediaType: .audio)),
               try await insertWindow(range, of: audio, at: start, into: sounds[lane]) {
                if clip.speed != 1 { sounds[lane].scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: length) }
                sound = true
            }
            let natural = try await source.load(.naturalSize), transform = try await source.load(.preferredTransform)
            let sourceRate = Double(try await source.load(.nominalFrameRate))
            // A 12 fps source played at 2× has 24 distinct frames per output second.
            let rate = (sourceRate.isFinite && sourceRate > 0 ? sourceRate : 30) * clip.speed
            fps = max(fps, min(60, rate))
            let upright = CGRect(origin: .zero, size: natural).applying(transform).standardized
            placed.append(Placed(range: CMTimeRange(start: start, duration: length), lane: lane,
                                 transform: transform.concatenating(CGAffineTransform(translationX: -upright.minX, y: -upright.minY)), upright: upright.size, fadeIn: overlap, sound: sound))
            cursor = start + length
        }
        let total = cursor
        var mixes: [AVMutableAudioMixInputParameters] = []
        if let soundtrack {
            guard let music = try await defaultProgram(soundtrack.loadTracks(withMediaType: .audio)) else {
                throw FMError.unsupported("The soundtrack has no readable audio.")
            }
            let available = try await music.load(.timeRange)
            guard available.isValid, available.duration.seconds.isFinite, available.duration.seconds >= 0.1,
                  ceil(total.seconds / available.duration.seconds) <= 16_384 else {
                throw FMError.unsupported("Choose a longer soundtrack for a project of this length.")
            }
            let track = try track(.audio)
            var at = CMTime.zero
            while at < total {
                try Task.checkCancellation()
                let piece = CMTimeMinimum(available.duration, total - at)
                try track.insertTimeRange(CMTimeRange(start: available.start, duration: piece), of: music, at: at)
                at = at + piece
            }
            let mix = AVMutableAudioMixInputParameters(track: track)
            mix.setVolume(style.musicVolume, at: .zero)
            if style.fadeOut { fade(mix, from: style.musicVolume, to: 0, ending: total, seconds: 2) }
            if style.fadeIn { mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: style.musicVolume, timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: min(1.5, total.seconds / 4), preferredTimescale: 600))) }
            mixes.append(mix)
        }
        // The clips' own sound: cross-fades follow the pictures; fades at the ends.
        for lane in 0..<2 where placed.contains(where: { $0.lane == lane && $0.sound }) {
            let mix = AVMutableAudioMixInputParameters(track: sounds[lane])
            mix.setVolume(style.clipVolume, at: .zero)
            for (index, clip) in placed.enumerated() where clip.lane == lane && clip.sound {
                let out = index + 1 < placed.count ? placed[index + 1].fadeIn : .zero
                if clip.fadeIn > .zero { mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: style.clipVolume, timeRange: CMTimeRange(start: clip.range.start, duration: clip.fadeIn)) }
                else if index == 0, style.fadeIn { mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: style.clipVolume, timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: min(0.8, clip.range.duration.seconds / 3), preferredTimescale: 600))) }
                if out > .zero { mix.setVolumeRamp(fromStartVolume: style.clipVolume, toEndVolume: 0, timeRange: CMTimeRange(start: clip.range.end - out, duration: out)) }
                else if index == placed.count - 1, style.fadeOut { fade(mix, from: style.clipVolume, to: 0, ending: clip.range.end, seconds: min(1, clip.range.duration.seconds / 3)) }
            }
            mixes.append(mix)
        }
        for track in videos + sounds where track.segments.isEmpty { composition.removeTrack(track) }

        // The frame: the chosen shape, at most `maxSide` and never larger than the first clip.
        let first = placed[0].upright
        let render = sequenceSize(first: first, shape: style.shape, maxSide: maxSide)
        let fullSize = maxSide == ExportPlanning.maxVideoSide ? render
            : sequenceSize(first: first, shape: style.shape, maxSide: ExportPlanning.maxVideoSide)
        func fitted(_ clip: Placed) -> CGAffineTransform {
            let sx = render.width / max(1, clip.upright.width), sy = render.height / max(1, clip.upright.height)
            let scale = style.fill ? max(sx, sy) : min(sx, sy)
            return clip.transform.concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: (render.width - clip.upright.width * scale) / 2, y: (render.height - clip.upright.height * scale) / 2))
        }
        func layer(_ clip: Placed, at time: CMTime) -> AVMutableVideoCompositionLayerInstruction {
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videos[clip.lane])
            layer.setTransform(fitted(clip), at: time)
            return layer
        }
        var instructions: [AVMutableVideoCompositionInstruction] = []
        func add(_ range: CMTimeRange, _ layers: [AVMutableVideoCompositionLayerInstruction]) {
            guard range.duration > .zero else { return }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = range; instruction.layerInstructions = layers; instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instructions.append(instruction)
        }
        for (index, clip) in placed.enumerated() {
            let out = index + 1 < placed.count ? placed[index + 1].fadeIn : .zero
            let solo = CMTimeRange(start: clip.range.start + clip.fadeIn, end: clip.range.end - out)
            let alone = layer(clip, at: solo.start)
            if index == 0, style.fadeIn {
                alone.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1, timeRange: CMTimeRange(start: solo.start, duration: CMTime(seconds: min(0.8, solo.duration.seconds / 2), preferredTimescale: 600)))
            }
            if index == placed.count - 1, style.fadeOut {
                let length = CMTime(seconds: min(1, solo.duration.seconds / 2), preferredTimescale: 600)
                alone.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: CMTimeRange(start: solo.end - length, duration: length))
            }
            add(solo, [alone])
            if out > .zero {
                // The outgoing clip fades away over the incoming one.
                let range = CMTimeRange(start: clip.range.end - out, duration: out)
                let leaving = layer(clip, at: range.start)
                leaving.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: range)
                add(range, [leaving, layer(placed[index + 1], at: range.start)])
            }
        }
        let video = AVMutableVideoComposition()
        video.renderSize = render
        video.frameDuration = frameDuration(fps)
        video.instructions = instructions
        let audioMix: AVMutableAudioMix? = mixes.isEmpty ? nil : { let mix = AVMutableAudioMix(); mix.inputParameters = mixes; return mix }()
        return SequenceResult(composition: composition, video: video, mix: audioMix, duration: total, fullSize: fullSize)
    }

    private static func fade(_ mix: AVMutableAudioMixInputParameters, from: Float, to: Float, ending: CMTime, seconds: Double) {
        let length = CMTime(seconds: min(ending.seconds, max(0, seconds)), preferredTimescale: LoopTimeline.timescale)
        guard length > .zero else { return }
        mix.setVolumeRamp(fromStartVolume: from, toEndVolume: to, timeRange: CMTimeRange(start: ending - length, duration: length))
    }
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
        var lease: ClipSourceLease? = nil
        var length: Double { (end - start) / speed }
    }
    @Published var clips: [Clip] = []
    @Published private(set) var soundtrack: (entry: ExplorerEntry, asset: AVURLAsset, lease: ClipSourceLease?)?
    @Published var style = ClipStyle() { didSet { if style != oldValue { schedule() } } }
    @Published private(set) var player: AVPlayer?
    @Published private(set) var building = false
    @Published private(set) var playing = false
    @Published var looping = true
    @Published var problem: String?
    /// The result's frame size at full quality and frame rate, for the export estimate.
    @Published private(set) var renderSize = CGSize.zero
    @Published private(set) var frameRate = 30.0
    let clock = PlaybackClock()
    let privateLibrary: Bool
    private weak var model: AppModel?
    /// AVComposition points to source URLs, not the resource-loader delegates.
    private var previewLeases: [ClipSourceLease] = []
    private var rebuild: Task<Void, Never>?
    private var observer: Any?
    private var stopped = false
    private var soundtrackRequest = UUID()
    /// The result's length: clips back to back, less the cross-fades.
    @Published private(set) var total = 0.0

    init(model: AppModel, privateLibrary: Bool) { self.model = model; self.privateLibrary = privateLibrary }

    private struct OpenAsset {
        let session: UUID
        let asset: AVURLAsset
        var lease: ClipSourceLease? = nil
    }
    /// The source realm is fixed by the project, not by whichever library the
    /// browser happens to show behind it (a public folder also opens from a vault).
    func accepts(_ entry: ExplorerEntry, kind: FileKind) -> Bool {
        !stopped && !entry.inTrash && entry.kind == kind && (entry.vaultID != nil) == privateLibrary
    }
    private func asset(for entry: ExplorerEntry, kind: FileKind) async throws -> OpenAsset? {
        guard let model, accepts(entry, kind: kind), !Task.isCancelled else { return nil }
        let session = model.presentationID
        let file = try await model.open(entry)
        guard session == model.presentationID, accepts(entry, kind: kind), !Task.isCancelled else {
            if let reader = file.reader { reader.revoke(); await model.vault.release(reader) }
            return nil
        }
        if let reader = file.reader {
            guard let loader = EncryptedAssetLoader(reader: reader, name: entry.name, sourceID: file.id) else {
                reader.revoke(); await model.vault.release(reader); throw FMError.invalidData
            }
            return OpenAsset(session: session, asset: loader.asset, lease: ClipSourceLease(loader: loader, vault: model.vault))
        }
        return file.url.map { OpenAsset(session: session, asset: AVURLAsset(url: $0)) }
    }

    func add(_ entry: ExplorerEntry) async {
        guard accepts(entry, kind: .video), clips.count < 100 else { return }
        do {
            guard let opened = try await asset(for: entry, kind: .video) else { return }
            let asset = opened.asset
            guard try await asset.load(.isPlayable), !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
                throw FMError.unsupported("“\(entry.name)” uses a format Apple's editor cannot cut. Play it with VLC instead.")
            }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0.1, !stopped, !Task.isCancelled, opened.session == model?.presentationID, clips.count < 100 else { return }
            var clip = Clip(entry: entry, asset: asset, duration: duration, start: 0, end: duration, lease: opened.lease)
            clips.append(clip); schedule()
            clip.thumbnails = await Self.thumbnails(asset, duration: duration)
            if let index = clips.firstIndex(where: { $0.id == clip.id }) { clips[index].thumbnails = clip.thumbnails }
        } catch { if !stopped, !Task.isCancelled { problem = error.localizedDescription } }
    }

    func setSoundtrack(_ entry: ExplorerEntry?) async {
        guard !stopped, entry.map({ accepts($0, kind: .audio) }) ?? true else { return }
        let request = UUID(); soundtrackRequest = request
        guard let entry else { if soundtrack != nil { soundtrack = nil; schedule() }; return }
        do {
            guard let opened = try await asset(for: entry, kind: .audio) else { return }
            guard !(try await opened.asset.loadTracks(withMediaType: .audio)).isEmpty else {
                throw FMError.unsupported("This file has no usable audio track.")
            }
            guard !stopped, !Task.isCancelled, opened.session == model?.presentationID, request == soundtrackRequest else { return }
            soundtrack = (entry, opened.asset, opened.lease); schedule()
        } catch { if !stopped, !Task.isCancelled, request == soundtrackRequest { problem = error.localizedDescription } }
    }

    /// The clip under the playhead and the source time there.
    private func clipAtPlayhead() -> (index: Int, at: Double)? {
        var offset = 0.0
        for (index, clip) in clips.enumerated() {
            let overlap = index > 0 ? min(style.transition, clips[index - 1].length / 2, clip.length / 2) : 0
            offset -= overlap
            if clock.seconds < offset + clip.length || index == clips.count - 1 {
                return (index, min(clip.end, max(clip.start, clip.start + (clock.seconds - offset) * clip.speed)))
            }
            offset += clip.length
        }
        return nil
    }

    /// Splits the clip under the playhead into two at the playhead.
    func splitAtPlayhead() {
        guard clips.count < 100, let found = clipAtPlayhead() else { return }
        let index = found.index, at = found.at
        let clip = clips[index]
        guard at - clip.start >= 0.1, clip.end - at >= 0.1 else { return }
        var second = Clip(entry: clip.entry, asset: clip.asset, duration: clip.duration, start: at, end: clip.end, lease: clip.lease)
        second.speed = clip.speed; second.muted = clip.muted; second.thumbnails = clip.thumbnails
        clips[index].end = at
        clips.insert(second, at: index + 1); schedule()
    }

    /// Sets the clip's In (or Out) to the playhead.
    func trimAtPlayhead(start: Bool) {
        guard let found = clipAtPlayhead() else { return }
        let index = found.index, at = found.at
        if start { clips[index].start = min(at, clips[index].end - 0.1) } else { clips[index].end = max(at, clips[index].start + 0.1) }
        schedule()
    }

    func duplicate(_ id: UUID) {
        guard let index = clips.firstIndex(where: { $0.id == id }), clips.count < 100 else { return }
        let clip = clips[index]
        var copy = Clip(entry: clip.entry, asset: clip.asset, duration: clip.duration, start: clip.start, end: clip.end, lease: clip.lease)
        copy.speed = clip.speed; copy.muted = clip.muted; copy.thumbnails = clip.thumbnails
        clips.insert(copy, at: index + 1); schedule()
    }

    private var specs: [ClipSpec] { clips.map { ClipSpec(asset: $0.asset, start: $0.start, end: $0.end, speed: $0.speed, muted: $0.muted) } }

    private var sourceLeases: [ClipSourceLease] {
        guard privateLibrary else { return [] }
        var seen = Set<ObjectIdentifier>(), result: [ClipSourceLease] = []
        func append(_ lease: ClipSourceLease?) {
            if let lease, seen.insert(ObjectIdentifier(lease)).inserted { result.append(lease) }
        }
        for clip in clips { append(clip.lease) }
        append(soundtrack?.lease)
        return result
    }

    private func clearPreview() {
        if let observer, let player { player.removeTimeObserver(observer) }
        observer = nil; player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        previewLeases = []
        if playing { playing = false }
        if total != 0 { total = 0 }
        if clock.seconds != 0 { clock.seconds = 0 }
        if renderSize != .zero { renderSize = .zero }
        if frameRate != 30 { frameRate = 30 }
    }

    func schedule() {
        rebuild?.cancel(); rebuild = nil
        guard !stopped, !clips.isEmpty else {
            clearPreview(); building = false; problem = nil; return
        }
        building = true
        let specs = self.specs, music = soundtrack?.asset, style = self.style, leases = sourceLeases
        rebuild = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled, !self.stopped else { return }
            defer { if !Task.isCancelled, !self.stopped { self.building = false } }
            do {
                let result = try await VideoRendering.sequence(specs, soundtrack: music, style: style, maxSide: 1280)
                try Task.checkCancellation()
                guard !self.stopped else { return }
                let item = AVPlayerItem(asset: result.composition)
                item.videoComposition = result.video; item.audioMix = result.mix; item.audioTimePitchAlgorithm = .spectral
                let keep = self.clock.seconds
                self.total = result.duration.seconds
                self.renderSize = result.fullSize; self.frameRate = 1 / max(0.001, result.video.frameDuration.seconds)
                let player: AVPlayer
                if let existing = self.player { player = existing; existing.replaceCurrentItem(with: item) }
                else { player = AVPlayer(playerItem: item); self.player = player; self.observe(player) }
                self.previewLeases = leases
                _ = await player.seek(to: CMTime(seconds: min(keep, self.total), preferredTimescale: LoopTimeline.timescale),
                                      toleranceBefore: .zero, toleranceAfter: .zero)
                try Task.checkCancellation()
                guard !self.stopped, player.currentItem === item else { return }
                if self.playing { player.play() }
                self.problem = nil
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, !self.stopped else { return }
                self.clearPreview(); self.problem = error.localizedDescription
            }
        }
    }

    private func observe(_ player: AVPlayer) {
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === player, player.currentItem != nil, time.seconds.isFinite, self.total > 0 else { return }
                self.clock.seconds = time.seconds
                if self.playing, time.seconds >= self.total - 0.05 {
                    if self.looping { self.seek(0); player.play() } else { self.playing = false; player.pause() }
                }
            }
        }
    }

    func toggle() {
        guard !stopped, let player, player.currentItem != nil, total > 0 else { return }
        if playing { player.pause(); playing = false }
        else { if clock.seconds >= total - 0.05 { seek(0) }; player.play(); playing = true }
    }
    func seek(_ time: Double) {
        clock.seconds = min(total, max(0, time))
        player?.seek(to: CMTime(seconds: clock.seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// The export of the whole project with `choice`.
    func job(_ choice: ExportChoice) async throws -> MediaEncoder.Job {
        let side = choice.format == .gif ? choice.gif.maxSide : (choice.video.maxSide ?? ExportPlanning.maxVideoSide)
        guard !stopped else { throw CancellationError() }
        let leases = sourceLeases
        let result = try await VideoRendering.sequence(specs, soundtrack: soundtrack?.asset, style: style, maxSide: side)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let silent = result.mix == nil
        if choice.format == .audio, silent { throw FMError.unsupported("Every clip is muted or contains no sound in the selected range. Turn on a clip's sound or add a soundtrack to export audio.") }
        return MediaEncoder.Job(asset: result.composition, videoComposition: result.video, audioMix: result.mix, format: choice.format, video: choice.video, gif: choice.gif, silent: silent || choice.format == .gif, sourceLeases: leases)
    }

    func stop() {
        stopped = true; rebuild?.cancel(); rebuild = nil
        clearPreview(); building = false
        clips = []; soundtrack = nil
    }

    private static func thumbnails(_ asset: AVURLAsset, duration: Double) async -> [UIImage] {
        let generator = AVAssetImageGenerator(asset: asset); generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 160, height: 160)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600); generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        var images: [UIImage] = []
        for index in 0..<6 {
            if let image = try? await generator.image(at: CMTime(seconds: duration * (Double(index) + 0.5) / 6, preferredTimescale: 600)).image { images.append(UIImage(cgImage: image)) }
        }
        return images
    }
}

/// Clip Studio: joins clips of the same library into a new video, GIF or sound file. Trim, split,
/// speed and mute each clip; cross-fade between them, fade in and out, pick the shape; lay a
/// soundtrack under it; export with the compression you choose.
struct ClipEditorView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var project: ClipProject
    /// The clips it opens with, in order.
    let initial: [ExplorerEntry]
    @State private var choosing = false
    @State private var choosingMusic = false
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var exportJob: FileJob?
    @State private var result: String?
    @State private var choice = ExportChoice.remembered

    init(model: AppModel, clips: [ExplorerEntry]) {
        initial = clips
        _project = StateObject(wrappedValue: ClipProject(model: model, privateLibrary: clips.first?.vaultID != nil))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ZStack {
                        Color.black
                        if let player = project.player { PlayerSurface(player: player) }
                        if project.building { ProgressView().tint(.white) }
                    }.frame(height: 280).clipShape(RoundedRectangle(cornerRadius: Design.Radius.tile, style: .continuous)).listRowInsets(EdgeInsets())
                    ClipTransport(project: project, clock: project.clock)
                    if let problem = project.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                }
                Section {
                    ForEach($project.clips) { $clip in
                        ClipRow(clip: $clip) { project.schedule() }
                            .contextMenu {
                                Button("Duplicate", systemImage: "plus.square.on.square") { project.duplicate(clip.id) }
                                Button("Remove", systemImage: "trash", role: .destructive) { project.clips.removeAll { $0.id == clip.id }; project.schedule() }
                            }
                    }
                    .onMove { project.clips.move(fromOffsets: $0, toOffset: $1); project.schedule() }
                    .onDelete { project.clips.remove(atOffsets: $0); project.schedule() }
                    Button("Add Clip", systemImage: "plus") { choosing = true }.disabled(project.clips.count >= 100)
                } header: { Text("Clips · \(project.clips.count) · " + PlayerTime.text(project.total)) } footer: {
                    Text("Drag to reorder; touch and hold a clip to duplicate it. Nothing changes the originals: export saves a new file beside the first clip.")
                }
                Section("Look") {
                    Picker("Shape", selection: $project.style.shape) { ForEach(ClipShape.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Picker("Clips", selection: $project.style.fill) { Text("Fit (bars)").tag(false); Text("Fill (crop)").tag(true) }.pickerStyle(.segmented)
                    Picker("Between clips", selection: $project.style.transition) {
                        Text("Cut").tag(0.0)
                        ForEach([0.25, 0.5, 1.0, 1.5, 2.0], id: \.self) { Text("Cross-fade " + $0.formatted() + " s").tag($0) }
                    }
                    Toggle("Fade in from black", isOn: $project.style.fadeIn)
                    Toggle("Fade out to black", isOn: $project.style.fadeOut)
                }
                Section("Sound") {
                    Button { choosingMusic = true } label: { LabeledContent("Soundtrack", value: project.soundtrack?.entry.name ?? "None") }
                    if project.soundtrack != nil {
                        Toggle("Keep the clips' sound", isOn: $project.style.keepClipSound)
                        volume("Soundtrack volume", $project.style.musicVolume)
                        Button("Remove the soundtrack", role: .destructive) { Task { await project.setSoundtrack(nil) } }
                    }
                    if project.soundtrack == nil || project.style.keepClipSound { volume("Clips' volume", $project.style.clipVolume) }
                }
                ExportOptionsSection(choice: $choice, duration: project.total, sourceSize: project.renderSize, sourceFPS: project.frameRate,
                                     hasSound: project.soundtrack != nil || project.clips.contains { !$0.muted })
                Section {
                    if exporting {
                        ProgressView(value: progress > 0 ? progress : nil)
                        Button("Cancel export", role: .cancel) { exportJob?.cancel() }
                    } else {
                        Button("Save New \(choice.format.ext.uppercased())", systemImage: "square.and.arrow.down", action: export)
                            .disabled(project.clips.isEmpty || project.building)
                    }
                }
            }
            .appNavigationTitle("Clip Studio").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
            .sheet(isPresented: $choosing) {
                LibraryFilePicker(title: "Add Clips", mode: .init(allowsMultiple: true, folders: false, kinds: [.video]), identifierPrefix: "clips", privateLibrary: project.privateLibrary) { entries in
                    Task { for entry in entries { await project.add(entry) } }
                }
            }
            .sheet(isPresented: $choosingMusic) {
                LibraryFilePicker(title: "Choose Soundtrack", mode: .init(allowsMultiple: false, folders: false, kinds: [.audio]), identifierPrefix: "soundtrack", privateLibrary: project.privateLibrary) { entries in
                    if let entry = entries.first { Task { await project.setSoundtrack(entry) } }
                }
            }
            .alert("Clip Studio", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) { Button("OK") { result = nil } } message: { Text(result ?? "") }
        }
        .task { for entry in initial { await project.add(entry) } }
        .onDisappear { project.stop(); exportJob?.cancel() }
    }

    private func volume(_ title: String, _ value: Binding<Float>) -> some View {
        HStack {
            Text(title)
            Slider(value: value, in: 0...1) { _ in }
            Text(value.wrappedValue.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit().foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }
    }

    private func export() {
        guard let source = project.clips.first?.entry else { return }
        let choice = self.choice, session = model.privateAlbumSession
        exporting = true; progress = 0
        exportJob = model.run("Clip Studio export", symbol: "film.stack", onError: { result = $0.localizedDescription; exporting = false }) {
            defer { exporting = false }
            let directory = try StagingArea.freshURL()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: directory) }
            let pending = directory.appendingPathComponent("Output." + choice.format.ext)
            let job = try await project.job(choice)
            try await MediaEncoder.export(job, to: pending) { fraction in Task { @MainActor in progress = fraction } }
            let size = (try? pending.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
            let stem = MediaOutputName.stem(source.name, fallback: "Clips")
            try await model.saveGeneratedFile(pending, name: stem + (choice.format == .gif ? "-clips." : "-combined.") + choice.format.ext, source: source, session: session)
            result = "Saved a new \(choice.format.ext.uppercased())" + (size.map { " (\($0))" } ?? "") + " beside “\(source.name)”."
        }
    }
}

private struct ClipTransport: View {
    @ObservedObject var project: ClipProject
    @ObservedObject var clock: PlaybackClock
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button(action: project.toggle) { Image(systemName: project.playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44) }.buttonStyle(.plain).foregroundStyle(Design.accent)
                    .accessibilityLabel(project.playing ? "Pause" : "Play")
                PrecisionTimeline(seconds: clock.seconds, duration: project.total, began: { if project.playing { project.toggle() } }, changed: { time, _ in project.seek(time) }, ended: {}).frame(height: 40)
                Text(PlayerTime.text(clock.seconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack {
                Button("In", systemImage: "arrow.right.to.line") { project.trimAtPlayhead(start: true) }.disabled(project.clips.isEmpty)
                Button("Split", systemImage: "scissors", action: project.splitAtPlayhead).disabled(project.clips.isEmpty)
                Button("Out", systemImage: "arrow.left.to.line") { project.trimAtPlayhead(start: false) }.disabled(project.clips.isEmpty)
                Spacer()
                Toggle(isOn: $project.looping) { Label("Loop preview", systemImage: "repeat") }.toggleStyle(.button)
            }
            .buttonStyle(.bordered).font(.subheadline)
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
            HStack { Text("In").font(.caption).frame(width: 28, alignment: .leading); Slider(value: $clip.start, in: 0...max(0.01, clip.end - 0.1)) { editing in if !editing { changed() } }; Text(PlayerTime.text(clip.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            HStack { Text("Out").font(.caption).frame(width: 28, alignment: .leading); Slider(value: $clip.end, in: min(clip.duration, clip.start + 0.1)...max(0.11, clip.duration)) { editing in if !editing { changed() } }; Text(PlayerTime.text(clip.end)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            HStack {
                Picker("Speed", selection: $clip.speed) { ForEach([0.25, 0.5, 1, 1.5, 2, 3, 4], id: \.self) { Text("\($0.formatted())×").tag($0) } }.pickerStyle(.segmented)
                Toggle("Mute", isOn: $clip.muted).fixedSize()
            }
            .onChange(of: clip.speed) { _, _ in changed() }
            .onChange(of: clip.muted) { _, _ in changed() }
        }.padding(.vertical, 4)
    }
}
