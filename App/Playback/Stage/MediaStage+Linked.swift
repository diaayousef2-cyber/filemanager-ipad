import SwiftUI
import FileManagerCore

/// Playback across windows: linked players that keep their distance, one sound at a time, all at rest.
extension MediaStage {
    func pauseAll() { items.values.forEach { $0.pause(); $0.resumeWhenShown = false } }
    /// Only this window makes sound.
    func solo(_ id: UUID) {
        for item in items.values where item.id != id { item.playback?.mute() }
        items[id]?.playback?.unmute()
    }

    func setSync(_ id: UUID, _ value: Bool) {
        if value { synced.insert(id) } else { synced.remove(id) }
        offsets = [:]; updateStageClock()
        guard synced.count > 1, let reference = items[id]?.playback ?? synced.lazy.compactMap({ self.items[$0]?.playback }).first else {
            if value { live.flash("Sync another window to play them together") }
            return
        }
        let origin = reference.timelinePosition()
        for member in synced { if let playback = items[member]?.playback { offsets[member] = playback.timelinePosition() - origin } }
        if value { live.flash("Synced: play, pause, seek and speed move together") }
    }

    func mirror(_ intent: PlaybackIntent, from source: MediaItem) {
        guard synced.count > 1, synced.contains(source.id), let base = offsets[source.id] else { return }
        let shown = visible(state)
        for id in synced where id != source.id {
            guard let item = items[id], let playback = item.playback, let offset = offsets[id] else { continue }
            switch intent {
            case .play:
                if shown.contains(id), !covers(item) { playback.play(user: false) } else { item.resumeWhenShown = true }
            case .pause: item.resumeWhenShown = false; playback.pause(user: false)
            case let .seek(time):
                let target = time - base + offset
                if !playback.setDeferredStageSeek(to: target) { playback.go(to: target, user: false) }
            case let .rate(rate): playback.setSpeed(Double(rate), user: false)
            case let .step(direction):
                if !shown.contains(id) || covers(item) {
                    if let sourcePlayer = source.playback {
                        let time = max(0, sourcePlayer.timelinePosition() - base + offset)
                        if !playback.setDeferredStageSeek(to: time) { playback.go(to: time, user: false) }
                    }
                } else { playback.step(direction, user: false) }
            }
        }
    }

    /// Pulls linked players back together. One going round an A–B loop keeps its own time: it would be sent
    /// back to A every second.
    func correctDrift() {
        func measurable(_ id: UUID) -> Bool { items[id]?.playback.map { $0.canMeasureDrift && $0.loop?.complete != true } ?? false }
        guard synced.count > 1,
              let reference = synced.first(where: measurable),
              let source = items[reference]?.playback, let base = offsets[reference] else { return }
        // Compare the same instant. Quarter-second UI samples from different
        // panes can look half a second apart at 2× even when perfectly synced.
        let origin = source.timelinePosition() - base
        for id in synced where id != reference {
            guard measurable(id), let playback = items[id]?.playback, let offset = offsets[id] else { continue }
            let target = origin + offset
            if target >= 0, target < playback.duration, abs(playback.timelinePosition() - target) > 0.25 {
                playback.go(to: target, user: false)
            }
        }
    }
}
