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

    func setSleep(_ value: SleepTimer?, from source: MediaItem? = nil) {
        let previous = sleepEndItem
        sleepTask?.cancel(); sleepTask = nil; sleepDeadline = nil
        sleepEndItem = value == .endOfItem ? (source ?? fullItem) : nil
        sleepTargets = []
        if value != nil {
            let shown = visible(state)
            sleepTargets = items.values.compactMap { item in
                let intendedToRun = item.playback?.transport.wouldPlay ?? !item.imagePaused
                guard shown.contains(item.id), !covers(item), item.pausable, intendedToRun else { return nil }
                return SleepTarget(item: item)
            }
        }
        sleep = value
        if previous !== sleepEndItem { previous?.playback?.syncLoop(); sleepEndItem?.playback?.syncLoop() }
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
        guard sleep != nil else { return }
        let targets = sleepTargets
        setSleep(nil)
        let sound = musicItem
        var affected = false
        for target in targets {
            guard let item = target.item, items[item.id] === item || away?.items[item.id] === item else { continue }
            item.pause(); item.resumeWhenShown = false; affected = true
            if item === sound { music.pause() }
        }
        if affected { live.flash("Sleep timer ended") }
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
