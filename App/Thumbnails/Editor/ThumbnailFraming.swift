import SwiftUI
import UIKit
import AVFoundation
import Combine
import FileManagerCore

/// An editor can modify the source file or choose artwork for an independent
/// owner. Even an unchanged/default frame must bind a newly selected cover.
enum ThumbnailEdit {
    static func unchanged(_ first: ThumbnailChoice?, _ second: ThumbnailChoice?) -> Bool {
        switch (first, second) {
        case (nil, nil): return true
        case let (.some(a), .some(b)): return a.samePresentation(as: b)
        default: return false
        }
    }

    static func crop(_ placement: CropPlacement, previous: ThumbnailCrop?, aspect: Double, matte: ThumbnailCrop.Matte = .adaptive) -> ThumbnailCrop? {
        let position = placement.clamped(aspect: aspect)
        // A round-trip through the editor's geometry can differ by a few ULPs;
        // opening and saving without moving must preserve the original bytes.
        if position == CropPlacement(crop: previous, aspect: aspect), previous?.padded != true || previous?.matte == matte { return previous }
        guard position != CropPlacement() else { return nil }
        return position.crop(aspect: aspect, matte: position.zoom < 1 ? matte : .adaptive)
    }

    static func commit(_ proposed: ThumbnailChoice?, previous: ThumbnailChoice?,
                       owner: ((ThumbnailChoice?) -> Void)?, write: (ThumbnailChoice?) -> Void) {
        let same = unchanged(proposed, previous)
        if let owner { owner(same ? previous : proposed) }
        else if !same { write(proposed) }
    }
}

/// What the thumbnail editor has open and what was chosen in it: a moment or a stretch of a video, and the square
/// taken from the picture. The video is the player itself (`LiveVideo`), so public, private and VLC-only files
/// behave alike; the frame it rests on is the frame saved.
@MainActor @Observable final class ThumbnailFraming {
    enum Kind: String, CaseIterable { case automatic, still, live }
    enum Phase: Equatable { case opening, ready, failed(String) }

    private(set) var phase = Phase.opening { didSet { review() } }
    let moving: Bool
    /// The photo, when it is one.
    private(set) var photo: CGImage?
    private(set) var video: LiveVideo?
    private(set) var aspect = 1.0
    private(set) var duration = 0.0
    private(set) var frameRate = 30.0

    private(set) var kind = Kind.automatic { didSet { review() } }
    private(set) var still = 0.0 { didSet { review() } }
    private(set) var span = TrimSpan(start: 0, end: 0, duration: 0) { didSet { review() } }
    var count = 5 { didSet { review() } }
    /// Direction and speed of a live one. The frames do not depend on it.
    var motion = LiveMotion() { didSet { review() } }
    var placement = CropPlacement() {
        didSet {
            if kind == .automatic, oldValue != placement, phase == .ready, moving { kind = .still }
            review()
        }
    }
    var matte = ThumbnailCrop.Matte.adaptive { didSet { review() } }
    /// Something else would be saved than there was; and it can be. Kept, so that the panel around the picture is
    /// drawn again when they change and not with every move of a finger.
    private(set) var changed = false
    private(set) var canSave = false

    /// The single frames instead of the video.
    private(set) var showsFrames = false
    /// Frames of `moments`, in their order, as they are read.
    private(set) var shots: [CGImage?] = []
    private(set) var shotTimes: [Double] = []
    var shown = 0
    /// The frame on screen in full detail; the ones in the row are small.
    private(set) var large: (time: Double, image: CGImage)?
    private(set) var edges: ThumbnailEdges?
    /// The tile as it will look.
    private(set) var tile: FrameSet?

    /// Frames under the strips, and the part of a long video the fine strip covers.
    private(set) var film: [UIImage?] = []
    private(set) var closeFilm: [UIImage?] = []
    private(set) var window = 0.0...0.0
    let windowClock = PlaybackClock()
    /// Where a finger is now.
    private(set) var finger: Double? { didSet { review() } }

    let original: ThumbnailChoice?
    @ObservationIgnored private var file: OpenFile?
    @ObservationIgnored private var watching: Set<AnyCancellable> = []
    @ObservationIgnored private var move = UUID()
    @ObservationIgnored private var closed = false

    init(_ original: ThumbnailChoice?, video: Bool) { self.original = original; moving = video }

    // MARK: Opening

    func open(_ entry: ExplorerEntry, model: AppModel) async {
        guard file == nil, !closed else { return }
        let session = model.presentationID
        do {
            let opened = try await model.open(entry)
            guard !closed, !Task.isCancelled, session == model.presentationID else { Self.release(opened, model); return }
            file = opened
            if moving { try await openVideo(opened, model: model) } else { try await openPhoto(opened) }
        } catch is CancellationError {} catch { if !closed, session == model.presentationID { phase = .failed(FileJob.message(error)) } }
    }
    private func openPhoto(_ file: OpenFile) async throws {
        guard let image = await ThumbnailWorker.shared.image(file: file, dimension: 2048)?.cgImage else { throw FMError.unsupported("This picture can’t be read.") }
        guard !closed else { throw CancellationError() }
        aspect = Double(image.width) / Double(max(1, image.height))
        placement = CropPlacement(crop: original?.crop, aspect: aspect); matte = original?.crop?.matte ?? .adaptive
        photo = image; shots = [image]; shotTimes = [0]; edges = ThumbnailEdges(image)
        phase = .ready
    }
    private func openVideo(_ file: OpenFile, model: AppModel) async throws {
        let choice = original, range = choice.flatMap { $0.mode == .live && $0.end > $0.start ? $0.start...$0.end : nil }
        let live = LiveVideo(file: file, vault: model.vault, at: choice?.start ?? 0, range: range)
        video = live
        live.playback.$videoSize.removeDuplicates().sink { [weak self] size in self?.sized(size) }.store(in: &watching)
        await live.open()
        // Its length, and then its first picture: VLC knows the size only once it draws.
        for await (ready, error) in live.$ready.combineLatest(live.$error).values {
            guard !closed, !Task.isCancelled else { throw CancellationError() }
            if let error, !ready { throw FMError.unsupported(error) }
            if ready { break }
        }
        let deadline = Date().addingTimeInterval(4)
        while live.playback.videoSize.width <= 0, Date() < deadline { try await Task.sleep(for: .milliseconds(30)); if closed { throw CancellationError() } }
        duration = live.duration; frameRate = live.frameRate
        switch choice?.mode { case .still?: kind = .still; case .live?: kind = .live; case nil: kind = .automatic }
        still = choice.map { ThumbnailPlan.stillTime($0.start, duration: duration) } ?? automatic
        var part = LiveFramePlan.segment(start: still, end: still + 4, duration: duration)
        if let choice, choice.mode == .live { part = LiveFramePlan.segment(start: choice.start, end: choice.end, duration: duration); count = choice.frames; motion = choice.motion }
        span = TrimSpan(start: part.start, end: part.end, duration: duration)
        placement = CropPlacement(crop: choice?.crop, aspect: aspect); matte = choice?.crop?.matte ?? .adaptive
        settleWindow()
        live.clock.$seconds.sink { [weak self] seconds in self.map { $0.windowClock.seconds = seconds - $0.window.lowerBound } }.store(in: &watching)
        phase = .ready
        if choice == nil { live.drag(to: automatic); _ = await live.release(resume: true) }
    }
    private func sized(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let next = Double(size.width / size.height)
        if next != aspect { aspect = next; if phase == .ready { placement = placement.clamped(aspect: next) } }
    }
    func close(_ model: AppModel) {
        guard !closed else { return }
        closed = true; watching.removeAll(); video?.close()
        if let file { Self.release(file, model) }
        file = nil; shots = []; film = []; closeFilm = []; tile = nil; large = nil
    }
    private static func release(_ file: OpenFile, _ model: AppModel) {
        if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } }
    }

    // MARK: The moment

    var automatic: Double { ThumbnailPlan.defaultStillTime(duration: duration) }
    /// The moment marked on the strip of the whole video.
    var moment: Double { finger ?? (kind == .live ? span.start : kind == .still ? still : automatic) }
    var long: Bool { duration > 90 }
    /// The stretch relative to the fine strip.
    var windowSpan: TrimSpan { TrimSpan(start: span.start - window.lowerBound, end: span.end - window.lowerBound, duration: window.upperBound - window.lowerBound) }

    func choose(_ next: Kind) {
        guard next != kind else { return }
        // Before the kind: a crop made while it is Automatic would turn it into Still.
        if next == .automatic { placement = CropPlacement(); still = automatic }
        kind = next
        guard next != .live else {
            if !(span.start...span.end).contains(still) { slide(to: still) }
            settleWindow()
            if !showsFrames { replay() }
            return
        }
        video?.setRange(nil)
        rest(at: moment)
    }
    /// The finger on the strip of the whole video.
    func drag(to seconds: Double, ended: Bool) {
        guard phase == .ready, let video else { return }
        if kind == .automatic { kind = .still }
        if !ended {
            // Frame by frame every picture has to be the very one; over a longer way one close by will do.
            let exact = finger.map { abs($0 - seconds) < 3 / frameRate } ?? false
            finger = seconds; move = UUID()
            if kind == .live { slide(to: seconds) } else { still = seconds }
            video.drag(to: seconds, exact: exact)
            return
        }
        finger = nil
        if kind == .live { slide(to: seconds); settleWindow(); replay() } else { rest(at: nil) }
    }
    /// An end of the stretch, or the playhead between them, on the fine strip.
    func trim(_ next: TrimSpan, ended: Bool) {
        span = TrimSpan(start: next.start + window.lowerBound, end: next.end + window.lowerBound, duration: duration)
    }
    func show(inWindow seconds: Double, ended: Bool) {
        guard let video else { return }
        move = UUID()
        if ended { settleWindow(); replay() } else { finger = nil; video.drag(to: seconds + window.lowerBound, exact: true) }
    }
    /// An end moved by a button: the video shows it for a moment, then the stretch plays again.
    func set(_ next: TrimSpan, shown: Double) {
        span = next; settleWindow()
        let token = UUID(); move = token
        Task {
            await video?.show(shown)
            try? await Task.sleep(for: .seconds(1))
            if token == move { replay() }
        }
    }
    func step(_ frames: Int) {
        if kind == .automatic { kind = .still }
        if showsFrames { shown = min(max(0, shown + frames), max(0, shotTimes.count - 1)); if kind == .still, shotTimes.indices.contains(shown) { still = shotTimes[shown] }; return }
        let token = UUID(); move = token
        Task {
            guard let at = await video?.step(frames), token == move, !closed else { return }
            if kind == .live { slide(to: at); settleWindow() } else { still = at }
        }
    }
    func toggle() {
        guard let video else { return }
        if video.playing { rest(at: nil) } else if kind == .live { replay() } else { move = UUID(); video.play() }
    }
    private func slide(to start: Double) { span = span.moved(by: start - span.start) }
    /// The exact picture, and in Still the moment it belongs to is the one chosen.
    private func rest(at seconds: Double?) {
        let token = UUID(); move = token
        Task {
            guard let video else { return }
            let at: Double
            if let seconds { at = await video.show(seconds) } else { at = await video.release() }
            if token == move, !closed, kind == .still, seconds == nil { still = at }
        }
    }
    /// The stretch from its beginning, over and over.
    private func replay() {
        let token = UUID(); move = token
        Task {
            guard let video else { return }
            _ = await video.release()
            guard token == move, !closed else { return }
            video.setRange(span.start...max(span.start + LiveFramePlan.minimumLength, span.end))
            _ = await video.show(span.start)
            if token == move, !closed, !showsFrames { video.play() }
        }
    }
    func pause() { video?.pause() }

    // MARK: Frames

    func toggleFrames() {
        showsFrames.toggle()
        if showsFrames { move = UUID(); video?.pause(); return }
        if kind == .live { replay() } else { video?.setRange(nil); rest(at: moment) }
    }
    func pick(_ index: Int) {
        guard shotTimes.indices.contains(index) else { return }
        shown = index
        if kind != .live { if kind == .automatic { kind = .still }; still = shotTimes[index] }
    }
    /// The moments whose frames are needed: those a live thumbnail turns through, the one chosen, or with Frames
    /// open those around it.
    var moments: [Double] {
        guard phase == .ready, moving, finger == nil else { return [] }
        if kind == .live { return LiveFramePlan.times(start: span.start, end: span.end, count: count, duration: duration) }
        let at = kind == .still ? still : automatic
        guard showsFrames else { return [at] }
        // Picking one of them does not move the row under the finger.
        if shotTimes.count > 1, shotTimes.contains(at) { return shotTimes }
        let middle = FrameMath.frame(at: at, fps: frameRate), last = FrameMath.count(duration: duration, fps: frameRate) - 1
        return (max(0, middle - 12)...min(max(0, last), middle + 12)).map { $0 == middle ? at : FrameMath.time(ofFrame: $0, fps: frameRate, duration: duration) }
    }
    func loadShots(_ times: [Double]) async {
        guard let video, !times.isEmpty, times != shotTimes || shots.contains(where: { $0 == nil }) else { return }
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        let place = kind == .live ? min(shown, times.count - 1) : times.firstIndex(of: kind == .still ? still : automatic) ?? 0
        shotTimes = times; shots = Array(repeating: nil, count: times.count); shown = max(0, place)
        // Eight bytes a pixel for HDR: all frames together stay under 24 MB. A wide picture has room for a longer side.
        let shape = min(aspect, 1 / aspect), room = Double(24 * 1_048_576) / (8 * Double(times.count) * (shape.isFinite ? max(0.25, shape) : 1))
        let side = min(1280, floor(sqrt(room)) - 16)
        await video.pictures(at: times, maxSide: side) { index, image in
            guard times == shotTimes, shots.indices.contains(index) else { return }
            shots[index] = image
            if index == shown || edges == nil { edges = ThumbnailEdges(image) }
        }
    }
    var largeTime: Double? { showsFrames && shotTimes.indices.contains(shown) ? shotTimes[shown] : nil }
    func loadLarge() async {
        guard let time = largeTime else { large = nil; return }
        guard large?.time != time, let video else { return }
        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
        guard let image = await video.picture(at: time, maxSide: 1600), !Task.isCancelled, time == largeTime else { return }
        large = (time, image)
    }
    /// The best picture there is of the frame on screen.
    var frameShown: CGImage? {
        if let large, large.time == largeTime { return large.image }
        return shots.indices.contains(shown) ? shots[shown] : nil
    }
    /// What the tile is drawn from; it is drawn again when any of it changed.
    struct TileKey: Equatable { let times: [Double], have: Int, placement: CropPlacement, matte: ThumbnailCrop.Matte, shown: Int? }
    var tileKey: TileKey { TileKey(times: shotTimes, have: shots.count { $0 != nil }, placement: placement, matte: matte, shown: kind == .live ? nil : shown) }
    func drawTile() async {
        do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        let live = kind == .live, frames = live ? shots.compactMap { $0 } : [shots.indices.contains(shown) ? shots[shown] : nil].compactMap { $0 }
        guard !frames.isEmpty, !live || frames.count == shots.count else { return }
        let crop = placement.crop(aspect: aspect, matte: matte), interval = LiveFramePlan.interval(start: span.start, end: span.end, count: max(2, frames.count))
        // As small as the real tile when there are many: hundreds at full size would take sixty megabytes.
        let side = live ? min(224, ThumbnailPlan.liveBucket(pixels: 224, frames: frames.count)) : 224
        let made = try? await BackgroundWork.run { () -> FrameSet in
            var squares: [CGImage] = []
            for frame in frames { try Task.checkCancellation(); if let square = SquareRenderer.render(frame, crop: crop, side: side) { squares.append(square) } }
            return FrameSet(frames: FrameSet.compact(squares, side: side), interval: interval)
        }
        if let made, !made.frames.isEmpty, !Task.isCancelled { tile = made }
    }

    // MARK: Strips

    private func settleWindow() {
        guard long else { window = 0...max(0.001, duration); return }
        let length = min(duration, max(30, span.length * 4)), start = min(max(0, (span.start + span.end - length) / 2), duration - length)
        let next = start...(start + length)
        if next != window { window = next; closeFilm = [] }
    }
    func loadFilm() async {
        guard phase == .ready, let video, film.isEmpty else { return }
        let places = Self.spread(0...duration, 14)
        film = Array(repeating: nil, count: places.count)
        await video.pictures(at: places, maxSide: 160, slack: duration / 40) { index, image in
            if film.indices.contains(index) { film[index] = UIImage(cgImage: image) }
        }
    }
    /// The part of a long video whose frames the fine strip needs.
    var closePart: ClosedRange<Double>? { phase == .ready && kind == .live && long ? window : nil }
    func loadCloseFilm() async {
        guard let part = closePart, let video, closeFilm.isEmpty else { return }
        let places = Self.spread(part, 12), slack: Double = (part.upperBound - part.lowerBound) / 40
        closeFilm = Array(repeating: nil, count: places.count)
        await video.pictures(at: places, maxSide: 160, slack: slack) { index, image in
            if part == window, closeFilm.indices.contains(index) { closeFilm[index] = UIImage(cgImage: image) }
        }
    }
    private static func spread(_ part: ClosedRange<Double>, _ count: Int) -> [Double] {
        let step = (part.upperBound - part.lowerBound) / Double(count)
        return (0..<count).map { index in part.lowerBound + step * (Double(index) + 0.5) }
    }
    /// The nearest frame of the strip, while the video is behind the finger.
    func standIn() -> UIImage? {
        guard let finger, duration > 0, !film.isEmpty else { return nil }
        let index = min(film.count - 1, max(0, Int(finger / duration * Double(film.count))))
        return film[index]
    }

    // MARK: Saving

    /// What Save stores; nil is the automatic thumbnail.
    var choice: ThumbnailChoice? {
        let crop = ThumbnailEdit.crop(placement, previous: original?.crop, aspect: aspect, matte: matte)
        guard moving else { return crop.map { .still(at: 0, crop: $0) } }
        switch kind {
        case .automatic: return nil
        case .still: return .still(at: max(0, still), crop: crop)
        case .live:
            let part = stretch
            // With the same frames as before, those already made stay in use.
            return ThumbnailChoice(mode: .live, start: part.start, end: part.end, frames: count, crop: crop, motion: motion).keepingImages(of: original)
        }
    }
    /// The stretch as it was stored while nobody moved it: fitting it into the video can change the last digit.
    private var stretch: (start: Double, end: Double) {
        if let original, original.mode == .live, abs(original.start - span.start) < 1e-6, abs(original.end - span.end) < 1e-6 { return (original.start, original.end) }
        return (span.start, span.end)
    }
    var tooShort: Bool { moving && duration < LiveFramePlan.minimumLength }
    private func review() {
        guard phase == .ready else { return }
        let next = choice, different = !ThumbnailEdit.unchanged(next, original), good = finger == nil && next?.valid ?? true
        if different != changed { changed = different }
        if good != canSave { canSave = good }
    }
}

extension LiveVideo {
    /// Frames of the file at `times`, one after another as they are decoded, upright. Without `slack` each is the
    /// very frame; with it one close by, which is much faster.
    func pictures(at times: [Double], maxSide: CGFloat, slack: Double = 0, each: (Int, CGImage) -> Void) async {
        guard !playback.usingVLC || playback.applePlayable, let asset = playback.asset else {
            for (index, time) in times.enumerated() {
                guard !Task.isCancelled else { return }
                if let image = await VideoStill.image(of: playback.file, asset: nil, at: time, maxSide: maxSide) { each(index, image) }
            }
            return
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSide, height: maxSide)
        let tolerance = CMTime(seconds: slack, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance; generator.requestedTimeToleranceAfter = tolerance
        for (index, time) in times.enumerated() {
            guard !Task.isCancelled else { return }
            if let image = try? await generator.image(at: CMTime(seconds: max(0, time), preferredTimescale: LoopTimeline.timescale)).image { each(index, image) }
        }
    }
}
