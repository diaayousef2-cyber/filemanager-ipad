import SwiftUI
import FileManagerCore

/// Sleep timer: stop after a while or when the current item ends.
enum SleepTimer: Hashable {
    case minutes(Int)
    case endOfItem
    static let choices: [SleepTimer] = [.minutes(15), .minutes(30), .minutes(45), .minutes(60), .minutes(90), .endOfItem]
    var title: String {
        switch self {
        case let .minutes(value): return value >= 60 ? "\(value / 60) h" + (value % 60 > 0 ? " \(value % 60) min" : "") : "\(value) min"
        case .endOfItem: return "End of Current Item"
        }
    }
}

/// What the stage does by itself as time passes: slideshows and their music, linked players, the next song
/// opened ahead, the sleep timer.
extension MediaStage {
    // MARK: Sleep timer

    func setSleep(_ value: SleepTimer?) {
        sleepTask?.cancel(); sleepTask = nil; sleepDeadline = nil
        sleep = value
        if case let .minutes(minutes)? = value {
            let length = Double(minutes) * 60
            sleepDeadline = Date().addingTimeInterval(length)
            sleepTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(length), tolerance: .seconds(1)) } catch { return }
                self?.fireSleep()
            }
        }
        if let value { live.flash("Sleep timer: " + value.title) }
    }
    func fireSleep() {
        sleepTask?.cancel(); sleepTask = nil
        sleep = nil; sleepDeadline = nil
        // Everything was closed meanwhile: what is opened later must not be stopped by it.
        guard !items.isEmpty else { return }
        pauseAll(); music.pause()
        live.flash("Sleep timer ended")
    }

    // MARK: Once a second

    /// Runs only while something on screen needs it: an album's slideshow, a queue of songs (the next one is
    /// opened ahead), linked players. An ordinary video, or a shelf of pictures, never wakes the app.
    func updateStageClock(shown: Set<UUID>? = nil) {
        let shown = shown ?? visible(state)
        let needed = items.values.contains { item in
            guard shown.contains(item.id), !covers(item) else { return false }
            switch item.kind {
            case .image: return playlist(of: item) != nil
            case .audio: return synced.count > 1 && synced.contains(item.id) || item.eligibleQueue(album: item.playlistID != nil).count > 1
            default: return synced.count > 1 && synced.contains(item.id)
            }
        }
        guard needed else { if ticker != nil { stopTicker() }; return }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100)) } catch { return }
                guard let self else { return }
                self.tick()
            }
        }
    }
    func stopTicker() { ticker?.cancel(); ticker = nil; music.stop() }

    private func tick() {
        let shown = visible(state)
        for item in items.values where shown.contains(item.id) && !covers(item) {
            guard item.kind == .image, !item.imagePaused, let list = playlist(of: item) else { continue }
            item.slideElapsed += 1
            if item.slideElapsed >= list.slides { item.slideElapsed = 0; advance(item, direction: 1, automatic: true) }
        }
        updateMusic()
        correctDrift()
        prepareNextIfNeeded()
    }

    /// The slideshow whose playlist music plays: the full-screen one first, then the frontmost.
    var musicItem: MediaItem? {
        let shown = visible(state)
        let candidates = ([fullItem].compactMap { $0 } + state.windows.reversed().compactMap { items[$0.id] })
        return candidates.first { shown.contains($0.id) && $0.kind == .image && playlist(of: $0)?.music != nil }
    }
    func slideTransition(for item: MediaItem) -> SlideshowTransition { playlist(of: item)?.transition ?? .plain }

    private func updateMusic() {
        guard let item = musicItem, let reference = playlist(of: item)?.music else { music.stop(); return }
        music.follow(reference, playing: !item.imagePaused && !covers(item))
    }
}
