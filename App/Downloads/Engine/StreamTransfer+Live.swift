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
            // A vanished/unreadable playlist is not an end-of-stream marker. Keep the
            // recording recoverable instead of publishing a silently truncated video.
            guard let result else {
                if recording.finished { return false }
                // A static accompanying file does not have a refreshable playlist of its own.
                if current.tracks[track].playlist == nil, current.tracks[track].representations == nil,
                   current.tracks.contains(where: { $0.playlist != nil || $0.representations != nil }) { continue }
                throw StreamExpired()
            }
            try lock.withLock {
                guard result.pieces.count <= DownloadPlanJournal.maxPieces, result.keys.count <= DownloadPlanJournal.maxPieces else { throw FMError.tooLarge }
                guard result.keys.count >= plan.keys.count else { throw FMError.invalidData }
                let known = plan.tracks[track].pieces
                var newer: [StreamPlanPiece], gap = false
                if plan.format == .dash {
                    (newer, gap) = try Self.following(known, in: result.pieces)
                } else {
                    let last = known.last(where: { !$0.isInit })?.sequence
                    newer = result.pieces.filter { piece in last.map { piece.sequence > $0 } ?? true }
                    if let first = newer.first(where: { !$0.isInit }), let last { gap = first.sequence > last && first.sequence - last > 1 }
                }
                // Segments that left the live window before they were seen: a gap in the recording.
                let prior = plan.tracks[track].regionShift ?? 0
                guard prior >= 0, !gap || prior < Int.max else { throw FMError.invalidData }
                try Self.checkLiveCapacity(existing: plan.tracks.reduce(0) { $0 + $1.pieces.count }, adding: newer.count)
                let shift = gap ? prior + 1 : prior
                guard newer.allSatisfy({ (0...(Int.max - shift)).contains($0.region) }) else { throw FMError.invalidData }
                try Self.validate(pieces: newer, role: plan.tracks[track].role, keys: result.keys)
                guard shift <= Int(UInt32.max), newer.allSatisfy({ $0.region <= Int(UInt32.max) - shift }) else { throw FMError.tooLarge }
                if gap { plan.tracks[track].regionShift = shift }
                if result.keys != plan.keys { plan.keys = result.keys; plan.journalRevision = UUID(); dirty = true }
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

    /// The journal can restore this many pieces across *all* tracks, not per track.
    static func checkLiveCapacity(existing: Int, adding: Int) throws {
        let limit = DownloadPlanJournal.maxPieces
        guard (0...limit).contains(existing), (0...(limit - existing)).contains(adding) else {
            throw FMError.unsupported("This recording has reached its saved-part limit. Use Save What Has Arrived to keep it, then begin a new recording.")
        }
    }

    /// The pieces of a DASH window after those known already. Its pieces have no numbers that last (they count from
    /// the window's start), but each has an address of its own.
    static func following(_ known: [StreamPlanPiece], in window: [StreamPlanPiece]) throws -> ([StreamPlanPiece], gap: Bool) {
        struct Resource: Hashable { var url: URL; var range: HLSByteRange? }
        func same(_ a: StreamPlanPiece, _ b: StreamPlanPiece) -> Bool {
            a.range == b.range && (a.url == b.url || DownloadPolicy.sameUnsigned(a.url, b.url))
        }
        guard let last = known.last(where: { !$0.isInit }) else { return (window, false) }
        let place = window.lastIndex { !$0.isInit && same($0, last) }
        let tail = window[(place.map { $0 + 1 } ?? 0)...]
        guard !tail.isEmpty else { return ([], false) }
        // Non-rotating init URLs are common. Build a tiny set once instead of scanning all
        // retained media pieces for every init section in every poll.
        let headers: Set<Resource> = tail.contains(where: \.isInit) ? Set(known.lazy.filter(\.isInit).map { Resource(url: $0.url, range: $0.range) }) : []
        var previous = last.sequence, fresh: [StreamPlanPiece] = []
        for var piece in tail {
            if piece.isInit, headers.contains(Resource(url: piece.url, range: piece.range)) { continue }
            guard previous < UInt64.max else { throw FMError.tooLarge }
            piece.sequence = previous + 1
            if !piece.isInit { previous = piece.sequence }
            fresh.append(piece)
        }
        return (fresh, place == nil && fresh.contains { !$0.isInit })
    }
}
