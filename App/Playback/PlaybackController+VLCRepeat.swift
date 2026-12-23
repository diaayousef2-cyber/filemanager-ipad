import AVFoundation
import VLCKit
import FileManagerCore

/// Short clips that repeat on VLC: the whole clip in memory, repeated as one long file, so there is
/// one decoder and one timeline and no turn to get right (`RepeatMovie`).
extension PlaybackController {
    var continuousRepeat: Bool { vlc.map { input(of: $0).period != nil } ?? false }
    /// For diagnostics and regression tests: accepted absolute time, never
    /// an unvalidated VLC watch-time interpolation.
    var confirmedContinuousTime: Double? { continuousRepeat ? continuousReport?.seconds : nil }

    /// Containers this can repeat; what the file really is decides once it is read.
    private static let repeatable: Set<String> = ["mp4", "m4v", "mov", "qt", "3gp", "webm", "mkv"]
    private var canRepeatInMemory: Bool {
        !streamed && file.entry.kind == .video && file.entry.size <= Int64(RepeatMovie.byteLimit) && seamlessWanted &&
            Self.repeatable.contains((file.entry.name as NSString).pathExtension.lowercased())
    }

    /// A clip short enough for one timeline that will repeat itself as a whole.
    func repeatsShort(_ asset: AVURLAsset) async -> Bool {
        guard file.entry.kind == .video, !streamed, loop?.complete != true, loopsItself(),
              let length = try? await asset.load(.duration).seconds else { return false }
        return length.isFinite && length > 0 && length <= RepeatMovie.longest
    }

    func clearRepeatMovie() {
        repeated.build?.cancel()
        repeated = RepeatSource(generation: repeated.generation &+ 1)
        continuousReport = nil; continuousSeek = nil
    }

    func configureShortClock(_ player: VLCMediaPlayer) {
        // The interpolation timer's interval takes effect on play(), not on
        // assignment. The source watch defaults to 500ms, a quarter of a 2s clip.
        player.timeChangeUpdateInterval = 0.05
        if player.minimalTimePeriod != 100_000 { player.minimalTimePeriod = 100_000 }
    }

    nonisolated private static func buildRepeatMovie(_ source: OpenFile, asset: AVURLAsset?, length: Double, silent: Bool) async -> RepeatMovie? {
        guard !Task.isCancelled, let bytes = try? source.data(limit: RepeatMovie.byteLimit), !Task.isCancelled else { return nil }
        // No sound, sound exactly as long as the picture, or WebM/MKV.
        if let exact = try? RepeatMovie.make(bytes, expectedDuration: length) { return exact }
        guard !Task.isCancelled else { return nil }
        // Encoder priming/padding must not replay at every turn. Decode just
        // this one short audio pass; VLC still decodes the original video and
        // plays both tracks from one continuous input, without a per-pass seek.
        if let asset, let pcm = try? await ShortLoopAudio.read(asset: asset, length: length), !Task.isCancelled,
           let movie = try? RepeatMovie.make(bytes, expectedDuration: length, replacingAudio: pcm) { return movie }
        return silent && !Task.isCancelled ? try? RepeatMovie.make(bytes, expectedDuration: length, omitAudio: true) : nil
    }

    /// Made before VLC opens, when the clip is to repeat from the start.
    func initialRepeatMovie(for asset: AVURLAsset) async -> RepeatMovie? {
        guard transport.wantsPlay, canRepeatInMemory, loop?.complete != true, loopsItself(),
              let length = try? await asset.load(.duration).seconds, length.isFinite, length > 0, length <= RepeatMovie.longest,
              !Task.isCancelled, !stopped else { return nil }
        // Even an unsupported source benefits from the short clock configured
        // before its first play(), rather than after VLC snapshots the interval.
        duration = length
        let source = file, silent = muted
        // The pure builder is detached, but its work must not survive a
        // cancelled opening or a vault lock.
        let build = Task.detached(priority: .userInitiated) { await Self.buildRepeatMovie(source, asset: asset, length: length, silent: silent) }
        let movie = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
        if movie == nil, !Task.isCancelled, !stopped, muted == silent {
            repeated.attempted = true; repeated.builtMuted = silent
        }
        guard let movie, !stopped, !Task.isCancelled, loopsItself(), loop?.complete != true,
              !movie.omitsAudio || muted, seamlessWanted else { return nil }
        return movie
    }

    /// Repeat was turned on while the clip plays: made beside it and taken over at its next turn.
    func prepareRepeatMovie() {
        guard !repeated.attempted, isShortVideoRepeat, canRepeatInMemory, playing, !scrubbing,
              standby != nil || Self.standbys < 4 else { return }
        repeated.attempted = true; repeated.builtMuted = muted
        let source = file, sourceAsset = applePlayable ? asset : nil, length = duration, generation = repeated.generation, silent = muted
        repeated.build = Task.detached(priority: .userInitiated) { [weak self] in
            let movie = await Self.buildRepeatMovie(source, asset: sourceAsset, length: length, silent: silent)
            guard !Task.isCancelled else { return }
            await self?.repeatMovieBuilt(movie, generation: generation, silent: silent)
        }
    }

    private func repeatMovieBuilt(_ movie: RepeatMovie?, generation: Int, silent: Bool) {
        guard !stopped, repeated.generation == generation else { return }
        repeated.build = nil
        guard isShortVideoRepeat, seamlessWanted else { return }
        guard let movie, !movie.omitsAudio || muted else {
            // A mute toggle can race the detached preparation. Do not latch
            // "already tried" for a different audio configuration.
            if muted != silent { repeated.attempted = false }
            // No continuous source for this clip: a second player takes the turns.
            syncLoop()
            return
        }
        repeated.movie = movie
        // Do not interrupt the visible pass; prepare this source for
        // its next boundary. A single-player fallback remains available.
        if standby != nil { dropStandby(restoreSafetyLoop: false) }
        standbyFailures = 0
        if playing, !scrubbing, seamlessAllowed, !continuousRepeat { openStandby(at: 0) }
    }
}
