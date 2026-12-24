import Foundation
import FileManagerCore

extension StreamTransfer {
    /// Waits for new segments of a live stream; returns false when it ended.
    func followLive(_ recording: RecordingControl) async throws -> Bool {
        let target = lock.withLock { plan.tracks.compactMap { $0.pieces.last?.duration }.max() ?? 4 }
        let ticks = Int(max(1, min(8, target / 2)) * 4)
        for _ in 0..<ticks {
            if recording.finished { return false }
            try await Task.sleep(for: .milliseconds(250))
        }
        var added = false, live = false
        for track in lock.withLock({ plan.tracks.indices }) {
            let current = lock.withLock { plan }
            var clock = RetryClock(limit: 6)
            var result: StreamRefreshResult?
            while result == nil {
                do {
                    guard let fresh = try await refresh(track, current) else { break }
                    result = fresh
                } catch { guard try await clock.wait(for: TransferProblem.classify(error)) else { throw error } }
            }
            guard let result else { continue }
            lock.withLock {
                if result.keys != plan.keys, result.keys.count >= plan.keys.count { plan.keys = result.keys; plan.journalRevision = UUID(); dirty = true }
                let known = plan.tracks[track].pieces
                let last = known.last(where: { !$0.isInit })?.sequence
                let newer = result.pieces.filter { piece in last.map { piece.sequence > $0 } ?? true }
                // Segments that left the live window before they were seen: a gap in the recording.
                if let first = newer.first(where: { !$0.isInit }), let last, first.sequence > last + 1 { plan.tracks[track].regionShift = (plan.tracks[track].regionShift ?? 0) + 1 }
                let shift = plan.tracks[track].regionShift ?? 0
                if !newer.isEmpty { plan.journalRevision = UUID() }
                for var piece in newer {
                    piece.region += shift
                    plan.tracks[track].pieces.append(piece)
                    added = true; dirty = true
                }
                if result.live { live = true }
            }
        }
        lock.withLock { if plan.live != live { plan.live = live; plan.journalRevision = UUID(); dirty = true } }
        if !live { return added }
        return true
    }
}
