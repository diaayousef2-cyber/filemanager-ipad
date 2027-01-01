import Foundation
import FileManagerCore

/// A–B and repeat: which loop should run, and putting it in place on the decoder playing.
extension PlaybackController {
    /// A stretch played over and over: A–B, or the whole item (`full`) when it repeats itself.
    struct LoopRange: Equatable {
        var start: Double
        var end: Double
        var full: Bool
        /// Back and forth: the media the way back runs through, once its pictures are ready.
        var back: ClosedRange<Double>?
    }

    // MARK: Setting it

    func toggleLoop() {
        guard duration > 0, !stopped else { return }
        loop = ABLoop.next(loop, at: seconds, duration: duration)
        if loop == nil { savePersistentLoop(nil) }
        syncLoop()
    }
    func clearLoop() { loop = nil; savePersistentLoop(nil); syncLoop() }
    /// A saved loop (picture groups), applied once the media's length is known.
    func setLoop(_ value: ABLoop?) { loop = value; syncLoop() }

    /// Fine-tunes the loop: A and/or B moved to these times (the loop stays inside the media and
    /// long enough).
    func placeLoop(start: Double? = nil, end: Double? = nil) {
        guard let current = loop, duration > 0, !stopped else { return }
        let placed = current.placing(start: start, end: end, duration: duration)
        guard placed != current else { return }
        loop = placed
        if persistentLoop != nil, placed.persistable { savePersistentLoop(placed) }
        syncLoop()
    }

    func configurePersistentLoop(_ value: ABLoop?) { persistentLoop = value.flatMap { $0.persistable ? $0 : nil } }
    func togglePersistentLoop() {
        guard canPersistLoop, !stopped, let loop, loop.persistable else { return }
        savePersistentLoop(persistentLoop == loop ? nil : loop)
    }
    private func savePersistentLoop(_ value: ABLoop?) {
        guard canPersistLoop, persistentLoop != value else { return }
        persistentLoop = value; persistLoop?(value)
    }

    /// A replacement file may be shorter than the previously saved loop.
    /// Never seek to EOF and make it appear frozen. Keep this normalization
    /// in memory, not a periodic metadata write as decoder length fluctuates.
    func boundStoredLoop(to length: Double) {
        guard length.isFinite, length > 0, let saved = persistentLoop else { return }
        let start = saved.start
        let end = min(length, saved.end ?? length)
        if end - start < ABLoop.minimumLength {
            if loop == saved { loop = nil }
            persistentLoop = nil
            if restoreSeconds >= length { restoreSeconds = 0; clock.seconds = 0 }
        } else if end != saved.end {
            let bounded = ABLoop(start: start, end: end)
            if loop == saved { loop = bounded }
            persistentLoop = bounded
            if restoreSeconds >= end { restoreSeconds = start; clock.seconds = start }
        }
    }

    // MARK: Running it

    /// The loop playback should run now: a complete A–B loop, else the whole item when the stage
    /// says it plays itself again (repeat one, back and forth, Play Next off, a picture with nothing else to play).
    func wantedLoop(length: Double? = nil) -> LoopRange? {
        let duration = length ?? self.duration
        guard duration > 0 else { return nil }
        if let loop, let end = loop.end {
            let start = min(max(0, loop.start), duration), stop = min(max(0, end), duration)
            if stop - start >= ABLoop.minimumLength { return LoopRange(start: start, end: stop, full: false, back: wayBack(start: start, end: stop)) }
        }
        guard loopsItself() else { return nil }
        let end = wholeEnd(duration)
        return LoopRange(start: 0, end: end, full: true, back: wayBack(start: 0, end: end))
    }

    /// Where a repeated item starts over: with its last picture. Sound goes on a few hundredths of
    /// a second longer in most files, which would be a stop (or nothing to see) at every turn.
    private func wholeEnd(_ duration: Double) -> Double {
        guard !usingVLC, pictureEnd > ABLoop.minimumLength, (0.0005...0.15).contains(duration - pictureEnd) else { return duration }
        return pictureEnd
    }

    /// The loop started over.
    func loopTurned(whole: Bool) {
        clock.turns &+= 1
        if whole { forgetPosition() }
    }

    /// Puts the wanted loop in place when it changed. On VLC a player waits at A already while
    /// only A is set, so setting B goes back there at once.
    func syncLoop() {
        guard !stopped, duration > 0 else { return }
        let wanted = wantedLoop()
        if let vlc {
            let cue = wanted?.start ?? loop.flatMap { $0.end == nil ? min(max(0, $0.start), duration) : nil }
            syncVLCLoop(vlc, wanted: wanted, cue: cue)
            leaveVLCForBackward()
        } else if player != nil {
            prepareBackward(for: wanted)
            guard wanted != loopApplied else { return }
            loopApplied = wanted
            if clock.turns != 0 { clock.turns = 0 }
            updateBoundary()
            // A saved stream or an edited recording plays as it is: a second player takes its turns.
            if streamed || (playsWhole && timeline == nil) {
                unbuildable = wanted
                if nativeStandby != nil, nativeStandby?.cue != wanted?.start { dropNativeStandby() }
                prepareNativeStandby()
                return
            }
            if !scrubbing { rebuildNative(at: seeks.queue.inFlight != nil || replacingForSeek ? targetFor(seconds) : nil) }
        }
    }
}
